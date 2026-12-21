from __future__ import annotations

import argparse
import datetime as dt
import json
import sys

from siri_decision.client import (
    DEFAULT_BRIDGE_URL,
    DEFAULT_GLICLASS_MODEL,
    DEFAULT_GLICLASS_URL,
    BridgeUnavailableError,
    DecisionBridgeClient,
)
from siri_decision.eval_runner import (
    DEFAULT_EVAL_DATASET,
    EvaluationReport,
    load_eval_dataset,
    run_evaluation,
)
from siri_decision.ledger_query import LedgerMetadata, ReadOnlyLedger
from siri_decision.pipeline import DEFAULT_TIE_MARGIN, SpendingDecisionPipeline
from siri_decision.shortlist import PayeeInfo
from siri_decision.standin_server import (
    DEFAULT_MLX_MODEL,
    MLXDecisionBackend,
    RuleDecisionBackend,
    make_inprocess_transport,
    serve_standin,
)


def _make_client(
    bridge_url: str | None,
    *,
    provider: str = "decision-bridge",
    standin: bool = False,
    model_name: str | None = None,
) -> DecisionBridgeClient:
    if standin:
        return DecisionBridgeClient(
            base_url=bridge_url or DEFAULT_BRIDGE_URL,
            transport=make_inprocess_transport(RuleDecisionBackend()),
        )
    if provider == "gliclass":
        return DecisionBridgeClient(
            base_url=bridge_url or DEFAULT_GLICLASS_URL,
            include_bridge_header=False,
            model_name=model_name or DEFAULT_GLICLASS_MODEL,
        )
    return DecisionBridgeClient(
        base_url=bridge_url or DEFAULT_BRIDGE_URL,
        include_bridge_header=True,
        model_name=model_name,
    )


def _metadata_from_dataset(dataset: dict) -> LedgerMetadata:
    return LedgerMetadata(
        categories=dataset["metadata"]["categories"],
        payees=[
            PayeeInfo(name=p["name"], aliases=tuple(p.get("aliases", [])))
            for p in dataset["metadata"]["payees"]
        ],
        accounts=dataset["metadata"]["accounts"],
    )


def format_comparison(
    primary_label: str,
    primary: EvaluationReport,
    fallback_label: str,
    fallback: EvaluationReport,
) -> str:
    lines = [
        f"Comparison across {primary.total_cases} questions:",
        f"  {primary_label:28s}: {primary.exact_matches}/{primary.total_cases} "
        f"({primary.overall_accuracy * 100:.1f}%), median {primary.median_latency_ms:.2f} ms",
        f"  {fallback_label:28s}: {fallback.exact_matches}/{fallback.total_cases} "
        f"({fallback.overall_accuracy * 100:.1f}%), median {fallback.median_latency_ms:.2f} ms",
    ]
    return "\n".join(lines)


def _cmd_ask(args: argparse.Namespace) -> int:
    today = dt.date.fromisoformat(args.today) if args.today else dt.date.today()
    ledger = ReadOnlyLedger(args.ledger, mcp_binary=args.mcp_binary)
    client = _make_client(args.bridge_url, provider=args.provider, standin=args.standin)
    pipeline = SpendingDecisionPipeline(client=client, ledger=ledger, tie_margin=args.tie_margin)
    try:
        outcome = pipeline.ask(args.question, today=today, execute=True)
    except BridgeUnavailableError as exc:
        print(f"Decision bridge is not running ({exc}). No data was sent externally.", file=sys.stderr)
        return 2

    if args.json:
        payload = {
            "status": outcome.status,
            "spec": outcome.spec.to_dict() if outcome.spec else None,
            "answer": outcome.answer,
            "follow_up": outcome.follow_up,
            "decisions": {
                k: {
                    "type": v.question_type,
                    "value": v.value,
                    "probabilities": v.probabilities,
                    "confidence": v.confidence,
                }
                for k, v in outcome.decisions.items()
            },
            "latency_ms": round(outcome.latency_ms, 2),
        }
        print(json.dumps(payload, indent=2))
    else:
        if outcome.status == "answered" and outcome.answer:
            print(outcome.answer)
        else:
            print(outcome.follow_up or "Could not answer that question.")
        if args.show_spec and outcome.spec is not None:
            print("Spec:", json.dumps(outcome.spec.to_dict()))
    return 0


def _cmd_eval(args: argparse.Namespace) -> int:
    dataset = load_eval_dataset(args.dataset)
    meta = _metadata_from_dataset(dataset)
    client = _make_client(args.bridge_url, provider=args.provider, standin=args.standin)
    pipeline = SpendingDecisionPipeline(client=client, metadata=meta, tie_margin=args.tie_margin)
    today = dt.date.fromisoformat(dataset["reference_date"])
    try:
        report = run_evaluation(pipeline=pipeline, cases=dataset["cases"], today=today)
    except BridgeUnavailableError as exc:
        print(f"Decision server is not running ({exc}).", file=sys.stderr)
        return 2
    print(report.format_text(verbose=args.verbose))
    return 0


def _cmd_compare(args: argparse.Namespace) -> int:
    dataset = load_eval_dataset(args.dataset)
    meta = _metadata_from_dataset(dataset)
    today = dt.date.fromisoformat(dataset["reference_date"])

    primary_client = _make_client(
        args.primary_url, provider="decision-bridge", standin=args.standin
    )
    fallback_client = _make_client(
        args.fallback_url,
        provider="gliclass",
        standin=args.standin,
        model_name=args.gliclass_model,
    )
    try:
        primary_report = run_evaluation(
            pipeline=SpendingDecisionPipeline(
                client=primary_client, metadata=meta, tie_margin=args.tie_margin
            ),
            cases=dataset["cases"],
            today=today,
        )
        fallback_report = run_evaluation(
            pipeline=SpendingDecisionPipeline(
                client=fallback_client, metadata=meta, tie_margin=args.tie_margin
            ),
            cases=dataset["cases"],
            today=today,
        )
    except BridgeUnavailableError as exc:
        print(f"Comparison server is not running ({exc}).", file=sys.stderr)
        return 2

    print(
        format_comparison(
            "decision-bridge (Nemotron)",
            primary_report,
            f"gliclass ({args.gliclass_model})",
            fallback_report,
        )
    )
    return 0


def _cmd_serve_standin(args: argparse.Namespace) -> int:
    if args.backend == "mlx":
        backend = MLXDecisionBackend(model_id=args.model)
    else:
        backend = RuleDecisionBackend()
    server = serve_standin(backend, host=args.host, port=args.port)
    print(f"Serving stand-in decision-bridge ({args.backend}) on http://{args.host}:{args.port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="siri-decision",
        description="Local decision-model prototype for spoken Centtrail spending questions.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    ask_p = sub.add_parser("ask", help="Answer a single spoken question against a ledger copy.")
    ask_p.add_argument("question", help="Spoken spending question.")
    ask_p.add_argument("--ledger", required=True, help="Path to a Centtrail SQLite ledger copy.")
    ask_p.add_argument("--mcp-binary", default=None, help="Optional path to centtrail-mcp executable.")
    ask_p.add_argument(
        "--provider",
        choices=("decision-bridge", "gliclass"),
        default="decision-bridge",
        help="Local System One server provider.",
    )
    ask_p.add_argument("--bridge-url", default=None, help="Loopback URL for the decision server.")
    ask_p.add_argument("--standin", action="store_true", help="Use in-process rule stand-in instead of HTTP bridge.")
    ask_p.add_argument("--today", default=None, help="Override reference date (YYYY-MM-DD).")
    ask_p.add_argument("--tie-margin", type=float, default=DEFAULT_TIE_MARGIN, help="Minimum top-2 probability margin.")
    ask_p.add_argument("--show-spec", action="store_true", help="Also print the assembled JSON query spec.")
    ask_p.add_argument("--json", action="store_true", help="Emit structured JSON output.")
    ask_p.set_defaults(func=_cmd_ask)

    eval_p = sub.add_parser("eval", help="Run the evaluation question set and report accuracy and latency.")
    eval_p.add_argument("--dataset", default=str(DEFAULT_EVAL_DATASET), help="Path to eval_questions.json.")
    eval_p.add_argument(
        "--provider",
        choices=("decision-bridge", "gliclass"),
        default="decision-bridge",
        help="Local System One server provider.",
    )
    eval_p.add_argument("--bridge-url", default=None, help="Loopback URL for the decision server.")
    eval_p.add_argument("--standin", action="store_true", help="Use in-process rule stand-in instead of HTTP bridge.")
    eval_p.add_argument("--tie-margin", type=float, default=DEFAULT_TIE_MARGIN, help="Minimum top-2 probability margin.")
    eval_p.add_argument("--verbose", action="store_true", help="Print follow-up text and per-decision mismatches.")
    eval_p.set_defaults(func=_cmd_eval)

    cmp_p = sub.add_parser(
        "compare",
        help="Compare decision-bridge (Nemotron) and a local knowledgator/gliclass-v4-edge sample server.",
    )
    cmp_p.add_argument("--dataset", default=str(DEFAULT_EVAL_DATASET), help="Path to eval_questions.json.")
    cmp_p.add_argument("--primary-url", default=DEFAULT_BRIDGE_URL, help="Loopback URL for decision-bridge.")
    cmp_p.add_argument("--fallback-url", default=DEFAULT_GLICLASS_URL, help="Loopback URL for GLiClass server.")
    cmp_p.add_argument("--gliclass-model", default=DEFAULT_GLICLASS_MODEL, help="GLiClass model ID.")
    cmp_p.add_argument("--standin", action="store_true", help="Use in-process stand-in for offline smoke testing.")
    cmp_p.add_argument("--tie-margin", type=float, default=DEFAULT_TIE_MARGIN, help="Minimum top-2 probability margin.")
    cmp_p.set_defaults(func=_cmd_compare)

    srv_p = sub.add_parser("serve-standin", help="Run a loopback-only decision-bridge stand-in server.")
    srv_p.add_argument("--host", default="127.0.0.1", help="Loopback bind host (default: 127.0.0.1).")
    srv_p.add_argument("--port", type=int, default=47616, help="Port (default: 47616).")
    srv_p.add_argument("--backend", choices=("rule", "mlx"), default="mlx", help="Decision backend.")
    srv_p.add_argument("--model", default=DEFAULT_MLX_MODEL, help="HF repo ID or local path for MLX backend.")
    srv_p.set_defaults(func=_cmd_serve_standin)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
