from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

VALID_MEASURES = ("total", "count", "average", "list", "budget_left")
VALID_CURRENCIES = ("EUR", "INR", "both")
VALID_GROUP_BY = (None, "category", "payee", "account", "month")
VALID_PERIOD_TYPES = (
    "this_month",
    "last_month",
    "this_year",
    "last_n_days",
    "named_month",
    "all_time",
)


@dataclass(frozen=True)
class QueryFilters:
    category: list[str] = field(default_factory=list)
    payee: list[str] = field(default_factory=list)
    account: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, list[str]]:
        return {
            "category": list(self.category),
            "payee": list(self.payee),
            "account": list(self.account),
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any] | None) -> "QueryFilters":
        if not data:
            return cls()
        return cls(
            category=list(data.get("category") or []),
            payee=list(data.get("payee") or []),
            account=list(data.get("account") or []),
        )


@dataclass(frozen=True)
class QuerySpec:
    measure: str
    currency: str
    group_by: str | None
    period: dict[str, str] | None
    filters: QueryFilters = field(default_factory=QueryFilters)
    sort: dict[str, str] | None = None
    limit: int | None = None

    def __post_init__(self) -> None:
        if self.measure not in VALID_MEASURES:
            raise ValueError(f"Unsupported measure: {self.measure!r}")
        if self.currency not in VALID_CURRENCIES:
            raise ValueError(f"Unsupported currency: {self.currency!r}")
        if self.group_by not in VALID_GROUP_BY:
            raise ValueError(f"Unsupported group_by: {self.group_by!r}")
        if self.limit is not None and not (1 <= self.limit <= 500):
            raise ValueError(f"limit must be between 1 and 500, got {self.limit!r}")

    def to_dict(self) -> dict[str, Any]:
        return {
            "measure": self.measure,
            "currency": self.currency,
            "group_by": self.group_by,
            "period": dict(self.period) if self.period is not None else None,
            "filters": self.filters.to_dict(),
            "sort": dict(self.sort) if self.sort is not None else None,
            "limit": self.limit,
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "QuerySpec":
        return cls(
            measure=data["measure"],
            currency=data["currency"],
            group_by=data.get("group_by"),
            period=data.get("period"),
            filters=QueryFilters.from_dict(data.get("filters")),
            sort=data.get("sort"),
            limit=data.get("limit"),
        )
