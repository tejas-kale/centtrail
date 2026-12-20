from __future__ import annotations

import datetime as dt
import unittest

from siri_decision.dates import Period, extract_limit_and_sort, resolve_period
from siri_decision.shortlist import PayeeInfo, shortlist_accounts, shortlist_payees


class DateResolverTests(unittest.TestCase):
    def setUp(self) -> None:
        self.today = dt.date(2026, 12, 21)

    def test_this_month_matches_issue_example(self) -> None:
        self.assertEqual(
            resolve_period("this_month", "How much did I spend on groceries this month?", self.today),
            Period(start="2026-12-01", end="2026-12-21"),
        )

    def test_last_month_handles_january_rollover(self) -> None:
        self.assertEqual(
            resolve_period("last_month", "last month", dt.date(2026, 1, 15)),
            Period(start="2025-12-01", end="2025-12-31"),
        )
        self.assertEqual(
            resolve_period("last_month", "last month", self.today),
            Period(start="2026-11-01", end="2026-11-30"),
        )

    def test_this_year(self) -> None:
        self.assertEqual(
            resolve_period("this_year", "this year", self.today),
            Period(start="2026-01-01", end="2026-12-21"),
        )

    def test_last_n_days_supports_digits_words_and_weeks(self) -> None:
        self.assertEqual(
            resolve_period("last_n_days", "How much in the last 7 days?", self.today),
            Period(start="2026-12-15", end="2026-12-21"),
        )
        self.assertEqual(
            resolve_period("last_n_days", "spending over the past two weeks", self.today),
            Period(start="2026-12-08", end="2026-12-21"),
        )
        self.assertEqual(
            resolve_period("last_n_days", "last 30 days", self.today),
            Period(start="2026-11-22", end="2026-12-21"),
        )

    def test_named_month_resolves_year_and_month_bounds(self) -> None:
        self.assertEqual(
            resolve_period("named_month", "How much did I spend in November?", self.today),
            Period(start="2026-11-01", end="2026-11-30"),
        )
        self.assertEqual(
            resolve_period("named_month", "Groceries in Feb 2024", self.today),
            Period(start="2024-02-01", end="2024-02-29"),
        )
        # Future month without explicit year resolves to previous year.
        self.assertEqual(
            resolve_period("named_month", "How much in November?", dt.date(2026, 3, 10)),
            Period(start="2025-11-01", end="2025-11-30"),
        )

    def test_all_time_returns_none(self) -> None:
        self.assertIsNone(resolve_period("all_time", "all time spending", self.today))

    def test_extract_limit_and_sort(self) -> None:
        sort, limit = extract_limit_and_sort("Show my top 5 largest expenses this month", "list")
        self.assertEqual(limit, 5)
        self.assertEqual(sort, {"by": "amount", "direction": "desc"})

        sort2, limit2 = extract_limit_and_sort("List my last 3 grocery purchases", "list")
        self.assertEqual(limit2, 3)
        self.assertEqual(sort2, {"by": "date", "direction": "desc"})


class ShortlistTests(unittest.TestCase):
    def setUp(self) -> None:
        self.payees = [
            PayeeInfo(name="REWE", aliases=("REWE Markt",)),
            PayeeInfo(name="Edeka", aliases=()),
            PayeeInfo(name="Amazon", aliases=("AMZN MKTP", "Amazon.de")),
            PayeeInfo(name="Swiggy", aliases=("Bundl Technologies",)),
            PayeeInfo(name="Deutsche Bahn", aliases=("DB Vertrieb",)),
        ]

    def test_shortlists_exact_and_fuzzy_payees(self) -> None:
        self.assertEqual(
            shortlist_payees("How much did I spend at Rewe last month?", self.payees)[:1],
            ["REWE"],
        )
        # Fuzzy typo
        self.assertEqual(
            shortlist_payees("How much did I spend at Swigy?", self.payees)[:1],
            ["Swiggy"],
        )

    def test_shortlists_canonical_payee_from_alias(self) -> None:
        self.assertEqual(
            shortlist_payees("What did I pay AMZN MKTP this year?", self.payees)[:1],
            ["Amazon"],
        )

    def test_returns_empty_when_no_payee_mentioned(self) -> None:
        self.assertEqual(
            shortlist_payees("How much did I spend on groceries last month?", self.payees),
            [],
        )

    def test_shortlists_accounts(self) -> None:
        accounts = ["N26", "Revolut", "HDFC Bank", "Cash"]
        self.assertEqual(
            shortlist_accounts("Total spent from HDFC Bank this month", accounts),
            ["HDFC Bank"],
        )


if __name__ == "__main__":
    unittest.main()
