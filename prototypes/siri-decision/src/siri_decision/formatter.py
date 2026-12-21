from __future__ import annotations

from siri_decision.ledger_query import SUPPORTED_CURRENCIES, QueryResult
from siri_decision.spec import QuerySpec


def format_money(cents: int, currency: str) -> str:
    """Format exact integer minor units with currency symbol, never combining currencies."""
    sign = "-" if cents < 0 else ""
    major = abs(cents) / 100.0
    if currency == "EUR":
        return f"{sign}€{major:,.2f}"
    if currency == "INR":
        return f"{sign}₹{major:,.2f}"
    return f"{sign}{currency} {major:,.2f}"


def _describe_scope(spec: QuerySpec) -> str:
    parts: list[str] = []
    if spec.filters.category:
        parts.append(f"on {', '.join(spec.filters.category)}")
    if spec.filters.payee:
        parts.append(f"at {', '.join(spec.filters.payee)}")
    if spec.filters.account:
        parts.append(f"from {', '.join(spec.filters.account)}")
    if spec.period is not None:
        parts.append(f"from {spec.period['start']} to {spec.period['end']}")
    else:
        parts.append("across all time")
    return " ".join(parts)


def format_answer(spec: QuerySpec, result: QueryResult) -> str:
    """Render a one-sentence spoken answer from a QuerySpec and its QueryResult."""
    scope = _describe_scope(spec)

    if spec.measure == "budget_left":
        if not result.rows:
            return f"No active budget matched your request ({scope})."
        parts = []
        for row in result.rows:
            rem = format_money(int(row["remaining_cents"]), row["currency"])
            spent = format_money(int(row["spent_cents"]), row["currency"])
            budget = format_money(int(row["budget_cents"]), row["currency"])
            parts.append(f"{row['category']} has {rem} left this month ({spent} spent of {budget})")
        return "; ".join(parts) + "."

    if spec.measure == "total" and spec.group_by is None and spec.currency == "both":
        by_currency = {row["currency"]: int(row["total_cents"]) for row in result.rows}
        amounts = [format_money(by_currency.get(code, 0), code) for code in SUPPORTED_CURRENCIES]
        return f"You spent {' and '.join(amounts)} {scope}."

    if not result.rows:
        return f"No matching spending entries were found {scope}."

    if spec.measure == "list":
        items = [
            f"{row['payee']} {format_money(int(row['amount_cents']), row['currency'])} ({row['reporting_date']})"
            for row in result.rows[:5]
        ]
        return f"Found {len(result.rows)} entries {scope}: {', '.join(items)}."

    if spec.group_by is not None:
        items = []
        for row in result.rows[:5]:
            if spec.measure == "total":
                val = format_money(int(row["total_cents"]), row["currency"])
            elif spec.measure == "average":
                val = format_money(int(row["avg_cents"]), row["currency"])
            else:
                val = f"{row['entry_count']} entries ({row['currency']})"
            items.append(f"{row['group_key']} {val}")
        label = spec.measure.replace("_", " ")
        return f"Spending {label} by {spec.group_by} {scope}: {', '.join(items)}."

    if spec.measure == "total":
        amounts = [format_money(int(row["total_cents"]), row["currency"]) for row in result.rows]
        return f"You spent {' and '.join(amounts)} {scope}."

    if spec.measure == "average":
        amounts = [format_money(int(row["avg_cents"]), row["currency"]) for row in result.rows]
        return f"Your average spending {scope} was {' and '.join(amounts)}."

    if spec.measure == "count":
        counts = [f"{row['entry_count']} in {row['currency']}" for row in result.rows]
        total_entries = sum(int(row["entry_count"]) for row in result.rows)
        if len(counts) == 1:
            word = "entry" if total_entries == 1 else "entries"
            return f"You had {total_entries} spending {word} {scope}."
        return f"You had {total_entries} spending entries ({', '.join(counts)}) {scope}."

    return f"Found {len(result.rows)} rows {scope}."
