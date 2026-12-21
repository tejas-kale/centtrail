from __future__ import annotations

import datetime as dt
import json
import tempfile
import unittest
from pathlib import Path

from siri_decision.cli import main
from siri_decision.client import DecisionBridgeClient
from siri_decision.eval_runner import DEFAULT_EVAL_DATASET, load_eval_dataset, run_evaluation
from siri_decision.ledger_query import LedgerMetadata, ReadOnlyLedger
from siri_decision.pipeline import SpendingDecisionPipeline
from siri_decision.shortlist import PayeeInfo
from siri_decision.standin_server import RuleDecisionBackend, make_inprocess_transport
from tests.test_ledger_and_formatter import create_sample_ledger


class EvalAndCliTests(unittest.TestCase):
    def test_dataset_has_at_least_30_questions_and_valid_specs(self) -> None:
        dataset = load_eval_dataset(DEFAULT_EVAL_DATASET)
        self.assertGreaterEqual(len(dataset["cases"]), 30)
        for case in dataset["cases"]:
            self.assertIn("question", case)
            self.assertIn("expected_answerable", case)
            self.assertIn("expected_decisions", case)
            self.assertIn("expected_spec", case)

    def test_eval_runner_reports_per_decision_accuracy_overall_and_median_latency(self) -> None:
        dataset = load_eval_dataset(DEFAULT_EVAL_DATASET)
        meta = LedgerMetadata(
            categories=dataset["metadata"]["categories"],
            payees=[PayeeInfo(name=p["name"], aliases=tuple(p.get("aliases", []))) for p in dataset["metadata"]["payees"]],
            accounts=dataset["metadata"]["accounts"],
        )
        backend = RuleDecisionBackend()
        client = DecisionBridgeClient(transport=make_inprocess_transport(backend))
        pipeline = SpendingDecisionPipeline(client=client, metadata=meta)

        report = run_evaluation(
            pipeline=pipeline,
            cases=dataset["cases"],
            today=dt.date.fromisoformat(dataset["reference_date"]),
        )
        self.assertGreaterEqual(report.total_cases, 30)
        self.assertGreaterEqual(report.overall_accuracy, 0.90)
        self.assertIn("measure", report.per_decision_accuracy)
        self.assertIn("group_by", report.per_decision_accuracy)
        self.assertIn("period_type", report.per_decision_accuracy)
        self.assertIn("category", report.per_decision_accuracy)
        self.assertIn("currency", report.per_decision_accuracy)
        self.assertGreaterEqual(report.median_latency_ms, 0.0)

    def test_cli_ask_and_eval_with_standin_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "ledger.sqlite"
            create_sample_ledger(db_path)

            exit_code = main(
                [
                    "ask",
                    "--ledger",
                    str(db_path),
                    "--standin",
                    "--today",
                    "2026-12-21",
                    "How much did I spend on groceries this month?",
                ]
            )
            self.assertEqual(exit_code, 0)

            eval_exit = main(["eval", "--standin"])
            self.assertEqual(eval_exit, 0)

            compare_exit = main(["compare", "--standin"])
            self.assertEqual(compare_exit, 0)

    def test_rule_standin_does_not_match_news_on_new_shoes(self) -> None:
        meta = LedgerMetadata(categories=["News", "Restaurants"], payees=[], accounts=[])
        client = DecisionBridgeClient(transport=make_inprocess_transport(RuleDecisionBackend()))
        pipeline = SpendingDecisionPipeline(client=client, metadata=meta)
        outcome = pipeline.ask("How much did I spend on new shoes this month?", today=dt.date(2026, 12, 21), execute=False)
        self.assertEqual(outcome.status, "answered")
        assert outcome.spec is not None
        self.assertEqual(outcome.spec.filters.category, [])

    def test_eval_treats_omitted_category_as_none_when_ledger_has_no_categories(self) -> None:
        meta = LedgerMetadata(categories=[], payees=[], accounts=[])
        client = DecisionBridgeClient(transport=make_inprocess_transport(RuleDecisionBackend()))
        pipeline = SpendingDecisionPipeline(client=client, metadata=meta)
        cases = [
            {
                "id": "empty-cat",
                "question": "How much did I spend this month?",
                "expected_answerable": True,
                "expected_decisions": {"category": "none", "measure": "total"},
                "expected_spec": {
                    "measure": "total",
                    "currency": "both",
                    "group_by": None,
                    "period": {"start": "2026-12-01", "end": "2026-12-21"},
                    "filters": {"category": [], "payee": [], "account": []},
                    "sort": None,
                    "limit": None,
                },
            }
        ]
        report = run_evaluation(pipeline=pipeline, cases=cases, today=dt.date(2026, 12, 21))
        self.assertEqual(report.overall_accuracy, 1.0)
        self.assertEqual(report.per_decision_accuracy["category"], 1.0)

    def test_eval_verbose_shows_decision_mismatch_on_matched_spec(self) -> None:
        meta = LedgerMetadata(categories=["Groceries"], payees=[], accounts=[])
        client = DecisionBridgeClient(transport=make_inprocess_transport(RuleDecisionBackend()))
        pipeline = SpendingDecisionPipeline(client=client, metadata=meta)
        cases = [
            {
                "id": "dec-only",
                "question": "How much did I spend this month?",
                "expected_answerable": True,
                "expected_decisions": {"period_type": "named_month"},
                "expected_spec": {
                    "measure": "total",
                    "currency": "both",
                    "group_by": None,
                    "period": {"start": "2026-12-01", "end": "2026-12-21"},
                    "filters": {"category": [], "payee": [], "account": []},
                    "sort": None,
                    "limit": None,
                },
            }
        ]
        report = run_evaluation(pipeline=pipeline, cases=cases, today=dt.date(2026, 12, 21))
        self.assertEqual(report.overall_accuracy, 1.0)
        self.assertEqual(report.per_decision_accuracy["period_type"], 0.0)
        verbose_text = report.format_text(verbose=True)
        self.assertIn("Decision mismatches on matched specs (1):", verbose_text)
        self.assertIn("period_type: got 'this_month' (expected 'named_month')", verbose_text)


if __name__ == "__main__":
    unittest.main()
