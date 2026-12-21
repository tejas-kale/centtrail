from __future__ import annotations

import datetime as dt
import json
import time
from dataclasses import dataclass
from typing import Any

from siri_decision.client import DecisionAnswer, DecisionBridgeClient
from siri_decision.dates import extract_limit_and_sort, resolve_period
from siri_decision.formatter import format_answer
from siri_decision.ledger_query import LedgerMetadata, QueryResult, ReadOnlyLedger
from siri_decision.shortlist import shortlist_accounts, shortlist_payees
from siri_decision.spec import QueryFilters, QuerySpec

DEFAULT_TIE_MARGIN = 0.15


@dataclass(frozen=True)
class PipelineOutcome:
    question: str
    status: str  # "answered" | "follow_up" | "unanswerable"
    spec: QuerySpec | None
    decisions: dict[str, DecisionAnswer]
    verification: DecisionAnswer | None
    answer: str | None
    follow_up: str | None
    result: QueryResult | None
    latency_ms: float


def _build_optional_choice(
    instructions: str,
    none_description: str,
    options: list[str],
    option_template: str,
) -> dict[str, Any]:
    criteria = {"none": none_description}
    for opt in options:
        criteria[opt] = option_template.format(opt=opt)
    return {
        "type": "choice",
        "instructions": instructions,
        "criteria": criteria,
    }


def _build_decision_questions(
    categories: list[str],
    payee_shortlist: list[str],
    account_shortlist: list[str],
) -> dict[str, dict[str, Any]]:
    questions: dict[str, dict[str, Any]] = {
        "answerable": {
            "type": "noul",
            "instructions": "Is this a spending or budget question that a personal expense ledger can answer?",
        },
        "measure": {
            "type": "choice",
            "instructions": "Which measure is the user asking for?",
            "criteria": {
                "total": "Total amount spent (sum of expenses).",
                "count": "Number of spending entries or transactions.",
                "average": "Average amount per spending entry.",
                "list": "List of individual spending entries.",
                "budget_left": "Remaining monthly budget allowance for a category.",
            },
        },
        "group_by": {
            "type": "choice",
            "instructions": "How should the results be grouped?",
            "criteria": {
                "none": "No grouping; return a single aggregate or list.",
                "category": "Group results by spending category.",
                "payee": "Group results by payee or merchant.",
                "account": "Group results by bank or cash account.",
                "month": "Group results by calendar month.",
            },
        },
        "period_type": {
            "type": "choice",
            "instructions": "What time period does the question ask about? Choose 'this_month' when no period is mentioned.",
            "criteria": {
                "this_month": "The current calendar month up to today (default when no time period is mentioned, including 'last N purchases' or 'last N entries' without a date range).",
                "last_month": "The previous calendar month.",
                "this_year": "The current calendar year up to today.",
                "last_n_days": "A rolling window of the last N days or weeks (only when days or weeks are mentioned, never for 'last N purchases' or 'last N entries').",
                "named_month": "A specific named calendar month such as October or November 2025.",
                "all_time": "Only when the question explicitly asks for all time, ever, or overall.",
            },
        },
        "currency": {
            "type": "choice",
            "instructions": "Which currency is explicitly named in the question? Choose 'both' when no currency is mentioned.",
            "criteria": {
                "EUR": "Only when EUR, euro, euros, or € is explicitly mentioned.",
                "INR": "Only when INR, rupee, rupees, or ₹ is explicitly mentioned.",
                "both": "Default when no currency is explicitly mentioned (do not infer currency from a bank, payee, or account name).",
            },
        },
    }
    if categories:
        questions["category"] = _build_optional_choice(
            instructions="Which spending category is explicitly named in the question? Choose 'none' if only a payee or account is mentioned.",
            none_description="No spending category is explicitly named (do not infer a category from a payee, store, or merchant name).",
            options=categories,
            option_template="The question explicitly names the {opt} category.",
        )
    if payee_shortlist:
        questions["payee"] = _build_optional_choice(
            instructions="Which payee filter applies, if any?",
            none_description="No payee filter.",
            options=payee_shortlist,
            option_template="Filter to expenses paid to {opt}.",
        )
    if account_shortlist:
        questions["account"] = _build_optional_choice(
            instructions="Which account filter applies, if any?",
            none_description="No account filter.",
            options=account_shortlist,
            option_template="Filter to expenses paid from the {opt} account.",
        )
    return questions


def _format_tie_follow_up(decision_name: str, answer: DecisionAnswer) -> str:
    ranked = sorted(answer.probabilities.items(), key=lambda kv: kv[1], reverse=True)
    first, second = ranked[0][0], ranked[1][0]
    label = decision_name.replace("_", " ")
    return f"Your question was close on {label}: did you mean '{first}' or '{second}'?"


class SpendingDecisionPipeline:
    """Turns a spoken question into a QuerySpec via decision-bridge and runs it read-only."""

    def __init__(
        self,
        client: DecisionBridgeClient,
        ledger: ReadOnlyLedger | None = None,
        metadata: LedgerMetadata | None = None,
        *,
        tie_margin: float = DEFAULT_TIE_MARGIN,
    ) -> None:
        if ledger is None and metadata is None:
            raise ValueError("Provide either a ReadOnlyLedger or LedgerMetadata.")
        self.client = client
        self.ledger = ledger
        self._metadata = metadata
        self.tie_margin = tie_margin

    def _get_metadata(self) -> LedgerMetadata:
        if self._metadata is not None:
            return self._metadata
        assert self.ledger is not None
        return self.ledger.load_metadata()

    def ask(
        self,
        question: str,
        *,
        today: dt.date | None = None,
        execute: bool = True,
    ) -> PipelineOutcome:
        started = time.perf_counter()
        ref_date = today or dt.date.today()
        meta = self._get_metadata()

        payee_shortlist = shortlist_payees(question, meta.payees)
        account_shortlist = shortlist_accounts(question, meta.accounts)
        questions = _build_decision_questions(
            categories=meta.categories,
            payee_shortlist=payee_shortlist,
            account_shortlist=account_shortlist,
        )

        # Send only the question, reference date, and option lists — never ledger rows or SQL.
        state = (
            f"Today's date: {ref_date.isoformat()}\n"
            f"User question: {question}\n"
            f"Available currencies: EUR, INR (never combined)."
        )
        decision_response = self.client.decide(state=state, questions=questions)
        answers = decision_response.answers

        answerable = answers.get("answerable")
        if answerable is None or not bool(answerable.value):
            return PipelineOutcome(
                question=question,
                status="unanswerable",
                spec=None,
                decisions=answers,
                verification=None,
                answer=None,
                follow_up="I can only answer questions about your Centtrail spending and monthly budgets.",
                result=None,
                latency_ms=(time.perf_counter() - started) * 1000.0,
            )

        # Check tie margin across all choice decisions.
        for name, ans in answers.items():
            if ans.question_type == "choice" and ans.top_two_margin() < self.tie_margin:
                return PipelineOutcome(
                    question=question,
                    status="follow_up",
                    spec=None,
                    decisions=answers,
                    verification=None,
                    answer=None,
                    follow_up=_format_tie_follow_up(name, ans),
                    result=None,
                    latency_ms=(time.perf_counter() - started) * 1000.0,
                )

        measure = str(answers["measure"].value)
        raw_group = str(answers["group_by"].value)
        group_by = None if raw_group == "none" else raw_group
        period_type = str(answers["period_type"].value)
        currency = str(answers["currency"].value)

        raw_category = str(answers["category"].value) if "category" in answers else "none"
        categories_filter = [] if raw_category == "none" else [raw_category]

        raw_payee = str(answers["payee"].value) if "payee" in answers else "none"
        payees_filter = [] if raw_payee == "none" else [raw_payee]

        raw_account = str(answers["account"].value) if "account" in answers else "none"
        accounts_filter = [] if raw_account == "none" else [raw_account]

        if measure == "budget_left" and (
            period_type != "this_month"
            or group_by is not None
            or payees_filter
            or accounts_filter
        ):
            return PipelineOutcome(
                question=question,
                status="follow_up",
                spec=None,
                decisions=answers,
                verification=None,
                answer=None,
                follow_up=(
                    "Monthly budgets are tracked per category for the current month only. "
                    "Would you like to check this month's budget instead?"
                ),
                result=None,
                latency_ms=(time.perf_counter() - started) * 1000.0,
            )

        period_obj = resolve_period(period_type, question, ref_date)
        if period_type in ("last_n_days", "named_month") and period_obj is None:
            return PipelineOutcome(
                question=question,
                status="follow_up",
                spec=None,
                decisions=answers,
                verification=None,
                answer=None,
                follow_up="Which specific month or number of days did you want me to check?",
                result=None,
                latency_ms=(time.perf_counter() - started) * 1000.0,
            )

        sort, limit = extract_limit_and_sort(question, measure, group_by)
        spec = QuerySpec(
            measure=measure,
            currency=currency,
            group_by=group_by,
            period=period_obj.to_dict() if period_obj is not None else None,
            filters=QueryFilters(
                category=categories_filter,
                payee=payees_filter,
                account=accounts_filter,
            ),
            sort=sort,
            limit=limit,
        )

        # Final noul verification: fail closed unless decisively yes.
        verify_lines = [
            f"Today's date: {ref_date.isoformat()}",
            "Defaults: this_month when no period is named; currency='both' when no currency is named; "
            "empty category/payee/account filters unless explicitly named.",
        ]
        if period_obj is not None:
            verify_lines.append(
                f"Resolved period ({period_type}): {period_obj.start} to {period_obj.end}"
            )
        else:
            verify_lines.append(
                f"Resolved period ({period_type}): period=null means all time (no date filter)"
            )
        if payees_filter:
            alias_notes = []
            payee_lookup = {p.name: p.aliases for p in meta.payees}
            for payee_name in payees_filter:
                aliases = payee_lookup.get(payee_name, ())
                if aliases:
                    alias_notes.append(f"{payee_name} (aliases: {', '.join(aliases)})")
            if alias_notes:
                verify_lines.append(f"Resolved payee aliases: {'; '.join(alias_notes)}")
        verify_lines.append(f"User question: {question}")
        verify_lines.append(f"Proposed query spec: {json.dumps(spec.to_dict(), sort_keys=True)}")
        verify_state = "\n".join(verify_lines)
        verify_response = self.client.decide(
            state=verify_state,
            questions={
                "spec_matches": {
                    "type": "noul",
                    "instructions": "Does this query spec accurately match the user's question?",
                }
            },
        )
        verification = verify_response.answers.get("spec_matches")
        is_verified = (
            verification is not None
            and bool(verification.value) is True
            and verification.probabilities.get("yes", 0.0) >= 0.5
            and verification.top_two_margin() >= self.tie_margin
        )
        if not is_verified:
            return PipelineOutcome(
                question=question,
                status="follow_up",
                spec=spec,
                decisions=answers,
                verification=verification,
                answer=None,
                follow_up="I'm not sure I understood the exact filter or time period. Could you rephrase your spending question?",
                result=None,
                latency_ms=(time.perf_counter() - started) * 1000.0,
            )

        result: QueryResult | None = None
        formatted: str | None = None
        if execute and self.ledger is not None:
            result = self.ledger.execute_spec(spec, current_month=ref_date.strftime("%Y-%m"))
            formatted = format_answer(spec, result)

        return PipelineOutcome(
            question=question,
            status="answered",
            spec=spec,
            decisions=answers,
            verification=verification,
            answer=formatted,
            follow_up=None,
            result=result,
            latency_ms=(time.perf_counter() - started) * 1000.0,
        )
