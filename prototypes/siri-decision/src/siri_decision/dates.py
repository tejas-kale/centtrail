from __future__ import annotations

import calendar
import datetime as dt
import re
from dataclasses import dataclass

MONTH_NAMES: dict[str, int] = {
    "january": 1,
    "jan": 1,
    "february": 2,
    "feb": 2,
    "march": 3,
    "mar": 3,
    "april": 4,
    "apr": 4,
    "may": 5,
    "june": 6,
    "jun": 6,
    "july": 7,
    "jul": 7,
    "august": 8,
    "aug": 8,
    "september": 9,
    "sep": 9,
    "sept": 9,
    "october": 10,
    "oct": 10,
    "november": 11,
    "nov": 11,
    "december": 12,
    "dec": 12,
}

NUMBER_WORDS: dict[str, int] = {
    "one": 1,
    "a": 1,
    "two": 2,
    "three": 3,
    "four": 4,
    "five": 5,
    "six": 6,
    "seven": 7,
    "eight": 8,
    "nine": 9,
    "ten": 10,
    "eleven": 11,
    "twelve": 12,
    "fourteen": 14,
    "fifteen": 15,
    "twenty": 20,
    "thirty": 30,
    "sixty": 60,
    "ninety": 90,
}

_NUMBER_TOKEN = r"(\d+|" + "|".join(sorted(NUMBER_WORDS, key=len, reverse=True)) + r")"
_LAST_N_DAYS_RE = re.compile(
    rf"\b(?:last|past)\s+{_NUMBER_TOKEN}\s+(day|days|week|weeks)\b",
    re.IGNORECASE,
)
_MONTH_PATTERN = "|".join(sorted(MONTH_NAMES, key=len, reverse=True))
_NAMED_MONTH_RE = re.compile(
    rf"\b(?P<month>{_MONTH_PATTERN})\b(?:\s+(?P<year>20\d{{2}}))?",
    re.IGNORECASE,
)
_LIMIT_RE = re.compile(
    rf"\b(?:top|last|first|latest|recent)\s+{_NUMBER_TOKEN}(?!\s+(?:day|days|week|weeks|month|months|year|years)\b)\b",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class Period:
    start: str
    end: str

    def to_dict(self) -> dict[str, str]:
        return {"start": self.start, "end": self.end}


def _parse_number_token(token: str) -> int | None:
    lowered = token.lower()
    if lowered.isdigit():
        value = int(lowered)
        return value if value > 0 else None
    return NUMBER_WORDS.get(lowered)


def resolve_period(period_type: str, question: str, today: dt.date) -> Period | None:
    """Resolve a period_type choice plus spoken question text into start/end YYYY-MM-DD bounds."""
    if period_type == "this_month":
        start = today.replace(day=1)
        return Period(start=start.isoformat(), end=today.isoformat())

    if period_type == "last_month":
        if today.month == 1:
            year, month = today.year - 1, 12
        else:
            year, month = today.year, today.month - 1
        last_day = calendar.monthrange(year, month)[1]
        return Period(
            start=dt.date(year, month, 1).isoformat(),
            end=dt.date(year, month, last_day).isoformat(),
        )

    if period_type == "this_year":
        return Period(start=dt.date(today.year, 1, 1).isoformat(), end=today.isoformat())

    if period_type == "last_n_days":
        match = _LAST_N_DAYS_RE.search(question)
        if not match:
            if re.search(r"\b(?:last|past)\s+week\b", question, re.IGNORECASE):
                days = 7
            else:
                return None
        else:
            count = _parse_number_token(match.group(1))
            if count is None:
                return None
            unit = match.group(2).lower()
            days = count * 7 if unit.startswith("week") else count
        start = today - dt.timedelta(days=max(days - 1, 0))
        return Period(start=start.isoformat(), end=today.isoformat())

    if period_type == "named_month":
        match = _NAMED_MONTH_RE.search(question)
        if not match:
            return None
        month = MONTH_NAMES[match.group("month").lower()]
        year_str = match.group("year")
        if year_str:
            year = int(year_str)
        else:
            year = today.year - 1 if month > today.month else today.year
        last_day = calendar.monthrange(year, month)[1]
        return Period(
            start=dt.date(year, month, 1).isoformat(),
            end=dt.date(year, month, last_day).isoformat(),
        )

    if period_type == "all_time":
        return None

    return None


def extract_limit_and_sort(
    question: str,
    measure: str,
    group_by: str | None = None,
) -> tuple[dict[str, str] | None, int | None]:
    """Extract optional sort and row limit from the spoken question."""
    lowered = question.lower()
    limit: int | None = None
    limit_match = _LIMIT_RE.search(question)
    if limit_match:
        parsed = _parse_number_token(limit_match.group(1))
        if parsed is not None:
            limit = min(parsed, 100)

    sort: dict[str, str] | None = None
    if any(word in lowered for word in ("largest", "biggest", "highest", "most expensive", "top ")):
        by = "count" if measure == "count" else "amount"
        sort = {"by": by, "direction": "desc"}
    elif any(word in lowered for word in ("smallest", "lowest", "cheapest", "least")):
        by = "count" if measure == "count" else "amount"
        sort = {"by": by, "direction": "asc"}
    elif measure == "list" and any(word in lowered for word in ("latest", "recent", "last ")):
        sort = {"by": "date", "direction": "desc"}
    elif group_by is not None and limit is not None:
        by = "count" if measure == "count" else "amount"
        sort = {"by": by, "direction": "desc"}

    return sort, limit
