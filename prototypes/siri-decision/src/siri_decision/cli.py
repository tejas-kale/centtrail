from __future__ import annotations

import argparse
import datetime as dt
import json
import sys
from pathlib import Path

from siri_decision.client import (
    DEFAULT_BRIDGE_URL,
    BridgeUnavailableError,
    DecisionBridgeClient,
)
from siri_decision.eval_runner import DEFAULT_EVAL_DATASET, load_eval_dataset, run_evaluation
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


def _make_client(bridge_url: str, standin: bool) -> DecisionBridgeClient:
    if standin:
        return DecisionBridgeClient(
            base_url=bridge_url,
            transport=make_inprocess_transport(RuleDecisionBackend()),
        )
    return DecisionBridgeClient(base_url=bridge_url)


def _cmd_ask(args: argparse.Namespace) -> int:
    today = dt.date.fromisoformat(args.today) if args.today else dt.date.today()
    ledger = ReadOnlyLedger(args.ledger)
    client = _make_client(args.bridge_url, args.standin)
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
    meta = LedgerMetadata(
        categories=dataset["metadata"]["categories"],
        payees=[
            PayeeInfo(name=p["name"], aliases=tuple(p.get("aliases", [])))
            for p in dataset["metadata"]["payees"]
        ],
        accounts=dataset["metadata"]["accounts"],
    )
    client = _make_client(args.bridge_url, args.standin)
    pipeline = SpendingDecisionPipeline(client=client, metadata=meta, tie_margin=args.tie_margin)
    today = dt.date.fromisoformat(dataset["reference_date"])
    try:
        report = run_evaluation(pipeline=pipeline, cases=dataset["cases"], today=today)
    except BridgeUnavailableError as exc:
        print(f"Decision bridge is not running ({exc}).", file=sys.stderr)
        return 2
    print(report.format_text())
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
    ask_p.add_argument("--bridge-url", default=DEFAULT_BRIDGE_URL, help="Loopback URL for decision-bridge.")
    ask_p.add_argument("--standin", action="store_true", help="Use in-process rule stand-in instead of HTTP bridge.")
    ask_p.add_argument("--today", default=None, help="Override reference date (YYYY-MM-DD).")
    ask_p.add_argument("--tie-margin", type=float, default=DEFAULT_TIE_MARGIN, help="Minimum top-2 probability margin.")
    ask_p.add_argument("--show-spec", action="store_true", help="Also print the assembled JSON query spec.")
    ask_p.add_argument("--json", action="store_true", help="Emit structured JSON output.")
    ask_p.set_defaults(func=_cmd_ask)

    eval_p = sub.add_parser("eval", help="Run the evaluation question set and report accuracy and latency.")
    eval_p.add_argument("--dataset", default=str(DEFAULT_EVAL_DATASET), help="Path to eval_questions.json.")
    eval_p.add_argument("--bridge-url", default=DEFAULT_BRIDGE_URL, help="Loopback URL for decision-bridge.")
    eval_p.add_argument("--standin", action="store_true", help="Use in-process rule stand-in instead of HTTP bridge.")
    eval_p.add_argument("--tie-margin", type=float, default=DEFAULT_TIE_MARGIN, help="Minimum top-2 probability margin.")
    eval_p.set_defaults(func=_cmd_eval)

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
