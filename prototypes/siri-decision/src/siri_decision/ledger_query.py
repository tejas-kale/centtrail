from __future__ import annotations

import datetime as dt
import json
import sqlite3
import subprocess
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from siri_decision.shortlist import PayeeInfo
from siri_decision.spec import QuerySpec

DEFAULT_ROW_LIMIT = 100
MAX_ROW_LIMIT = 500
MAX_SQL_BYTES = 100_000
MAX_COLUMNS = 100
MAX_RESPONSE_BYTES = 1_048_576
QUERY_TIMEOUT_SECONDS = 2.0
SUPPORTED_CURRENCIES = ("EUR", "INR")

_ALLOWED_PRAGMAS = frozenset(
    {"table_info", "table_xinfo", "index_list", "index_info", "foreign_key_list"}
)
_GROUP_EXPRESSIONS: dict[str, str] = {
    "category": "category",
    "payee": "COALESCE(payee, 'Unknown')",
    "account": "account",
    "month": "substr(reporting_date, 1, 7)",
}
_MEASURE_PROJECTIONS: dict[str, tuple[str, str]] = {
    "total": ("COALESCE(SUM(amount_cents), 0) AS total_cents, COUNT(*) AS entry_count", "total_cents"),
    "count": ("COUNT(*) AS entry_count", "entry_count"),
    "average": ("CAST(ROUND(AVG(amount_cents)) AS INTEGER) AS avg_cents, COUNT(*) AS entry_count", "avg_cents"),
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


def _sql_literal(value: Any) -> str:
    """Format a bound value as an inline SQLite literal for centtrail-mcp stdio calls."""
    if value is None:
        return "NULL"
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, (int, float)):
        return str(value)
    escaped = str(value).replace("'", "''")
    return f"'{escaped}'"


def inline_sql_params(sql: str, params: list[Any]) -> str:
    """Substitute ? placeholders with safely escaped SQLite literals for centtrail-mcp."""
    parts = sql.split("?")
    if len(parts) - 1 != len(params):
        raise ValueError("Parameter count does not match SQL placeholders.")
    out: list[str] = []
    for index, param in enumerate(params):
        out.append(parts[index])
        out.append(_sql_literal(param))
    out.append(parts[-1])
    return "".join(out)


def validate_budget_spec(spec: QuerySpec, *, current_month: str | None = None) -> None:
    """Validate that a budget_left spec matches what Centtrail's budgets view supports."""
    if spec.group_by is not None:
        raise ValueError("budget_left does not support group_by; monthly budgets are per category.")
    if spec.filters.payee or spec.filters.account:
        raise ValueError("budget_left does not support payee or account filters.")
    if spec.period is not None:
        target_month = current_month or dt.date.today().strftime("%Y-%m")
        start_month = spec.period["start"][:7]
        end_month = spec.period["end"][:7]
        if start_month != target_month or end_month != target_month:
            raise ValueError(
                f"budget_left only supports the current calendar month ({target_month}), "
                f"got {spec.period['start']} to {spec.period['end']}."
            )


def build_sql(spec: QuerySpec, *, current_month: str | None = None) -> tuple[str, list[Any]]:
    """Build fixed, parameterized SQL over Centtrail's spending and budgets views."""
    params: list[Any] = []
    where: list[str] = []

    if spec.measure == "budget_left":
        validate_budget_spec(spec, current_month=current_month)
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

    if spec.measure not in _MEASURE_PROJECTIONS:
        raise ValueError(f"Unsupported measure: {spec.measure!r}")
    metric_sql, order_col = _MEASURE_PROJECTIONS[spec.measure]

    # Always include currency in GROUP BY so EUR and INR are never summed together.
    if spec.group_by is None:
        sql = (
            f"SELECT currency, {metric_sql} "
            f"FROM spending{where_sql} "
            "GROUP BY currency ORDER BY currency ASC"
        )
        return sql, params

    group_expr = _GROUP_EXPRESSIONS[spec.group_by]
    if spec.group_by == "month" and spec.sort is None:
        order_sql = "group_key ASC, currency ASC"
    else:
        order_sql = f"{order_col} {direction}, group_key ASC, currency ASC"

    sql = (
        f"SELECT {group_expr} AS group_key, currency, {metric_sql} "
        f"FROM spending{where_sql} "
        f"GROUP BY group_key, currency ORDER BY {order_sql}"
    )
    if spec.limit is not None:
        sql += " LIMIT ?"
        params.append(spec.limit)
    return sql, params


class MCPLedgerClient:
    """Runs read-only SQL through the centtrail-mcp stdio JSON-RPC server."""

    def __init__(self, mcp_binary: str | Path, ledger_path: str | Path) -> None:
        self.mcp_binary = str(mcp_binary)
        self.ledger_path = Path(ledger_path)

    def query(self, sql: str, *, limit: int = DEFAULT_ROW_LIMIT) -> QueryResult:
        if not (1 <= limit <= MAX_ROW_LIMIT):
            raise ValueError(f"limit must be between 1 and {MAX_ROW_LIMIT}.")
        messages = [
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-06-18",
                    "clientInfo": {"name": "siri-decision", "version": "0.1.0"},
                    "capabilities": {},
                },
            },
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "query", "arguments": {"sql": sql, "limit": limit}},
            },
        ]
        stdin_payload = "\n".join(json.dumps(m) for m in messages) + "\n"
        proc = subprocess.run(
            [self.mcp_binary, "--ledger", str(self.ledger_path)],
            input=stdin_payload,
            capture_output=True,
            text=True,
            timeout=10.0,
            check=False,
        )
        if proc.returncode != 0:
            raise ReadOnlyViolationError(
                f"centtrail-mcp exited with {proc.returncode}: {proc.stderr.strip()}"
            )
        responses = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        query_resp = next((r for r in responses if r.get("id") == 2), None)
        if query_resp is None:
            raise ReadOnlyViolationError("centtrail-mcp did not return a response for query.")
        if "error" in query_resp:
            raise ReadOnlyViolationError(f"centtrail-mcp error: {query_resp['error']}")
        result_obj = query_resp.get("result", {})
        content = result_obj.get("content", [])
        text = content[0].get("text", "") if content else ""
        if result_obj.get("isError"):
            raise ReadOnlyViolationError(text or "centtrail-mcp refused the query.")
        parsed = json.loads(text)
        columns = list(parsed["columns"])
        rows = [dict(zip(columns, row)) for row in parsed["rows"]]
        return QueryResult(
            columns=columns,
            rows=rows,
            truncated=bool(parsed.get("truncated", False)),
            sql=sql,
            params=[],
        )


def _normalize_both_currency_totals(spec: QuerySpec, result: QueryResult) -> QueryResult:
    """Ensure ungrouped total queries with currency='both' always return both EUR and INR."""
    if spec.measure != "total" or spec.currency != "both" or spec.group_by is not None:
        return result
    by_currency = {row["currency"]: row for row in result.rows}
    ordered_rows = [
        by_currency.get(code, {"currency": code, "total_cents": 0, "entry_count": 0})
        for code in SUPPORTED_CURRENCIES
    ]
    return QueryResult(
        columns=result.columns or ["currency", "total_cents", "entry_count"],
        rows=ordered_rows,
        truncated=result.truncated,
        sql=result.sql,
        params=result.params,
    )


class ReadOnlyLedger:
    """Opens a Centtrail SQLite ledger strictly read-only, matching centtrail-mcp."""

    def __init__(self, path: str | Path, *, mcp_binary: str | Path | None = None) -> None:
        self.path = Path(path)
        if not self.path.exists():
            raise FileNotFoundError(f"Ledger file not found: {self.path}")
        self._mcp = MCPLedgerClient(mcp_binary, self.path) if mcp_binary is not None else None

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
        if "\x00" in sql or len(sql.encode("utf-8")) > MAX_SQL_BYTES:
            raise ReadOnlyViolationError(
                f"SQL must contain no NUL characters and be at most {MAX_SQL_BYTES} bytes."
            )
        bound = list(params or [])
        if self._mcp is not None:
            inlined = inline_sql_params(sql, bound) if bound else sql
            if len(inlined.encode("utf-8")) > MAX_SQL_BYTES:
                raise ReadOnlyViolationError(f"SQL exceeds {MAX_SQL_BYTES} bytes.")
            return self._mcp.query(inlined, limit=limit)

        conn = self._connect()
        deadline = time.monotonic() + QUERY_TIMEOUT_SECONDS
        conn.set_progress_handler(lambda: 1 if time.monotonic() >= deadline else 0, 1000)
        try:
            cursor = conn.execute(sql, bound)
            if cursor.description is None:
                raise ReadOnlyViolationError("Only read-only queries returning columns are allowed.")
            columns = [desc[0] for desc in cursor.description]
            if len(columns) > MAX_COLUMNS:
                raise ReadOnlyViolationError(f"Query returned more than {MAX_COLUMNS} columns.")
            response_bytes = len(json.dumps(columns).encode("utf-8"))
            rows: list[dict[str, Any]] = []
            truncated = False
            while True:
                raw_row = cursor.fetchone()
                if raw_row is None:
                    break
                if len(rows) == limit:
                    truncated = True
                    break
                row_values = list(raw_row)
                for val in row_values:
                    if isinstance(val, (str, bytes)) and len(val) > MAX_RESPONSE_BYTES:
                        raise ReadOnlyViolationError("A column value exceeds the 1 MiB limit.")
                row_bytes = len(json.dumps(row_values, default=str).encode("utf-8"))
                if row_bytes > MAX_RESPONSE_BYTES:
                    raise ReadOnlyViolationError("A result row exceeds the 1 MiB response limit.")
                if response_bytes + row_bytes > MAX_RESPONSE_BYTES:
                    truncated = True
                    break
                response_bytes += row_bytes
                rows.append(dict(zip(columns, row_values)))
            return QueryResult(
                columns=columns,
                rows=rows,
                truncated=truncated,
                sql=sql,
                params=bound,
            )
        except sqlite3.ProgrammingError as exc:
            raise ReadOnlyViolationError(f"Only one read-only SQL statement is allowed: {exc}") from exc
        except sqlite3.DatabaseError as exc:
            message = str(exc)
            if (
                "not authorized" in message.lower()
                or "readonly" in message.lower()
                or "interrupted" in message.lower()
            ):
                raise ReadOnlyViolationError(f"Read-only query policy refused statement: {message}") from exc
            raise
        finally:
            conn.set_progress_handler(None, 0)
            conn.close()

    def _query_all_pages(self, base_sql: str, params: list[Any] | None = None) -> list[dict[str, Any]]:
        """Paginate in chunks of MAX_ROW_LIMIT so large ledgers never drop later rows."""
        all_rows: list[dict[str, Any]] = []
        offset = 0
        base_params = list(params or [])
        while True:
            page = self.query_raw(
                f"{base_sql} LIMIT ? OFFSET ?",
                [*base_params, MAX_ROW_LIMIT, offset],
                limit=MAX_ROW_LIMIT,
            )
            all_rows.extend(page.rows)
            if len(page.rows) < MAX_ROW_LIMIT:
                break
            offset += MAX_ROW_LIMIT
        return all_rows

    def execute_spec(self, spec: QuerySpec, *, current_month: str | None = None) -> QueryResult:
        sql, params = build_sql(spec, current_month=current_month)
        result = self.query_raw(sql, params)
        return _normalize_both_currency_totals(spec, result)

    def load_metadata(self) -> LedgerMetadata:
        categories_rows = self._query_all_pages(
            "SELECT name FROM effective_category "
            "WHERE is_removed = 0 AND counts_as_spending = 1 ORDER BY name ASC, id ASC"
        )
        categories = [row["name"] for row in categories_rows if row["name"]]

        accounts_rows = self._query_all_pages(
            "SELECT name FROM effective_account WHERE is_removed = 0 ORDER BY name ASC, id ASC"
        )
        accounts = [row["name"] for row in accounts_rows if row["name"]]

        payee_rows = self._query_all_pages(
            "SELECT id, name FROM counterparty ORDER BY name ASC, id ASC"
        )
        alias_rows = self._query_all_pages(
            "SELECT counterparty_id, name FROM counterparty_alias ORDER BY counterparty_id ASC, name ASC, id ASC"
        )
        aliases_by_id: dict[str, list[str]] = {}
        for row in alias_rows:
            alias = row["name"]
            if alias:
                bucket = aliases_by_id.setdefault(row["counterparty_id"], [])
                if alias not in bucket:
                    bucket.append(alias)

        payees = [
            PayeeInfo(name=row["name"], aliases=tuple(aliases_by_id.get(row["id"], [])))
            for row in payee_rows
            if row["name"]
        ]
        return LedgerMetadata(categories=categories, payees=payees, accounts=accounts)
