from __future__ import annotations

import difflib
import re
from dataclasses import dataclass

_TOKEN_RE = re.compile(r"[a-z0-9]+", re.IGNORECASE)

_STOPWORDS = frozenset(
    {
        "how",
        "much",
        "did",
        "i",
        "spend",
        "spent",
        "spending",
        "on",
        "at",
        "in",
        "for",
        "from",
        "to",
        "the",
        "a",
        "an",
        "my",
        "this",
        "last",
        "month",
        "year",
        "days",
        "day",
        "week",
        "weeks",
        "what",
        "was",
        "were",
        "is",
        "are",
        "total",
        "average",
        "count",
        "many",
        "times",
        "entries",
        "expenses",
        "list",
        "show",
        "budget",
        "left",
        "remaining",
        "by",
        "per",
        "category",
        "payee",
        "account",
        "euros",
        "euro",
        "eur",
        "rupees",
        "rupee",
        "inr",
        "all",
        "time",
        "pay",
        "paid",
        "with",
        "and",
        "or",
        "of",
        "top",
    }
)


@dataclass(frozen=True)
class PayeeInfo:
    name: str
    aliases: tuple[str, ...] = ()


def _normalize(text: str) -> str:
    return " ".join(_TOKEN_RE.findall(text.lower()))


def _question_ngrams(question: str, max_n: int = 3) -> list[str]:
    tokens = _TOKEN_RE.findall(question.lower())
    grams: list[str] = []
    for n in range(1, min(max_n, len(tokens)) + 1):
        for i in range(len(tokens) - n + 1):
            chunk = tokens[i : i + n]
            if n == 1 and (chunk[0] in _STOPWORDS or len(chunk[0]) < 2):
                continue
            if all(tok in _STOPWORDS for tok in chunk):
                continue
            grams.append(" ".join(chunk))
    return grams


def _score_candidate(question_norm: str, ngrams: list[str], candidate: str) -> float:
    cand_norm = _normalize(candidate)
    if not cand_norm:
        return 0.0
    # Exact token-bounded phrase match.
    if re.search(rf"(?:^| ){re.escape(cand_norm)}(?:$| )", question_norm):
        return 1.0
    best = 0.0
    cand_len = len(cand_norm)
    for gram in ngrams:
        if len(gram) < 3 and cand_len < 3:
            if gram == cand_norm:
                return 1.0
            continue
        ratio = difflib.SequenceMatcher(None, gram, cand_norm).ratio()
        if ratio > best:
            best = ratio
    return best


def shortlist_payees(
    question: str,
    payees: list[PayeeInfo],
    *,
    max_candidates: int = 5,
    min_score: float = 0.80,
) -> list[str]:
    """Return canonical payee names fuzzy-matched against the question (including aliases)."""
    question_norm = _normalize(question)
    ngrams = _question_ngrams(question)
    scored: list[tuple[float, str]] = []
    for payee in payees:
        best = _score_candidate(question_norm, ngrams, payee.name)
        for alias in payee.aliases:
            alias_score = _score_candidate(question_norm, ngrams, alias)
            if alias_score > best:
                best = alias_score
        if best >= min_score:
            scored.append((best, payee.name))
    scored.sort(key=lambda item: (-item[0], item[1]))
    return [name for _, name in scored[:max_candidates]]


def shortlist_accounts(
    question: str,
    accounts: list[str],
    *,
    max_candidates: int = 5,
    min_score: float = 0.85,
) -> list[str]:
    """Return account names fuzzy-matched against the question."""
    question_norm = _normalize(question)
    ngrams = _question_ngrams(question)
    scored: list[tuple[float, str]] = []
    for name in accounts:
        score = _score_candidate(question_norm, ngrams, name)
        if score >= min_score:
            scored.append((score, name))
    scored.sort(key=lambda item: (-item[0], item[1]))
    return [name for _, name in scored[:max_candidates]]
