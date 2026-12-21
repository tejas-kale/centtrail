from __future__ import annotations

import ipaddress
import json
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any, Callable

DEFAULT_BRIDGE_URL = "http://127.0.0.1:47616"
DEFAULT_GLICLASS_URL = "http://127.0.0.1:8080"
DEFAULT_GLICLASS_MODEL = "knowledgator/gliclass-v4-edge"
BRIDGE_HEADER_NAME = "X-Decision-Bridge"
BRIDGE_HEADER_VALUE = "1"

TransportResponse = tuple[int, dict[str, str], bytes]
TransportFunc = Callable[[str, str, dict[str, str], bytes | None, float], TransportResponse]


class LoopbackViolationError(ValueError):
    """Raised when a URL or HTTP redirect targets a non-loopback host."""


class BridgeUnavailableError(RuntimeError):
    """Raised when decision-bridge cannot be reached on loopback."""


class BridgeProtocolError(RuntimeError):
    """Raised when decision-bridge returns an unexpected HTTP status or payload."""


def validate_loopback_url(url: str) -> str:
    """Validate that url uses http on a loopback address and return it."""
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "http":
        raise LoopbackViolationError(f"Only http loopback URLs are allowed, got scheme {parsed.scheme!r}.")
    host = parsed.hostname
    if not host:
        raise LoopbackViolationError(f"Missing host in URL {url!r}.")
    if host.lower() == "localhost":
        return url.rstrip("/")
    try:
        address = ipaddress.ip_address(host)
    except ValueError as exc:
        raise LoopbackViolationError(f"Refusing non-loopback host {host!r}.") from exc
    if not address.is_loopback:
        raise LoopbackViolationError(f"Refusing non-loopback address {host!r}.")
    return url.rstrip("/")


class _LoopbackOnlyRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Refuse all HTTP redirects so requests can never leave loopback."""

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> urllib.request.Request:
        validate_loopback_url(newurl)
        raise LoopbackViolationError(f"Refusing HTTP redirect ({code}) to {newurl!r}.")


def _default_urllib_transport(
    method: str,
    url: str,
    headers: dict[str, str],
    body: bytes | None,
    timeout: float,
) -> TransportResponse:
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        _LoopbackOnlyRedirectHandler(),
    )
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, dict(resp.headers.items()), resp.read()
    except LoopbackViolationError:
        raise
    except urllib.error.HTTPError as exc:
        return exc.code, dict(exc.headers.items()), exc.read()
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise BridgeUnavailableError(f"decision-bridge is not reachable at {url}: {exc}") from exc


@dataclass(frozen=True)
class DecisionAnswer:
    question_type: str
    value: Any
    probabilities: dict[str, float]
    confidence: float

    def top_two_margin(self) -> float:
        """Return probability gap between the top two options (1.0 if fewer than two)."""
        if len(self.probabilities) < 2:
            return 1.0
        scores = sorted(self.probabilities.values(), reverse=True)
        return scores[0] - scores[1]


@dataclass(frozen=True)
class SystemOneResponse:
    model: str
    answers: dict[str, DecisionAnswer]
    usage: dict[str, Any]


def adapt_systemone_answer(name: str, q_def: dict[str, Any], raw_item: Any) -> DecisionAnswer:
    """Normalise an answer from decision-bridge, decide_example.py, or gliclass-v4-edge."""
    q_type = str(q_def.get("type", "choice"))

    # Raw float (e.g. noul yes-probability or score).
    if isinstance(raw_item, (int, float)) and not isinstance(raw_item, bool):
        prob = float(raw_item)
        if q_type == "noul":
            probs = {"yes": prob, "no": round(max(0.0, 1.0 - prob), 6)}
            return DecisionAnswer(
                question_type="noul",
                value=prob >= 0.5,
                probabilities=probs,
                confidence=max(probs.values()),
            )
        return DecisionAnswer(
            question_type="score",
            value=prob,
            probabilities={"score": prob},
            confidence=prob,
        )

    if not isinstance(raw_item, dict):
        raise BridgeProtocolError(f"Malformed answer for {name!r}: expected object or number.")

    # Structured response from decision-bridge or gliclass-v4-edge.
    if "probabilities" in raw_item or "value" in raw_item or "choice" in raw_item or "noul" in raw_item:
        q_type = str(raw_item.get("type", q_type))
        raw_probs = raw_item.get("probabilities") or {}
        probs = {str(k): float(v) for k, v in raw_probs.items()}

        if q_type == "noul":
            # Normalise true/false keys from GLiClass or yes/no keys from Nemotron.
            if "yes" not in probs and "true" in probs:
                probs = {
                    "yes": probs["true"],
                    "no": probs.get("false", round(max(0.0, 1.0 - probs["true"]), 6)),
                }
            if "value" in raw_item and raw_item["value"] is not None:
                val: Any = bool(raw_item["value"])
            elif "noul" in raw_item:
                yes_p = float(raw_item["noul"])
                val = yes_p >= 0.5
                if not probs:
                    probs = {"yes": yes_p, "no": round(max(0.0, 1.0 - yes_p), 6)}
            elif "yes" in probs:
                val = probs["yes"] >= probs.get("no", 0.5)
            else:
                raise BridgeProtocolError(f"Missing noul value/probabilities for {name!r}.")
            confidence = float(raw_item.get("confidence", max(probs.values(), default=0.0)))
            return DecisionAnswer(question_type="noul", value=val, probabilities=probs, confidence=confidence)

        if q_type == "choice":
            if "value" in raw_item and raw_item["value"] is not None:
                chosen = raw_item["value"]
            elif "choice" in raw_item and raw_item["choice"] is not None:
                chosen = raw_item["choice"]
            elif probs:
                chosen = max(probs.items(), key=lambda kv: kv[1])[0]
            else:
                raise BridgeProtocolError(f"Missing choice value/probabilities for {name!r}.")
            confidence = float(raw_item.get("confidence", max(probs.values(), default=0.0)))
            return DecisionAnswer(question_type="choice", value=chosen, probabilities=probs, confidence=confidence)

        val = raw_item.get("value", raw_item.get("score"))
        confidence = float(raw_item.get("confidence", max(probs.values(), default=0.0)))
        return DecisionAnswer(question_type=q_type, value=val, probabilities=probs, confidence=confidence)

    # Raw probability map from decide_example.py, e.g. {"total": 0.88, "count": 0.12}.
    if raw_item and all(isinstance(v, (int, float)) and not isinstance(v, bool) for v in raw_item.values()):
        probs = {str(k): float(v) for k, v in raw_item.items()}
        if q_type == "noul":
            yes_p = probs.get("yes", probs.get("true", probs.get("True", 0.0)))
            no_p = probs.get("no", probs.get("false", probs.get("False", round(max(0.0, 1.0 - yes_p), 6))))
            norm_probs = {"yes": yes_p, "no": no_p}
            return DecisionAnswer(
                question_type="noul",
                value=yes_p >= no_p,
                probabilities=norm_probs,
                confidence=max(norm_probs.values()),
            )
        chosen = max(probs.items(), key=lambda kv: kv[1])[0]
        return DecisionAnswer(
            question_type=q_type,
            value=chosen,
            probabilities=probs,
            confidence=probs[chosen],
        )

    raise BridgeProtocolError(f"Unrecognised answer structure for {name!r}: {raw_item!r}")


class DecisionBridgeClient:
    """Loopback-only HTTP client for decision-bridge or a local GLiClass System One server."""

    def __init__(
        self,
        base_url: str = DEFAULT_BRIDGE_URL,
        timeout: float = 30.0,
        transport: TransportFunc | None = None,
        *,
        include_bridge_header: bool = True,
        model_name: str | None = None,
    ) -> None:
        self.base_url = validate_loopback_url(base_url)
        self.timeout = timeout
        self._transport = transport or _default_urllib_transport
        self.include_bridge_header = include_bridge_header
        self.model_name = model_name

    def health(self) -> dict[str, Any]:
        return self._request("GET", "/health", body=None)

    def decide(self, state: str, questions: dict[str, dict[str, Any]]) -> SystemOneResponse:
        payload: dict[str, Any] = {"state": state, "questions": questions}
        if self.model_name:
            payload["model"] = self.model_name
        raw = self._request("POST", "/v1/systemone", body=payload)
        if not isinstance(raw, dict) or not isinstance(raw.get("answers"), dict):
            raise BridgeProtocolError("Bridge response missing 'answers' object.")
        raw_answers = raw["answers"]
        missing = [key for key in questions if key not in raw_answers]
        if missing:
            raise BridgeProtocolError(f"Bridge response missing answers for: {', '.join(missing)}.")
        answers: dict[str, DecisionAnswer] = {}
        for name, item in raw_answers.items():
            q_def = questions.get(name, {})
            answers[name] = adapt_systemone_answer(name, q_def, item)
        return SystemOneResponse(
            model=str(raw.get("model", self.model_name or "unknown")),
            answers=answers,
            usage=dict(raw.get("usage", {})),
        )

    def _request(self, method: str, path: str, body: dict[str, Any] | None) -> dict[str, Any]:
        url = f"{self.base_url}{path}"
        validate_loopback_url(url)
        data = None
        headers: dict[str, str] = {}
        if self.include_bridge_header:
            headers[BRIDGE_HEADER_NAME] = BRIDGE_HEADER_VALUE
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        status, resp_headers, raw_bytes = self._transport(method, url, headers, data, self.timeout)
        if 300 <= status < 400:
            location = resp_headers.get("Location") or resp_headers.get("location") or ""
            raise LoopbackViolationError(f"Refusing HTTP redirect ({status}) to {location!r}.")
        if status >= 400:
            detail = raw_bytes.decode("utf-8", errors="replace")
            raise BridgeProtocolError(f"Bridge returned HTTP {status}: {detail}")
        try:
            parsed = json.loads(raw_bytes.decode("utf-8"))
        except json.JSONDecodeError as exc:
            raise BridgeProtocolError(f"Bridge returned invalid JSON: {exc}") from exc
        if not isinstance(parsed, dict):
            raise BridgeProtocolError("Bridge response was not a JSON object.")
        return parsed
