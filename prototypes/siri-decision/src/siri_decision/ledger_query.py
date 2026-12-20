from __future__ import annotations

import sqlite3
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from siri_decision.shortlist import PayeeInfo
from siri_decision.spec import QuerySpec

DEFAULT_ROW_LIMIT = 100
MAX_ROW_LIMIT = 500
QUERY_TIMEOUT_SECONDS = 2.0

_ALLOWED_PRAGMAS = frozenset(
    {"table_info", "table_xinfo", "index_list", "index_info", "foreign_key_list"}
)
_GROUP_EXPRESSIONS: dict[str, str] = {
    "category": "category",
    "payee": "COALESCE(payee, 'Unknown')",
    "account": "account",
    "month": "substr(reporting_date, 1, 7)",
}


class ReadOnlyViolationError(RuntimeError):
    """Raised when a query violates Centtrail's read-only SQLite policy."""


@dataclass(frozen=True)
class LedgerMetadata:
    categories: list[str]
    payees: list[PayeeInfo]
    accounts: list[str]


@dataclass(frozen=True)
class QueryResult:
    columns: list[str]
    rows: list[dict[str, Any]]
    truncated: bool
    sql: str
    params: list[Any]


def _authorizer(
    action: int,
    arg1: str | None,
    arg2: str | None,
    dbname: str | None,
    source: str | None,
) -> int:
    # Mirrors AnalysisDatabase in Sources/Ledger/Analysis.swift.
    allowed_actions = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ}
    if hasattr(sqlite3, "SQLITE_RECURSIVE"):
        allowed_actions.add(sqlite3.SQLITE_RECURSIVE)
    if action in allowed_actions:
        return sqlite3.SQLITE_OK
    if action == sqlite3.SQLITE_FUNCTION:
        if arg2 and arg2.lower() == "load_extension":
            return sqlite3.SQLITE_DENY
        return sqlite3.SQLITE_OK
    if action == sqlite3.SQLITE_PRAGMA:
        name = (arg1 or "").lower()
        if name in _ALLOWED_PRAGMAS or (name == "query_only" and arg2 is None):
            return sqlite3.SQLITE_OK
        return sqlite3.SQLITE_DENY
    return sqlite3.SQLITE_DENY


def _in_clause(column: str, values: list[str], params: list[Any]) -> str:
    placeholders = ", ".join("?" for _ in values)
    params.extend(values)
    return f"{column} IN ({placeholders})"


def build_sql(spec: QuerySpec) -> tuple[str, list[Any]]:
    """Build fixed, parameterized SQL over Centtrail's spending and budgets views."""
    params: list[Any] = []
    where: list[str] = []

    if spec.measure == "budget_left":
        if spec.currency != "both":
            where.append("currency = ?")
            params.append(spec.currency)
        if spec.filters.category:
            where.append(_in_clause("category", spec.filters.category, params))
        where_sql = f" WHERE {' AND '.join(where)}" if where else ""
        sql = (
            "SELECT category, currency, budget_cents, spent_cents, "
            "(budget_cents - spent_cents) AS remaining_cents "
            f"FROM budgets{where_sql} "
            "ORDER BY currency ASC, category ASC"
        )
        if spec.limit is not None:
            sql += " LIMIT ?"
            params.append(spec.limit)
        return sql, params

    if spec.currency != "both":
        where.append("currency = ?")
        params.append(spec.currency)
    if spec.period is not None:
        where.append("reporting_date >= ? AND reporting_date <= ?")
        params.extend([spec.period["start"], spec.period["end"]])
    if spec.filters.category:
        where.append(_in_clause("category", spec.filters.category, params))
    if spec.filters.payee:
        where.append(_in_clause("payee", spec.filters.payee, params))
    if spec.filters.account:
        where.append(_in_clause("account", spec.filters.account, params))

    where_sql = f" WHERE {' AND '.join(where)}" if where else ""
    direction = "ASC" if (spec.sort and spec.sort.get("direction") == "asc") else "DESC"

    if spec.measure == "list":
        sort_by = spec.sort.get("by") if spec.sort else "date"
        if sort_by == "amount":
            order_sql = f"amount_cents {direction}, reporting_date DESC"
        else:
            order_sql = f"reporting_date {direction}, amount_cents DESC"
        row_limit = spec.limit if spec.limit is not None else 5
        sql = (
            "SELECT reporting_date, COALESCE(payee, 'Unknown') AS payee, "
            "category, account, currency, amount_cents "
            f"FROM spending{where_sql} "
            f"ORDER BY {order_sql} LIMIT ?"
        )
        params.append(row_limit)
        return sql, params

    if spec.group_by is None:
        # Always GROUP BY currency so EUR and INR are never summed together.
        if spec.measure == "total":
            sql = (
                "SELECT currency, COALESCE(SUM(amount_cents), 0) AS total_cents, "
                "COUNT(*) AS entry_count "
                f"FROM spending{where_sql} "
                "GROUP BY currency ORDER BY currency ASC"
            )
        elif spec.measure == "count":
            sql = (
                "SELECT currency, COUNT(*) AS entry_count "
                f"FROM spending{where_sql} "
                "GROUP BY currency ORDER BY currency ASC"
            )
        elif spec.measure == "average":
            sql = (
                "SELECT currency, CAST(ROUND(AVG(amount_cents)) AS INTEGER) AS avg_cents, "
                "COUNT(*) AS entry_count "
                f"FROM spending{where_sql} "
                "GROUP BY currency ORDER BY currency ASC"
            )
        else:
            raise ValueError(f"Unsupported measure: {spec.measure!r}")
        return sql, params

    group_expr = _GROUP_EXPRESSIONS[spec.group_by]
    if spec.measure == "total":
        metric_sql = "COALESCE(SUM(amount_cents), 0) AS total_cents, COUNT(*) AS entry_count"
        default_order = f"total_cents {direction}, group_key ASC"
    elif spec.measure == "count":
        metric_sql = "COUNT(*) AS entry_count"
        default_order = f"entry_count {direction}, group_key ASC"
    elif spec.measure == "average":
        metric_sql = "CAST(ROUND(AVG(amount_cents)) AS INTEGER) AS avg_cents, COUNT(*) AS entry_count"
        default_order = f"avg_cents {direction}, group_key ASC"
    else:
        raise ValueError(f"Unsupported grouped measure: {spec.measure!r}")

    if spec.group_by == "month" and spec.sort is None:
        order_sql = "group_key ASC, currency ASC"
    else:
        order_sql = f"{default_order}, currency ASC"

    sql = (
        f"SELECT {group_expr} AS group_key, currency, {metric_sql} "
        f"FROM spending{where_sql} "
        f"GROUP BY group_key, currency ORDER BY {order_sql}"
    )
    if spec.limit is not None:
        sql += " LIMIT ?"
        params.append(spec.limit)
    return sql, params


class ReadOnlyLedger:
    """Opens a Centtrail SQLite ledger strictly read-only, matching centtrail-mcp."""

    def __init__(self, path: str | Path) -> None:
        self.path = Path(path)
        if not self.path.exists():
            raise FileNotFoundError(f"Ledger file not found: {self.path}")

    def _connect(self) -> sqlite3.Connection:
        encoded = urllib.parse.quote(str(self.path.resolve()), safe="/")
        uri = f"file:{encoded}?mode=ro"
        conn = sqlite3.connect(uri, uri=True, timeout=QUERY_TIMEOUT_SECONDS)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only = ON")
        conn.set_authorizer(_authorizer)
        return conn

    def query_raw(
        self,
        sql: str,
        params: list[Any] | None = None,
        *,
        limit: int = DEFAULT_ROW_LIMIT,
    ) -> QueryResult:
        if not (1 <= limit <= MAX_ROW_LIMIT):
            raise ValueError(f"limit must be between 1 and {MAX_ROW_LIMIT}.")
        if "\x00" in sql:
            raise ReadOnlyViolationError("SQL must not contain NUL bytes.")
        bound = list(params or [])
        conn = self._connect()
        deadline = time.monotonic() + QUERY_TIMEOUT_SECONDS
        conn.set_progress_handler(lambda: 1 if time.monotonic() >= deadline else 0, 1000)
        try:
            cursor = conn.execute(sql, bound)
            if cursor.description is None:
                raise ReadOnlyViolationError("Only read-only queries returning columns are allowed.")
            columns = [desc[0] for desc in cursor.description]
            fetched = cursor.fetchmany(limit + 1)
            truncated = len(fetched) > limit
            rows = [dict(row) for row in fetched[:limit]]
            return QueryResult(
                columns=columns,
                rows=rows,
                truncated=truncated,
                sql=sql,
                params=bound,
            )
        except sqlite3.DatabaseError as exc:
            message = str(exc)
            if "not authorized" in message.lower() or "readonly" in message.lower():
                raise ReadOnlyViolationError(f"Read-only query policy refused statement: {message}") from exc
            raise
        finally:
            conn.set_progress_handler(None, 0)
            conn.close()

    def execute_spec(self, spec: QuerySpec) -> QueryResult:
        sql, params = build_sql(spec)
        return self.query_raw(sql, params)

    def load_metadata(self) -> LedgerMetadata:
        categories_res = self.query_raw(
            "SELECT name FROM effective_category "
            "WHERE is_removed = 0 AND counts_as_spending = 1 ORDER BY name ASC",
            limit=MAX_ROW_LIMIT,
        )
        categories = [row["name"] for row in categories_res.rows if row["name"]]

        accounts_res = self.query_raw(
            "SELECT name FROM effective_account WHERE is_removed = 0 ORDER BY name ASC",
            limit=MAX_ROW_LIMIT,
        )
        accounts = [row["name"] for row in accounts_res.rows if row["name"]]

        payees_res = self.query_raw(
            "SELECT counterparty.id, counterparty.name, counterparty_alias.name AS alias "
            "FROM counterparty "
            "LEFT JOIN counterparty_alias ON counterparty_alias.counterparty_id = counterparty.id "
            "ORDER BY counterparty.name ASC",
            limit=MAX_ROW_LIMIT,
        )
        grouped_aliases: dict[str, list[str]] = {}
        for row in payees_res.rows:
            name = row["name"]
            if not name:
                continue
            grouped_aliases.setdefault(name, [])
            alias = row["alias"]
            if alias and alias not in grouped_aliases[name]:
                grouped_aliases[name].append(alias)

        payees = [PayeeInfo(name=name, aliases=tuple(aliases)) for name, aliases in grouped_aliases.items()]
        return LedgerMetadata(categories=categories, payees=payees, accounts=accounts)
