from __future__ import annotations

import json
import unittest

from siri_decision.client import (
    BridgeProtocolError,
    BridgeUnavailableError,
    DecisionAnswer,
    DecisionBridgeClient,
    LoopbackViolationError,
)


class _RecordingTransport:
    def __init__(self, *, redirect_to: str | None = None, fail_unavailable: bool = False) -> None:
        self.redirect_to = redirect_to
        self.fail_unavailable = fail_unavailable
        self.calls: list[tuple[str, str, dict[str, str], bytes | None]] = []

    def __call__(
        self,
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> tuple[int, dict[str, str], bytes]:
        self.calls.append((method, url, headers, body))
        if self.fail_unavailable:
            raise BridgeUnavailableError(f"Connection refused for {url}")
        if headers.get("X-Decision-Bridge") != "1":
            return 403, {}, b'{"error": "missing header"}'
        if self.redirect_to is not None:
            return 302, {"Location": self.redirect_to}, b""
        if method == "GET" and url.endswith("/health"):
            payload = json.dumps({"ok": True, "model": "test-model", "loaded": False}).encode("utf-8")
            return 200, {"Content-Type": "application/json"}, payload
        if method == "POST" and url.endswith("/v1/systemone"):
            payload = json.dumps(
                {
                    "model": "test-model",
                    "answers": {
                        "answerable": {
                            "type": "noul",
                            "value": True,
                            "probabilities": {"yes": 0.94, "no": 0.06},
                            "confidence": 0.94,
                        },
                        "measure": {
                            "type": "choice",
                            "value": "total",
                            "probabilities": {
                                "total": 0.88,
                                "count": 0.05,
                                "average": 0.03,
                                "list": 0.02,
                                "budget_left": 0.02,
                            },
                            "confidence": 0.88,
                        },
                    },
                    "usage": {"prompt_tokens": 42},
                }
            ).encode("utf-8")
            return 200, {"Content-Type": "application/json"}, payload
        return 404, {}, b'{"error": "not found"}'


class DecisionBridgeClientTests(unittest.TestCase):
    def test_refuses_non_loopback_base_url(self) -> None:
        for bad_url in [
            "http://example.com:47616",
            "http://192.168.1.10:47616",
            "https://api.openai.com",
            "http://0.0.0.0:47616",
            "https://127.0.0.1:47616",
        ]:
            with self.assertRaises(LoopbackViolationError):
                DecisionBridgeClient(base_url=bad_url)

    def test_health_sends_bridge_header_and_parses_response(self) -> None:
        transport = _RecordingTransport()
        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=transport)
        health = client.health()
        self.assertTrue(health["ok"])
        self.assertEqual(health["model"], "test-model")
        self.assertEqual(transport.calls[0][2].get("X-Decision-Bridge"), "1")

    def test_decide_posts_systemone_payload_and_returns_typed_answers(self) -> None:
        transport = _RecordingTransport()
        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=transport)
        response = client.decide(
            state="Question: How much did I spend on groceries?",
            questions={
                "answerable": {"type": "noul", "question": "Is this a spending question?"},
                "measure": {
                    "type": "choice",
                    "question": "Which measure?",
                    "options": ["total", "count", "average", "list", "budget_left"],
                },
            },
        )
        self.assertEqual(response.model, "test-model")
        self.assertEqual(
            response.answers["measure"],
            DecisionAnswer(
                question_type="choice",
                value="total",
                probabilities={
                    "total": 0.88,
                    "count": 0.05,
                    "average": 0.03,
                    "list": 0.02,
                    "budget_left": 0.02,
                },
                confidence=0.88,
            ),
        )
        self.assertAlmostEqual(response.answers["measure"].top_two_margin(), 0.83)
        self.assertEqual(response.answers["answerable"].value, True)
        self.assertEqual(transport.calls[0][2].get("X-Decision-Bridge"), "1")

    def test_refuses_redirect_leaving_loopback(self) -> None:
        transport = _RecordingTransport(redirect_to="https://example.com/leak")
        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=transport)
        with self.assertRaises(LoopbackViolationError):
            client.health()

    def test_raises_unavailable_when_bridge_is_down(self) -> None:
        transport = _RecordingTransport(fail_unavailable=True)
        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=transport)
        with self.assertRaises(BridgeUnavailableError):
            client.health()

    def test_raises_protocol_error_on_http_422(self) -> None:
        def reject_422(method, url, headers, body, timeout):
            return 422, {}, b'{"error": "token limit exceeded"}'

        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=reject_422)
        with self.assertRaises(BridgeProtocolError):
            client.decide(state="x", questions={})

    def test_raises_protocol_error_on_empty_or_incomplete_answers(self) -> None:
        def empty_answers(method, url, headers, body, timeout):
            return 200, {}, b'{"model": "test", "answers": {}}'

        client = DecisionBridgeClient(base_url="http://127.0.0.1:47616", transport=empty_answers)
        with self.assertRaises(BridgeProtocolError):
            client.decide(
                state="x",
                questions={"spec_matches": {"type": "noul", "instructions": "Does it match?"}},
            )

    def test_adapts_gliclass_and_decide_example_response_shapes(self) -> None:
        def gliclass_transport(method, url, headers, body, timeout):
            self.assertNotIn("X-Decision-Bridge", headers)
            payload = {
                "model": "knowledgator/gliclass-v4-edge",
                "answers": {
                    "answerable": {
                        "noul": 0.91,
                        "confidence": 0.91,
                        "probabilities": {"true": 0.91, "false": 0.09},
                    },
                    "measure": {
                        "choice": "total",
                        "confidence": 0.87,
                        "probabilities": {"total": 0.87, "count": 0.13},
                    },
                },
            }
            return 200, {}, json.dumps(payload).encode("utf-8")

        client = DecisionBridgeClient(
            base_url="http://127.0.0.1:8080",
            transport=gliclass_transport,
            include_bridge_header=False,
            model_name="knowledgator/gliclass-v4-edge",
        )
        resp = client.decide(
            state="How much did I spend?",
            questions={
                "answerable": {"type": "noul", "instructions": "Answerable?"},
                "measure": {"type": "choice", "instructions": "Measure?", "options": ["total", "count"]},
            },
        )
        self.assertTrue(resp.answers["answerable"].value)
        self.assertAlmostEqual(resp.answers["answerable"].probabilities["yes"], 0.91)
        self.assertEqual(resp.answers["measure"].value, "total")


if __name__ == "__main__":
    unittest.main()
