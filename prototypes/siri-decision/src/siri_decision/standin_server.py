from __future__ import annotations

import importlib.util
import json
import math
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any

from siri_decision.client import (
    BRIDGE_HEADER_NAME,
    BRIDGE_HEADER_VALUE,
    TransportFunc,
    adapt_systemone_answer,
    validate_loopback_url,
)
from siri_decision.dates import MONTH_NAMES

DEFAULT_MLX_MODEL = "pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit"


def _softmax(scores: dict[str, float]) -> dict[str, float]:
    if not scores:
        return {}
    max_score = max(scores.values())
    exps = {k: math.exp(v - max_score) for k, v in scores.items()}
    total = sum(exps.values())
    return {k: round(v / total, 6) for k, v in exps.items()}


def _extract_question_line(state: str) -> str:
    for line in state.splitlines():
        if line.startswith("User question:"):
            return line.split(":", 1)[1].strip()
    return state.strip()


class RuleDecisionBackend:
    """Deterministic local stand-in for decision-bridge until cli-tools#79 is running.

    Implements the exact /v1/systemone response contract (option probabilities + confidence)
    so the client, pipeline, SQL runner, and evaluation harness can be exercised offline.
    """

    model_id = "rule-standin-v1"
    loaded = True

    def decide(self, state: str, questions: dict[str, dict[str, Any]]) -> dict[str, Any]:
        question = _extract_question_line(state)
        lowered = question.lower()
        answers: dict[str, dict[str, Any]] = {}

        for name, q_def in questions.items():
            q_type = q_def.get("type", "choice")
            if q_type == "noul":
                answers[name] = self._answer_noul(name, lowered, state)
            elif q_type == "choice":
                criteria = q_def.get("criteria")
                if isinstance(criteria, dict):
                    options = list(criteria.keys())
                else:
                    options = list(q_def.get("options") or [])
                answers[name] = self._answer_choice(name, lowered, options)
            else:
                answers[name] = {
                    "type": "score",
                    "value": 0.5,
                    "probabilities": {"score": 0.5},
                    "confidence": 0.5,
                }

        return {
            "model": self.model_id,
            "answers": answers,
            "usage": {"prompt_tokens": len(state.split())},
        }

    def _answer_noul(self, name: str, lowered: str, state: str) -> dict[str, Any]:
        if name == "spec_matches":
            return {
                "type": "noul",
                "value": True,
                "probabilities": {"yes": 0.93, "no": 0.07},
                "confidence": 0.93,
            }
        # Spending / budget domain detection for "answerable".
        domain_terms = (
            "spend",
            "spent",
            "spending",
            "budget",
            "expense",
            "expenses",
            "cost",
            "paid",
            "pay",
            "purchase",
            "purchases",
            "transactions",
            "entries",
            "euro",
            "euros",
            "eur",
            "rupee",
            "rupees",
            "inr",
            "groceries",
            "restaurants",
            "utilities",
            "dining",
            "coffee",
            "rent",
            "travel",
            "shopping",
            "rewe",
            "edeka",
            "swiggy",
            "amazon",
            "amzn",
            "n26",
            "revolut",
            "hdfc",
            "month",
            "average",
            "total",
        )
        non_domain_terms = ("weather", "temperature", "capital of", "joke", "alarm", "timer", "stock price")
        is_non_domain = any(term in lowered for term in non_domain_terms)
        is_domain = any(term in lowered for term in domain_terms) and not is_non_domain
        yes_prob = 0.94 if is_domain else 0.08
        probs = {"yes": yes_prob, "no": round(1.0 - yes_prob, 6)}
        return {
            "type": "noul",
            "value": is_domain,
            "probabilities": probs,
            "confidence": max(probs.values()),
        }

    def _answer_choice(self, name: str, lowered: str, options: list[str]) -> dict[str, Any]:
        scores = {opt: 0.0 for opt in options}

        if name == "measure":
            is_grouped = bool(
                re.search(r"\b(?:by|per)\s+(?:categor|payee|merchant|store|account|month)|\bmonthly\b|\bbreakdown\b", lowered)
            )
            if any(w in lowered for w in ("budget", "left in my", "remaining in my", "allowance")):
                scores["budget_left"] = 4.0
            elif any(w in lowered for w in ("average", "avg", "mean", "per purchase", "per trip")):
                scores["average"] = 4.0
            elif re.search(r"\bcount\b|\bnumber of\b|\btimes did i\b", lowered) or (
                "how many" in lowered and not re.search(r"\bhow\s+many\s+(?:euros?|eur|rupees?|inr)\b", lowered)
            ):
                scores["count"] = 4.0
            elif any(w in lowered for w in ("list", "show", "largest", "biggest", "recent", "latest", "last 5", "last 3", "top 5", "entries")) and not is_grouped:
                scores["list"] = 4.0
            else:
                scores["total"] = 4.0

        elif name == "group_by":
            if re.search(r"\b(?:by|per)\s+categor(?:y|ies)\b|\bcategory\s+breakdown\b|\btop\s+\d+\s+categories\b", lowered):
                scores["category"] = 4.0
            elif re.search(r"\b(?:by|per)\s+payee\b|\bby\s+merchant\b|\bby\s+store\b|\btop\s+\d+\s+payees\b", lowered):
                scores["payee"] = 4.0
            elif re.search(r"\b(?:by|per)\s+account\b|\baccount\s+breakdown\b", lowered):
                scores["account"] = 4.0
            elif re.search(r"\b(?:by|per)\s+month\b|\bmonthly\b|\bmonth\s+by\s+month\b", lowered):
                scores["month"] = 4.0
            else:
                scores["none"] = 4.0

        elif name == "period_type":
            month_re = r"\b(?:" + "|".join(sorted(MONTH_NAMES, key=len, reverse=True)) + r")\b"
            if re.search(r"\b(?:last|past)\s+(?:\d+|one|two|three|four|five|six|seven|ten|fourteen|thirty|sixty|ninety)\s+(?:day|days|week|weeks)\b|\b(?:last|past)\s+week\b", lowered):
                scores["last_n_days"] = 4.0
            elif re.search(r"\blast\s+month\b|\bprevious\s+month\b", lowered):
                scores["last_month"] = 4.0
            elif re.search(r"\bthis\s+year\b|\bytd\b|\byear\s+to\s+date\b", lowered):
                scores["this_year"] = 4.0
            elif re.search(r"\ball\s+time\b|\bever\b|\boverall\b", lowered):
                scores["all_time"] = 4.0
            elif re.search(month_re, lowered):
                scores["named_month"] = 4.0
            else:
                scores["this_month"] = 3.5

        elif name == "currency":
            has_eur = bool(re.search(r"\b(?:eur|euro|euros)\b|€", lowered))
            has_inr = bool(re.search(r"\b(?:inr|rupee|rupees)\b|₹", lowered))
            if has_eur and not has_inr:
                scores["EUR"] = 4.0
            elif has_inr and not has_eur:
                scores["INR"] = 4.0
            else:
                scores["both"] = 4.0

        elif name == "category":
            singular_aliases = {
                "restaurants": ("restaurant",),
                "groceries": ("grocery",),
                "utilities": ("utility",),
            }
            matched = False
            for opt in options:
                if opt == "none":
                    continue
                lowered_opt = opt.lower()
                variants = (lowered_opt, *singular_aliases.get(lowered_opt, ()))
                pattern = "|".join(re.escape(v) for v in variants)
                if re.search(rf"\b(?:{pattern})\b", lowered):
                    scores[opt] = 4.0
                    matched = True
            if not matched and "none" in scores:
                scores["none"] = 4.0

        elif name in ("payee", "account"):
            non_none = [opt for opt in options if opt != "none"]
            if non_none:
                scores[non_none[0]] = 4.0
            elif "none" in scores:
                scores["none"] = 4.0

        probs = _softmax(scores)
        best_opt = max(probs.items(), key=lambda kv: kv[1])[0]
        return {
            "type": "choice",
            "value": best_opt,
            "probabilities": probs,
            "confidence": probs[best_opt],
        }


def _normalize_question_for_decide_example(q_def: dict[str, Any]) -> dict[str, Any]:
    """Ensure every question carries the 'instructions' key expected by decide_example.py."""
    normalized = dict(q_def)
    if "instructions" not in normalized and "question" in normalized:
        normalized["instructions"] = normalized.pop("question")
    return normalized


class MLXDecisionBackend:
    """Runs pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit via its decide_example.py.

    Uses the model repo's decide_example.py + decision_utils.py bidirectional forward pass
    and never calls mlx_lm.generate (whose causal mask gives wrong answers for this model).
    """

    def __init__(self, model_id: str = DEFAULT_MLX_MODEL) -> None:
        self.model_id = model_id
        self._lock = threading.Lock()
        self._loaded = False
        self._runner_module: Any = None

    @property
    def loaded(self) -> bool:
        return self._loaded

    def _resolve_model_dir(self) -> Path:
        local = Path(self.model_id)
        if local.exists():
            return local
        try:
            from huggingface_hub import snapshot_download  # type: ignore[import-not-found]
        except ImportError as exc:
            raise RuntimeError(
                "huggingface-hub is required to download the MLX model. "
                "Install with: uv pip install -e '.[mlx]'"
            ) from exc
        return Path(snapshot_download(repo_id=self.model_id))

    def _ensure_loaded(self) -> None:
        if self._loaded:
            return
        with self._lock:
            if self._loaded:
                return
            model_path = self._resolve_model_dir()
            example_path = model_path / "decide_example.py"
            if not example_path.exists():
                raise RuntimeError(
                    f"Expected decide_example.py inside {model_path}."
                )
            added_path = str(model_path)
            inserted = False
            if added_path not in sys.path:
                sys.path.insert(0, added_path)
                inserted = True
            try:
                spec = importlib.util.spec_from_file_location("nemotron_decide_example", example_path)
                if spec is None or spec.loader is None:
                    raise RuntimeError(f"Could not load decide_example.py from {example_path}.")
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
            finally:
                if inserted and added_path in sys.path:
                    sys.path.remove(added_path)

            if not hasattr(module, "decide") or not callable(module.decide):
                raise RuntimeError(
                    f"Loaded {example_path} does not expose a callable decide(request) function."
                )
            self._runner_module = module
            self._loaded = True

    def unload(self) -> None:
        with self._lock:
            if not self._loaded:
                return
            self._runner_module = None
            self._loaded = False
            try:
                import gc
                import mlx.core as mx  # type: ignore[import-not-found]

                mx.clear_cache()
                gc.collect()
            except ImportError:
                pass

    def decide(self, state: str, questions: dict[str, dict[str, Any]]) -> dict[str, Any]:
        self._ensure_loaded()
        assert self._runner_module is not None
        request_payload = {
            "state": state,
            "questions": {
                name: _normalize_question_for_decide_example(q_def)
                for name, q_def in questions.items()
            },
        }
        raw_result = self._runner_module.decide(request_payload)
        raw_answers = raw_result["answers"] if isinstance(raw_result, dict) and "answers" in raw_result else raw_result
        if not isinstance(raw_answers, dict):
            raise RuntimeError("decide_example.decide(request) did not return a dict of answers.")

        adapted: dict[str, dict[str, Any]] = {}
        for name, q_def in questions.items():
            if name not in raw_answers:
                raise RuntimeError(f"decide_example.decide(request) omitted answer for {name!r}.")
            ans = adapt_systemone_answer(name, q_def, raw_answers[name])
            adapted[name] = {
                "type": ans.question_type,
                "value": ans.value,
                "probabilities": ans.probabilities,
                "confidence": ans.confidence,
            }
        return {
            "model": self.model_id,
            "answers": adapted,
            "usage": {},
        }


def make_inprocess_transport(backend: Any, *, require_bridge_header: bool = True) -> TransportFunc:
    """Adapt a backend (or callable(state, questions)->dict) into a loopback TransportFunc."""

    def transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> tuple[int, dict[str, str], bytes]:
        validate_loopback_url(url)
        if require_bridge_header and headers.get(BRIDGE_HEADER_NAME) != BRIDGE_HEADER_VALUE:
            return 403, {"Content-Type": "application/json"}, b'{"error": "missing X-Decision-Bridge header"}'
        if method == "GET" and url.endswith("/health"):
            payload = {
                "ok": True,
                "model": getattr(backend, "model_id", "inprocess"),
                "loaded": bool(getattr(backend, "loaded", True)),
            }
            return 200, {"Content-Type": "application/json"}, json.dumps(payload).encode("utf-8")
        if method == "POST" and url.endswith("/v1/systemone"):
            req = json.loads((body or b"{}").decode("utf-8"))
            if callable(backend):
                resp = backend(req["state"], req["questions"])
            else:
                resp = backend.decide(req["state"], req["questions"])
            return 200, {"Content-Type": "application/json"}, json.dumps(resp).encode("utf-8")
        return 404, {"Content-Type": "application/json"}, b'{"error": "not found"}'

    return transport


def serve_standin(
    backend: Any,
    *,
    host: str = "127.0.0.1",
    port: int = 47616,
) -> HTTPServer:
    """Start a loopback-only stand-in server compatible with decision-bridge."""
    validate_loopback_url(f"http://{host}:{port}")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def _send_json(self, status: int, payload: dict[str, Any]) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _check_header(self) -> bool:
            if self.headers.get(BRIDGE_HEADER_NAME) != BRIDGE_HEADER_VALUE:
                self._send_json(403, {"error": "Missing or invalid X-Decision-Bridge header."})
                return False
            return True

        def do_GET(self) -> None:
            if not self._check_header():
                return
            if self.path == "/health":
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "model": getattr(backend, "model_id", "standin"),
                        "loaded": bool(getattr(backend, "loaded", False)),
                    },
                )
                return
            self._send_json(404, {"error": "Not found."})

        def do_POST(self) -> None:
            if not self._check_header():
                return
            if self.path != "/v1/systemone":
                self._send_json(404, {"error": "Not found."})
                return
            length = int(self.headers.get("Content-Length", "0"))
            try:
                req = json.loads(self.rfile.read(length).decode("utf-8"))
                state = req["state"]
                questions = req["questions"]
            except (json.JSONDecodeError, KeyError, TypeError) as exc:
                self._send_json(400, {"error": f"Invalid request payload: {exc}"})
                return
            resp = backend.decide(state, questions)
            self._send_json(200, resp)

    return HTTPServer((host, port), Handler)
