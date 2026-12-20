from __future__ import annotations

import datetime as dt
import tempfile
import unittest
from pathlib import Path

from siri_decision.client import DecisionBridgeClient
from siri_decision.ledger_query import ReadOnlyLedger
from siri_decision.pipeline import SpendingDecisionPipeline
from siri_decision.standin_server import RuleDecisionBackend, make_inprocess_transport
from tests.test_ledger_and_formatter import create_sample_ledger


class PipelineTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmpdir.name) / "ledger-copy.sqlite"
        create_sample_ledger(self.db_path)
        self.ledger = ReadOnlyLedger(self.db_path)
        self.today = dt.date(2026, 12, 21)

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def test_end_to_end_groceries_question_produces_spec_and_separate_currency_answer(self) -> None:
        backend = RuleDecisionBackend()
        client = DecisionBridgeClient(transport=make_inprocess_transport(backend))
        pipeline = SpendingDecisionPipeline(client=client, ledger=self.ledger)

        outcome = pipeline.ask("How much did I spend on groceries this month?", today=self.today)
        self.assertEqual(outcome.status, "answered")
        self.assertIsNotNone(outcome.spec)
        assert outcome.spec is not None
        self.assertEqual(
            outcome.spec.to_dict(),
            {
                "measure": "total",
                "currency": "both",
                "group_by": None,
                "period": {"start": "2026-12-01", "end": "2026-12-21"},
                "filters": {"category": ["Groceries"], "payee": [], "account": []},
                "sort": None,
                "limit": None,
            },
        )
        self.assertIn("measure", outcome.decisions)
        self.assertGreater(len(outcome.decisions["measure"].probabilities), 1)
        self.assertIsNotNone(outcome.verification)
        assert outcome.answer is not None
        self.assertIn("€80.00", outcome.answer)
        self.assertIn("₹2,500.00", outcome.answer)

    def test_tied_decision_margin_returns_follow_up_instead_of_answering(self) -> None:
        def tied_backend(state: str, questions: dict) -> dict:
            if "spec_matches" in questions:
                return {
                    "model": "fake",
                    "answers": {
                        "spec_matches": {
                            "type": "noul",
                            "value": True,
                            "probabilities": {"yes": 0.9, "no": 0.1},
                            "confidence": 0.9,
                        }
                    },
                    "usage": {},
                }
            return {
                "model": "fake",
                "answers": {
                    "answerable": {"type": "noul", "value": True, "probabilities": {"yes": 0.95, "no": 0.05}, "confidence": 0.95},
                    "measure": {
                        "type": "choice",
                        "value": "total",
                        "probabilities": {"total": 0.46, "average": 0.44, "count": 0.04, "list": 0.03, "budget_left": 0.03},
                        "confidence": 0.46,
                    },
                    "group_by": {"type": "choice", "value": "none", "probabilities": {"none": 0.9, "category": 0.1}, "confidence": 0.9},
                    "period_type": {"type": "choice", "value": "this_month", "probabilities": {"this_month": 0.9, "last_month": 0.1}, "confidence": 0.9},
                    "category": {"type": "choice", "value": "Groceries", "probabilities": {"Groceries": 0.9, "none": 0.1}, "confidence": 0.9},
                    "currency": {"type": "choice", "value": "both", "probabilities": {"both": 0.9, "EUR": 0.05, "INR": 0.05}, "confidence": 0.9},
                },
                "usage": {},
            }

        client = DecisionBridgeClient(transport=make_inprocess_transport(tied_backend))
        pipeline = SpendingDecisionPipeline(client=client, ledger=self.ledger, tie_margin=0.15)
        outcome = pipeline.ask("Groceries this month?", today=self.today)
        self.assertEqual(outcome.status, "follow_up")
        self.assertIsNone(outcome.answer)
        assert outcome.follow_up is not None
        self.assertIn("total", outcome.follow_up.lower())
        self.assertIn("average", outcome.follow_up.lower())

    def test_failed_final_spec_check_returns_follow_up(self) -> None:
        def failing_verify_backend(state: str, questions: dict) -> dict:
            if "spec_matches" in questions:
                return {
                    "model": "fake",
                    "answers": {
                        "spec_matches": {
                            "type": "noul",
                            "value": False,
                            "probabilities": {"yes": 0.25, "no": 0.75},
                            "confidence": 0.75,
                        }
                    },
                    "usage": {},
                }
            return RuleDecisionBackend().decide(state, questions)

        client = DecisionBridgeClient(transport=make_inprocess_transport(failing_verify_backend))
        pipeline = SpendingDecisionPipeline(client=client, ledger=self.ledger)
        outcome = pipeline.ask("How much did I spend on groceries this month?", today=self.today)
        self.assertEqual(outcome.status, "follow_up")
        self.assertIsNone(outcome.answer)
        self.assertIsNotNone(outcome.follow_up)

    def test_unanswerable_question_does_not_execute_query(self) -> None:
        backend = RuleDecisionBackend()
        client = DecisionBridgeClient(transport=make_inprocess_transport(backend))
        pipeline = SpendingDecisionPipeline(client=client, ledger=self.ledger)
        outcome = pipeline.ask("What is the weather in Berlin tomorrow?", today=self.today)
        self.assertEqual(outcome.status, "unanswerable")
        self.assertIsNone(outcome.spec)
        self.assertIsNone(outcome.result)
        self.assertIsNotNone(outcome.follow_up)


if __name__ == "__main__":
    unittest.main()
