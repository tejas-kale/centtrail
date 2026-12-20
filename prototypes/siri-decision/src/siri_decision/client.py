from __future__ import annotations

import ipaddress
import json
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any, Callable

DEFAULT_BRIDGE_URL = "http://127.0.0.1:47616"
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


class DecisionBridgeClient:
    """Loopback-only HTTP client for decision-bridge (/health and /v1/systemone)."""

    def __init__(
        self,
        base_url: str = DEFAULT_BRIDGE_URL,
        timeout: float = 30.0,
        transport: TransportFunc | None = None,
    ) -> None:
        self.base_url = validate_loopback_url(base_url)
        self.timeout = timeout
        self._transport = transport or _default_urllib_transport

    def health(self) -> dict[str, Any]:
        return self._request("GET", "/health", body=None)

    def decide(self, state: str, questions: dict[str, dict[str, Any]]) -> SystemOneResponse:
        raw = self._request("POST", "/v1/systemone", body={"state": state, "questions": questions})
        if not isinstance(raw, dict) or "answers" not in raw:
            raise BridgeProtocolError("Bridge response missing 'answers'.")
        answers: dict[str, DecisionAnswer] = {}
        for name, item in raw["answers"].items():
            if not isinstance(item, dict):
                raise BridgeProtocolError(f"Malformed answer for {name!r}.")
            probs = {str(k): float(v) for k, v in item.get("probabilities", {}).items()}
            q_type = str(item.get("type", questions.get(name, {}).get("type", "choice")))
            confidence = float(item.get("confidence", max(probs.values(), default=0.0)))
            answers[name] = DecisionAnswer(
                question_type=q_type,
                value=item.get("value"),
                probabilities=probs,
                confidence=confidence,
            )
        return SystemOneResponse(
            model=str(raw.get("model", "unknown")),
            answers=answers,
            usage=dict(raw.get("usage", {})),
        )

    def _request(self, method: str, path: str, body: dict[str, Any] | None) -> dict[str, Any]:
        url = f"{self.base_url}{path}"
        validate_loopback_url(url)
        data = None
        headers = {BRIDGE_HEADER_NAME: BRIDGE_HEADER_VALUE}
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
