import json

import httpx
import pytest

from apps.core import ai_gateway
from apps.core.ai_gateway import CloudflareAIGatewayClient


def test_ai_gateway_reuses_shared_pooled_httpx_client():
    c1 = ai_gateway._get_shared_http_client()
    c2 = ai_gateway._get_shared_http_client()
    assert c1 is c2
    assert isinstance(c1, httpx.Client)
    assert not c1.is_closed


def test_ai_gateway_chat_completions_and_vertex_use_httpx_preserving_headers_and_errors(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_pool")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "gw_pool")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-secret-token")
    monkeypatch.setenv("CF_AIG_BYOK_ALIAS", "prod-byok")

    captured: list[dict] = []

    def handler(request: httpx.Request) -> httpx.Response:
        captured.append(
            {
                "url": str(request.url),
                "headers": {k.lower(): v for k, v in request.headers.items()},
                "body": json.loads(request.content.decode("utf-8")),
            }
        )
        if request.url.path.endswith("/chat/completions"):
            return httpx.Response(
                200,
                json={
                    "model": "google-ai-studio/gemini-2.5-flash",
                    "choices": [{"message": {"role": "assistant", "content": '{"ok": true}'}}],
                    "usage": {"prompt_tokens": 11, "completion_tokens": 5},
                },
            )
        if request.url.path.endswith(":generateContent"):
            return httpx.Response(
                200,
                json={
                    "candidates": [
                        {
                            "content": {
                                "parts": [{"text": '{"title": "Pooled"}'}],
                            }
                        }
                    ],
                    "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 3},
                    "modelVersion": "gemini-3.8-flash",
                },
            )
        return httpx.Response(500, text="server error")

    with httpx.Client(transport=httpx.MockTransport(handler)) as mock_http:
        client = CloudflareAIGatewayClient(http_client=mock_http)
        assert client.is_configured() is True
        assert client.is_vertex_configured() is True

        res = client.chat_completions(
            messages=[{"role": "user", "content": "ping"}],
            extra_headers={"cf-aig-metadata": '{"action":"test"}'},
            timeout=12.5,
        )
        assert res is not None
        assert res.content == '{"ok": true}'
        assert res.prompt_tokens == 11
        assert res.completion_tokens == 5

        v_pair = client.vertex_generate_json(
            prompt="hello",
            system_instruction="json only",
            extra_headers={"cf-aig-metadata": '{"action":"vertex_test"}'},
        )
        assert v_pair is not None
        v_json, v_meta = v_pair
        assert v_json == {"title": "Pooled"}
        assert v_meta.prompt_tokens == 7
        assert v_meta.completion_tokens == 3

    assert len(captured) == 2
    assert captured[0]["headers"]["cf-aig-authorization"] == "Bearer cf-secret-token"
    assert captured[0]["headers"]["cf-aig-byok-alias"] == "prod-byok"
    assert captured[0]["headers"]["cf-aig-metadata"] == '{"action":"test"}'
    assert captured[1]["headers"]["cf-aig-authorization"] == "Bearer cf-secret-token"
    assert captured[1]["headers"]["cf-aig-byok-alias"] == "prod-byok"

    # HTTP 5xx and timeouts return None gracefully
    def error_handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(502, text="bad gateway")

    with httpx.Client(transport=httpx.MockTransport(error_handler)) as err_http:
        err_client = CloudflareAIGatewayClient(http_client=err_http)
        assert err_client.chat_completions(messages=[{"role": "user", "content": "ping"}]) is None
        assert err_client.vertex_generate_json(prompt="ping") is None

    def timeout_handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ReadTimeout("timed out")

    with httpx.Client(transport=httpx.MockTransport(timeout_handler)) as to_http:
        to_client = CloudflareAIGatewayClient(http_client=to_http)
        assert to_client.chat_completions(messages=[{"role": "user", "content": "ping"}]) is None
        assert to_client.vertex_generate_json(prompt="ping") is None
