from __future__ import annotations

import os
import sqlite3
import tempfile
import unittest
from pathlib import Path

from siri_decision.formatter import format_answer
from siri_decision.ledger_query import ReadOnlyLedger, ReadOnlyViolationError, build_sql
from siri_decision.spec import QueryFilters, QuerySpec


def create_sample_ledger(db_path: Path) -> None:
    """Create a realistic Centtrail ledger with exact views from LedgerStore.swift."""
    conn = sqlite3.connect(str(db_path))
    conn.executescript(
        """
        CREATE TABLE reference_customization (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT,
            is_removed INTEGER NOT NULL DEFAULT 0
        ) STRICT;

        CREATE TABLE account (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL DEFAULT '',
            currency TEXT NOT NULL DEFAULT 'EUR',
            can_migrate_currency INTEGER NOT NULL DEFAULT 0
        ) STRICT;

        CREATE TABLE category (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL DEFAULT '',
            counts_as_spending INTEGER NOT NULL DEFAULT 1
        ) STRICT;

        CREATE TABLE counterparty (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL DEFAULT '',
            default_category_id TEXT REFERENCES category(id) ON DELETE SET NULL
        ) STRICT;

        CREATE TABLE counterparty_alias (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL DEFAULT '',
            counterparty_id TEXT NOT NULL REFERENCES counterparty(id) ON DELETE CASCADE
        ) STRICT;

        CREATE TABLE entry (
            id TEXT PRIMARY KEY NOT NULL,
            amount_cents INTEGER NOT NULL DEFAULT 0,
            kind TEXT NOT NULL DEFAULT 'expense',
            counterparty_id TEXT REFERENCES counterparty(id) ON DELETE SET NULL,
            reporting_date TEXT NOT NULL DEFAULT '',
            category_id TEXT REFERENCES category(id) ON DELETE SET NULL,
            category_provenance TEXT NOT NULL DEFAULT 'inherited',
            note TEXT,
            trashed_on TEXT,
            account_id TEXT REFERENCES account(id) ON DELETE SET NULL,
            destination_account_id TEXT REFERENCES account(id) ON DELETE SET NULL,
            needs_review INTEGER NOT NULL DEFAULT 0,
            received_amount_cents INTEGER
        ) STRICT;

        CREATE TABLE budget (
            id TEXT PRIMARY KEY NOT NULL,
            category_id TEXT NOT NULL REFERENCES category(id) ON DELETE CASCADE,
            currency TEXT NOT NULL DEFAULT 'EUR',
            amount_cents INTEGER NOT NULL DEFAULT 0
        ) STRICT;

        CREATE VIEW effective_category AS
            SELECT category.rowid AS rowid, category.id,
                COALESCE(custom.name, category.name) AS name, category.counts_as_spending,
                COALESCE(custom.is_removed, 0) AS is_removed
            FROM category LEFT JOIN reference_customization AS custom ON custom.id = category.id;

        CREATE VIEW effective_account AS
            SELECT account.rowid AS rowid, account.id,
                COALESCE(custom.name, account.name) AS name,
                account.currency,
                COALESCE(custom.is_removed, 0) AS is_removed
            FROM account LEFT JOIN reference_customization AS custom ON custom.id = account.id;

        CREATE VIEW spending AS
            SELECT entry.id, entry.reporting_date, entry.amount_cents,
                entry.amount_cents / 100.0 AS amount, account.currency AS currency,
                counterparty.name AS payee, category.name AS category,
                account.name AS account, entry.account_id, entry.category_id,
                entry.counterparty_id AS payee_id
            FROM entry
            JOIN effective_category AS category ON category.id = entry.category_id
            JOIN effective_account AS account ON account.id = entry.account_id
            LEFT JOIN counterparty ON counterparty.id = entry.counterparty_id
            WHERE entry.kind = 'expense' AND entry.trashed_on IS NULL
                AND category.counts_as_spending = 1;

        CREATE VIEW budgets AS
            SELECT budget.id, budget.category_id, category.name AS category,
                budget.currency,
                budget.amount_cents AS budget_cents,
                budget.amount_cents / 100.0 AS budget_amount,
                COALESCE(SUM(spending.amount_cents), 0) AS spent_cents,
                COALESCE(SUM(spending.amount_cents), 0) / 100.0 AS spent_amount,
                CASE WHEN budget.amount_cents > 0
                    THEN COALESCE(SUM(spending.amount_cents), 0) * 1.0 / budget.amount_cents
                    ELSE 0.0
                END AS fraction
            FROM budget
            JOIN effective_category AS category ON category.id = budget.category_id
            LEFT JOIN spending ON spending.category_id = budget.category_id
                AND spending.currency = budget.currency
                AND substr(spending.reporting_date, 1, 7) = strftime('%Y-%m', 'now', 'localtime')
            WHERE category.is_removed = 0 AND category.counts_as_spending = 1
            GROUP BY budget.id;
        """
    )

    # Seed accounts, categories, payees, aliases, budgets, and entries.
    conn.executemany(
        "INSERT INTO account (id, name, currency) VALUES (?, ?, ?)",
        [
            ("acc-n26", "N26", "EUR"),
            ("acc-rev", "Revolut", "EUR"),
            ("acc-hdfc", "HDFC Bank", "INR"),
        ],
    )
    conn.executemany(
        "INSERT INTO category (id, name, counts_as_spending) VALUES (?, ?, ?)",
        [
            ("cat-groc", "Groceries", 1),
            ("cat-rest", "Restaurants", 1),
            ("cat-util", "Utilities", 1),
            ("cat-sav", "Savings", 0),
        ],
    )
    conn.executemany(
        "INSERT INTO counterparty (id, name, default_category_id) VALUES (?, ?, ?)",
        [
            ("pay-rewe", "REWE", "cat-groc"),
            ("pay-edeka", "Edeka", "cat-groc"),
            ("pay-swiggy", "Swiggy", "cat-rest"),
            ("pay-amazon", "Amazon", "cat-util"),
        ],
    )
    conn.execute(
        "INSERT INTO counterparty_alias (id, name, counterparty_id) VALUES (?, ?, ?)",
        ("al-1", "AMZN MKTP", "pay-amazon"),
    )
    conn.executemany(
        "INSERT INTO budget (id, category_id, currency, amount_cents) VALUES (?, ?, ?, ?)",
        [
            ("bud-1", "cat-groc", "EUR", 30000),
            ("bud-2", "cat-rest", "INR", 1000000),
        ],
    )
    conn.executemany(
        """
        INSERT INTO entry
            (id, amount_cents, kind, counterparty_id, reporting_date, category_id, account_id, trashed_on)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            # Current month (2026-12) EUR groceries
            ("e1", 4550, "expense", "pay-rewe", "2026-12-05", "cat-groc", "acc-n26", None),
            ("e2", 3450, "expense", "pay-edeka", "2026-12-12", "cat-groc", "acc-rev", None),
            # Current month (2026-12) INR groceries & restaurants
            ("e3", 250000, "expense", "pay-swiggy", "2026-12-10", "cat-groc", "acc-hdfc", None),
            ("e4", 150000, "expense", "pay-swiggy", "2026-12-15", "cat-rest", "acc-hdfc", None),
            # Last month (2026-11) EUR restaurants
            ("e5", 6000, "expense", "pay-rewe", "2026-11-18", "cat-rest", "acc-n26", None),
            # Excluded rows: refund (income), trashed expense, non-spending category
            ("e6", 2000, "income", "pay-rewe", "2026-12-11", "cat-groc", "acc-n26", None),
            ("e7", 9999, "expense", "pay-rewe", "2026-12-14", "cat-groc", "acc-n26", "2026-12-14"),
            ("e8", 50000, "expense", "pay-amazon", "2026-12-16", "cat-sav", "acc-n26", None),
        ],
    )
    conn.commit()
    conn.close()


class LedgerQueryAndFormatterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmpdir.name) / "ledger-copy.sqlite"
        create_sample_ledger(self.db_path)

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def test_never_adds_eur_and_inr_together_when_currency_is_both(self) -> None:
        ledger = ReadOnlyLedger(self.db_path)
        spec = QuerySpec(
            measure="total",
            currency="both",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(category=["Groceries"]),
        )
        result = ledger.execute_spec(spec)
        # EUR = 4550 + 3450 = 8000 (€80.00), INR = 250000 (₹2,500.00); refund and trashed excluded.
        by_currency = {row["currency"]: row["total_cents"] for row in result.rows}
        self.assertEqual(by_currency, {"EUR": 8000, "INR": 250000})

        sentence = format_answer(spec, result)
        self.assertIn("€80.00", sentence)
        self.assertIn("₹2,500.00", sentence)
        self.assertNotIn("2580", sentence)

    def test_single_currency_filter_and_budget_left(self) -> None:
        ledger = ReadOnlyLedger(self.db_path)
        spec = QuerySpec(
            measure="budget_left",
            currency="EUR",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(category=["Groceries"]),
        )
        result = ledger.execute_spec(spec)
        self.assertEqual(len(result.rows), 1)
        self.assertEqual(result.rows[0]["budget_cents"], 30000)
        self.assertEqual(result.rows[0]["spent_cents"], 8000)
        self.assertEqual(result.rows[0]["remaining_cents"], 22000)

        sentence = format_answer(spec, result)
        self.assertIn("€220.00", sentence)
        self.assertIn("Groceries", sentence)

    def test_read_only_enforcement_blocks_writes_and_preserves_file(self) -> None:
        before_stat = os.stat(self.db_path)
        ledger = ReadOnlyLedger(self.db_path)
        with self.assertRaises(ReadOnlyViolationError):
            ledger.query_raw("DELETE FROM entry")
        after_stat = os.stat(self.db_path)
        self.assertEqual(before_stat.st_mtime_ns, after_stat.st_mtime_ns)
        self.assertEqual(before_stat.st_size, after_stat.st_size)

    def test_grouped_total_keeps_currencies_separate(self) -> None:
        ledger = ReadOnlyLedger(self.db_path)
        spec = QuerySpec(
            measure="total",
            currency="both",
            group_by="category",
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(),
        )
        result = ledger.execute_spec(spec)
        keys = {(r["group_key"], r["currency"]): r["total_cents"] for r in result.rows}
        self.assertEqual(
            keys,
            {
                ("Groceries", "EUR"): 8000,
                ("Groceries", "INR"): 250000,
                ("Restaurants", "INR"): 150000,
            },
        )
        sentence = format_answer(spec, result)
        self.assertIn("Groceries", sentence)
        self.assertIn("€80.00", sentence)
        self.assertIn("₹2,500.00", sentence)

    def test_list_and_average_and_count_measures(self) -> None:
        ledger = ReadOnlyLedger(self.db_path)
        avg_spec = QuerySpec(
            measure="average",
            currency="EUR",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(category=["Groceries"]),
        )
        avg_res = ledger.execute_spec(avg_spec)
        self.assertEqual(avg_res.rows[0]["avg_cents"], 4000)
        self.assertIn("€40.00", format_answer(avg_spec, avg_res))

        count_spec = QuerySpec(
            measure="count",
            currency="EUR",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(category=["Groceries"]),
        )
        count_res = ledger.execute_spec(count_spec)
        self.assertEqual(count_res.rows[0]["entry_count"], 2)
        self.assertIn("2", format_answer(count_spec, count_res))

        list_spec = QuerySpec(
            measure="list",
            currency="EUR",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(category=["Groceries"]),
            sort={"by": "amount", "direction": "desc"},
            limit=2,
        )
        list_res = ledger.execute_spec(list_spec)
        self.assertEqual([r["payee"] for r in list_res.rows], ["REWE", "Edeka"])
        self.assertIn("REWE €45.50", format_answer(list_spec, list_res))

    def test_loads_metadata_including_aliases(self) -> None:
        ledger = ReadOnlyLedger(self.db_path)
        meta = ledger.load_metadata()
        self.assertEqual(meta.categories, ["Groceries", "Restaurants", "Utilities"])
        self.assertEqual(meta.accounts, ["HDFC Bank", "N26", "Revolut"])
        amazon = next(p for p in meta.payees if p.name == "Amazon")
        self.assertEqual(amazon.aliases, ("AMZN MKTP",))

    def test_build_sql_uses_parameters_not_interpolation(self) -> None:
        spec = QuerySpec(
            measure="total",
            currency="EUR",
            group_by=None,
            period={"start": "2026-12-01", "end": "2026-12-21"},
            filters=QueryFilters(payee=["REWE'; DROP TABLE entry; --"]),
        )
        sql, params = build_sql(spec)
        self.assertNotIn("DROP TABLE", sql)
        self.assertIn("REWE'; DROP TABLE entry; --", params)


if __name__ == "__main__":
    unittest.main()
