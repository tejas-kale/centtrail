from __future__ import annotations

import datetime as dt
import json
import statistics
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from siri_decision.pipeline import SpendingDecisionPipeline

DEFAULT_EVAL_DATASET = Path(__file__).resolve().parents[2] / "eval_questions.json"


@dataclass(frozen=True)
class CaseFailure:
    case_id: str
    question: str
    expected_spec: dict[str, Any] | None
    actual_spec: dict[str, Any] | None
    status: str
    follow_up: str | None = None
    decision_mismatches: dict[str, tuple[Any, Any]] | None = None
    verification_yes_prob: float | None = None


@dataclass(frozen=True)
class EvaluationReport:
    total_cases: int
    exact_matches: int
    overall_accuracy: float
    per_decision_accuracy: dict[str, float]
    per_decision_counts: dict[str, tuple[int, int]]
    median_latency_ms: float
    p95_latency_ms: float
    failures: list[CaseFailure]
    decision_only_mismatches: list[CaseFailure] = ()

    def format_text(self, *, verbose: bool = False) -> str:
        lines = [
            f"Evaluated {self.total_cases} questions:",
            f"  Overall spec accuracy: {self.exact_matches}/{self.total_cases} ({self.overall_accuracy * 100:.1f}%)",
            f"  Median latency: {self.median_latency_ms:.2f} ms (p95: {self.p95_latency_ms:.2f} ms)",
            "  Per-decision accuracy:",
        ]
        for name, acc in sorted(self.per_decision_accuracy.items()):
            correct, total = self.per_decision_counts[name]
            lines.append(f"    {name:12s}: {correct}/{total} ({acc * 100:.1f}%)")
        if self.failures:
            lines.append(f"  Mismatches ({len(self.failures)}):")
            shown = self.failures if verbose else self.failures[:10]
            for fail in shown:
                lines.append(f"    - {fail.case_id}: {fail.question} (status={fail.status})")
                if verbose:
                    if fail.follow_up:
                        lines.append(f"      follow_up: {fail.follow_up}")
                    if fail.decision_mismatches:
                        diffs = ", ".join(
                            f"{k}: got {got!r} (expected {exp!r})"
                            for k, (exp, got) in fail.decision_mismatches.items()
                        )
                        lines.append(f"      decisions: {diffs}")
                    if fail.verification_yes_prob is not None:
                        lines.append(f"      spec_matches yes={fail.verification_yes_prob:.2f}")
        if verbose and self.decision_only_mismatches:
            lines.append(f"  Decision mismatches on matched specs ({len(self.decision_only_mismatches)}):")
            for item in self.decision_only_mismatches:
                diffs = ", ".join(
                    f"{k}: got {got!r} (expected {exp!r})"
                    for k, (exp, got) in (item.decision_mismatches or {}).items()
                )
                lines.append(f"    - {item.case_id}: {item.question} ({diffs})")
        return "\n".join(lines)


def load_eval_dataset(path: str | Path = DEFAULT_EVAL_DATASET) -> dict[str, Any]:
    with Path(path).open("r", encoding="utf-8") as fh:
        return json.load(fh)


def run_evaluation(
    pipeline: SpendingDecisionPipeline,
    cases: list[dict[str, Any]],
    *,
    today: dt.date,
) -> EvaluationReport:
    exact_matches = 0
    decision_correct: dict[str, int] = {}
    decision_total: dict[str, int] = {}
    latencies: list[float] = []
    failures: list[CaseFailure] = []
    decision_only_mismatches: list[CaseFailure] = []

    for case in cases:
        outcome = pipeline.ask(case["question"], today=today, execute=False)
        latencies.append(outcome.latency_ms)

        expected_decisions: dict[str, Any] = case.get("expected_decisions", {})
        mismatched_decisions: dict[str, tuple[Any, Any]] = {}
        for dec_name, expected_val in expected_decisions.items():
            decision_total[dec_name] = decision_total.get(dec_name, 0) + 1
            if dec_name in outcome.decisions:
                actual_val = outcome.decisions[dec_name].value
            elif dec_name in ("category", "payee", "account"):
                actual_val = "none"
            else:
                actual_val = None
            if actual_val == expected_val:
                decision_correct[dec_name] = decision_correct.get(dec_name, 0) + 1
            else:
                mismatched_decisions[dec_name] = (expected_val, actual_val)

        expected_spec = case.get("expected_spec")
        actual_spec = outcome.spec.to_dict() if outcome.spec is not None else None
        if expected_spec is None:
            matched = outcome.status == "unanswerable" and actual_spec is None
        else:
            matched = outcome.status == "answered" and actual_spec == expected_spec

        verify_yes = (
            outcome.verification.probabilities.get("yes")
            if outcome.verification is not None
            else None
        )
        if matched:
            exact_matches += 1
            if mismatched_decisions:
                decision_only_mismatches.append(
                    CaseFailure(
                        case_id=str(case.get("id", "?")),
                        question=case["question"],
                        expected_spec=expected_spec,
                        actual_spec=actual_spec,
                        status=outcome.status,
                        follow_up=outcome.follow_up,
                        decision_mismatches=mismatched_decisions,
                        verification_yes_prob=verify_yes,
                    )
                )
        else:
            failures.append(
                CaseFailure(
                    case_id=str(case.get("id", "?")),
                    question=case["question"],
                    expected_spec=expected_spec,
                    actual_spec=actual_spec,
                    status=outcome.status,
                    follow_up=outcome.follow_up,
                    decision_mismatches=mismatched_decisions or None,
                    verification_yes_prob=verify_yes,
                )
            )

    total = len(cases)
    per_decision_accuracy = {
        name: (decision_correct.get(name, 0) / count) if count else 0.0
        for name, count in decision_total.items()
    }
    per_decision_counts = {
        name: (decision_correct.get(name, 0), count)
        for name, count in decision_total.items()
    }
    median_ms = statistics.median(latencies) if latencies else 0.0
    sorted_lat = sorted(latencies)
    p95_idx = min(len(sorted_lat) - 1, max(0, int(0.95 * len(sorted_lat)))) if sorted_lat else 0
    p95_ms = sorted_lat[p95_idx] if sorted_lat else 0.0

    return EvaluationReport(
        total_cases=total,
        exact_matches=exact_matches,
        overall_accuracy=(exact_matches / total) if total else 0.0,
        per_decision_accuracy=per_decision_accuracy,
        per_decision_counts=per_decision_counts,
        median_latency_ms=median_ms,
        p95_latency_ms=p95_ms,
        failures=failures,
        decision_only_mismatches=decision_only_mismatches,
    )
