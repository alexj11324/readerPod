import io
import json
import urllib.error
import uuid
from typing import Any, Self
from unittest.mock import patch

import pytest

from apps.accounts.models import UserProfile
from apps.ai_companion.service import (
    CloudflareAIGatewayLLMProvider,
    create_thread,
    send_co_reader_message,
)
from apps.core.ai_gateway import CloudflareAIGatewayClient
from apps.extraction.locators import build_content_blocks
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import build_r2_content_key, content_store
from apps.translation.service import (
    OpenAIGatewayTranslationClient,
    request_article_translation,
)


class _FakeHTTPResponse:
    def __init__(self, payload: dict[str, Any]) -> None:
        self._body = json.dumps(payload, ensure_ascii=False).encode("utf-8")

    def read(self) -> bytes:
        return self._body

    def __enter__(self) -> Self:
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        return None


def _chat_completion_payload(
    content: str,
    *,
    model: str = "google-ai-studio/gemini-2.5-flash",
    prompt_tokens: int = 120,
    completion_tokens: int = 60,
) -> dict[str, Any]:
    return {
        "id": "chatcmpl-test-123",
        "object": "chat.completion",
        "model": model,
        "choices": [
            {
                "index": 0,
                "message": {"role": "assistant", "content": content},
                "finish_reason": "stop",
            }
        ],
        "usage": {
            "prompt_tokens": prompt_tokens,
            "completion_tokens": completion_tokens,
            "total_tokens": prompt_tokens + completion_tokens,
        },
    }


def _seed_article_and_library_item(
    user: UserProfile,
    *,
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
) -> tuple[CanonicalArticle, LibraryItem, list]:
    blocks = build_content_blocks(
        [
            {
                "block_type": "paragraph",
                "plain_text": "Cloudflare AI Gateway routes requests to multiple model providers with unified billing.",
            },
            {
                "block_type": "paragraph",
                "plain_text": "BYOK lets teams store provider keys securely inside Cloudflare.",
            },
        ]
    )
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=f"https://example.com/aig-{uuid.uuid4().hex[:8]}",
        url_hash=uuid.uuid4().hex,
        visibility_zone=visibility_zone,
        owner_user=user if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else None,
        source_domain="example.com",
        title="Cloudflare AI Gateway Overview",
        detected_language="en",
        content_version=1,
    )
    r2_key = build_r2_content_key(
        article_id=article.id,
        content_version=1,
        visibility_zone=visibility_zone,
        owner_user_id=article.owner_user_id,
    )
    content_store.put_json(
        r2_key,
        {
            "schema_version": 1,
            "article_id": str(article.id),
            "content_version": 1,
            "blocks": [
                {
                    "locator_id": b.locator_id,
                    "block_type": b.block_type,
                    "plain_text": b.plain_text,
                    "rich_spans": b.rich_spans,
                }
                for b in blocks
            ],
        },
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])
    item = LibraryItem.objects.create(user=user, article=article)
    return article, item, blocks


def test_endpoint_url_construction_and_byok_headers(monkeypatch):
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_123456")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-aig-secret-token")
    monkeypatch.setenv("CF_AIG_BYOK_ALIAS", "prod-gemini-alias")
    monkeypatch.delenv("AI_PROVIDER_API_KEY", raising=False)

    client = CloudflareAIGatewayClient(allow_in_tests=True)
    assert (
        client.endpoint_url
        == "https://gateway.ai.cloudflare.com/v1/acct_123456/readerpod-gw/compat/chat/completions"
    )
    assert client.is_configured() is True

    captured: dict[str, Any] = {}

    def fake_urlopen(req, timeout=None):
        captured["url"] = req.full_url
        captured["headers"] = {k.lower(): v for k, v in req.header_items()}
        captured["body"] = json.loads(req.data.decode("utf-8"))
        return _FakeHTTPResponse(_chat_completion_payload("ok"))

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        result = client.chat_completions(
            messages=[{"role": "user", "content": "Hello"}],
        )

    assert result is not None
    assert result.content == "ok"
    assert (
        captured["url"]
        == "https://gateway.ai.cloudflare.com/v1/acct_123456/readerpod-gw/compat/chat/completions"
    )
    assert captured["headers"]["cf-aig-authorization"] == "Bearer cf-aig-secret-token"
    assert captured["headers"]["cf-aig-byok-alias"] == "prod-gemini-alias"
    assert "authorization" not in captured["headers"]
    assert captured["body"]["model"] == "google-ai-studio/gemini-2.5-flash"


def test_unified_billing_and_direct_vendor_key_modes(monkeypatch):
    # Mode 2: Cloudflare Unified Billing (CF Credits) — cf-aig-authorization only, no BYOK alias or vendor key
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_credits")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "unified-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-credits-token")
    monkeypatch.delenv("CF_AIG_BYOK_ALIAS", raising=False)
    monkeypatch.delenv("AI_PROVIDER_API_KEY", raising=False)
    monkeypatch.setenv("AI_GATEWAY_MODEL", "openai/gpt-4o-mini")

    captured_unified: dict[str, Any] = {}

    def fake_urlopen_unified(req, timeout=None):
        captured_unified["headers"] = {k.lower(): v for k, v in req.header_items()}
        captured_unified["body"] = json.loads(req.data.decode("utf-8"))
        return _FakeHTTPResponse(_chat_completion_payload("credits-ok", model="openai/gpt-4o-mini"))

    with patch("urllib.request.urlopen", side_effect=fake_urlopen_unified):
        client = CloudflareAIGatewayClient()
        res = client.chat_completions(messages=[{"role": "user", "content": "Hi"}])

    assert res is not None
    assert res.model == "openai/gpt-4o-mini"
    assert captured_unified["headers"]["cf-aig-authorization"] == "Bearer cf-credits-token"
    assert "cf-aig-byok-alias" not in captured_unified["headers"]
    assert "authorization" not in captured_unified["headers"]
    assert captured_unified["body"]["model"] == "openai/gpt-4o-mini"

    # Mode 3: Direct request-level vendor key
    monkeypatch.setenv("AI_PROVIDER_API_KEY", "sk-vendor-direct-key")
    captured_direct: dict[str, Any] = {}

    def fake_urlopen_direct(req, timeout=None):
        captured_direct["headers"] = {k.lower(): v for k, v in req.header_items()}
        return _FakeHTTPResponse(_chat_completion_payload("direct-ok"))

    with patch("urllib.request.urlopen", side_effect=fake_urlopen_direct):
        client_direct = CloudflareAIGatewayClient()
        res_direct = client_direct.chat_completions(messages=[{"role": "user", "content": "Hi"}])

    assert res_direct is not None
    assert captured_direct["headers"]["authorization"] == "Bearer sk-vendor-direct-key"


def test_unconfigured_or_unmocked_pytest_returns_none(monkeypatch):
    # Unconfigured credentials -> returns False / None
    monkeypatch.delenv("CF_AI_GATEWAY_ACCOUNT_ID", raising=False)
    monkeypatch.delenv("CF_AI_GATEWAY_ID", raising=False)
    monkeypatch.delenv("CF_AIG_TOKEN", raising=False)
    monkeypatch.delenv("CLOUDFLARE_AI_GATEWAY_TOKEN", raising=False)
    monkeypatch.delenv("AI_PROVIDER_API_KEY", raising=False)
    monkeypatch.delenv("CLOUDFLARE_AI_GATEWAY_COMPAT_URL", raising=False)

    unconfigured = CloudflareAIGatewayClient()
    assert unconfigured.is_configured() is False
    assert unconfigured.chat_completions(messages=[{"role": "user", "content": "test"}]) is None

    # Configured env vars during pytest WITHOUT mocking urlopen -> safely disabled
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_test")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "gw_test")
    monkeypatch.setenv("CF_AIG_TOKEN", "tok_test")

    guarded = CloudflareAIGatewayClient()
    assert guarded.is_configured() is False
    assert guarded.chat_completions(messages=[{"role": "user", "content": "test"}]) is None


def test_http_error_returns_none_gracefully(monkeypatch):
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_err")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "gw_err")
    monkeypatch.setenv("CF_AIG_TOKEN", "tok_err")

    http_err = urllib.error.HTTPError(
        url="https://gateway.ai.cloudflare.com/v1/acct_err/gw_err/compat/chat/completions",
        code=502,
        msg="Bad Gateway",
        hdrs=None,  # type: ignore[arg-type]
        fp=io.BytesIO(b'{"error": "upstream unavailable"}'),
    )
    with patch("urllib.request.urlopen", side_effect=http_err):
        client = CloudflareAIGatewayClient()
        assert client.chat_completions(messages=[{"role": "user", "content": "hello"}]) is None


@pytest.mark.django_db
def test_translation_integration_with_mocked_ai_gateway_and_fallback(monkeypatch):
    user = UserProfile.objects.create(
        clerk_user_id=f"aig_tr_{uuid.uuid4().hex[:6]}",
        email="aig_tr@example.com",
    )
    article, _, blocks = _seed_article_and_library_item(user)

    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_tr")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-tr-token")
    monkeypatch.setenv("CF_AIG_BYOK_ALIAS", "tr-alias")

    translated_json = {
        "blocks": [
            {
                "locator_id": blocks[0].locator_id,
                "translated_text": "Cloudflare AI Gateway 通过统一计费将请求路由至多个模型提供商。",
            },
            {
                "locator_id": blocks[1].locator_id,
                "translated_text": "BYOK 允许团队将提供商密钥安全存储在 Cloudflare 内部。",
            },
        ],
        "glossary": {"BYOK": "BYOK"},
    }

    captured_headers: dict[str, str] = {}

    def fake_urlopen(req, timeout=None):
        captured_headers.update({k.lower(): v for k, v in req.header_items()})
        return _FakeHTTPResponse(
            _chat_completion_payload(
                json.dumps(translated_json, ensure_ascii=False),
                prompt_tokens=210,
                completion_tokens=140,
            )
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        resp, is_cache_hit = request_article_translation(
            user=user,
            article_id=article.id,
            target_lang="zh-Hans",
            idempotency_key=f"aig-tr-{uuid.uuid4().hex[:8]}",
            client=OpenAIGatewayTranslationClient(),
        )

    assert is_cache_hit is False
    assert resp["status"] == "completed"
    assert captured_headers["cf-aig-authorization"] == "Bearer cf-tr-token"
    assert captured_headers["cf-aig-byok-alias"] == "tr-alias"
    by_loc = {b["locator_id"]: b["translated_text"] for b in resp["blocks"]}
    assert by_loc[blocks[0].locator_id] == "Cloudflare AI Gateway 通过统一计费将请求路由至多个模型提供商。"
    assert by_loc[blocks[1].locator_id] == "BYOK 允许团队将提供商密钥安全存储在 Cloudflare 内部。"

    # Second call hits cached real translation with zero gateway calls
    with patch("urllib.request.urlopen", side_effect=AssertionError("Should hit cache")):
        cached_resp, is_cache_hit_2 = request_article_translation(
            user=user,
            article_id=article.id,
            target_lang="zh-Hans",
            idempotency_key=f"aig-tr-cache-{uuid.uuid4().hex[:8]}",
            client=OpenAIGatewayTranslationClient(),
        )
    assert is_cache_hit_2 is True
    assert cached_resp["blocks"][0]["translated_text"] == by_loc[blocks[0].locator_id]

    # Graceful fallback on HTTP error for a new language
    http_err = urllib.error.URLError("connection refused")
    with patch("urllib.request.urlopen", side_effect=http_err):
        fallback_resp, _ = request_article_translation(
            user=user,
            article_id=article.id,
            target_lang="ja",
            idempotency_key=f"aig-tr-fb-{uuid.uuid4().hex[:8]}",
            client=OpenAIGatewayTranslationClient(),
        )
    assert fallback_resp["status"] == "completed"
    assert fallback_resp["blocks"][0]["translated_text"].startswith("[ja] ")


@pytest.mark.django_db
def test_co_reader_integration_with_mocked_ai_gateway_and_fallback(monkeypatch):
    user = UserProfile.objects.create(
        clerk_user_id=f"aig_cr_{uuid.uuid4().hex[:6]}",
        email="aig_cr@example.com",
    )
    _, item, blocks = _seed_article_and_library_item(
        user, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE
    )
    thread = create_thread(
        user=user,
        library_item_id=item.id,
        allow_external_context=False,
        idempotency_key=f"aig-cr-thread-{uuid.uuid4().hex[:8]}",
    )

    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_cr")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-cr-token")
    monkeypatch.delenv("CF_AIG_BYOK_ALIAS", raising=False)

    llm_answer = {
        "answer_sections": [
            {
                "evidence_kind": "in_article",
                "body_markdown": "Cloudflare AI Gateway supports unified billing [1] and BYOK key storage [2].",
                "citation_indices": [1, 2],
                "external_ref_indices": [],
            }
        ],
        "citations": [
            {
                "citation_index": 1,
                "locator_id": blocks[0].locator_id,
                "quoted_snippet": "routes requests to multiple model providers with unified billing",
            },
            {
                "citation_index": 2,
                "locator_id": blocks[1].locator_id,
                "quoted_snippet": "store provider keys securely inside Cloudflare",
            },
        ],
        "external_sources": [],
    }

    captured: dict[str, Any] = {}

    def fake_urlopen(req, timeout=None):
        captured["url"] = req.full_url
        captured["headers"] = {k.lower(): v for k, v in req.header_items()}
        return _FakeHTTPResponse(
            _chat_completion_payload(
                json.dumps(llm_answer, ensure_ascii=False),
                prompt_tokens=300,
                completion_tokens=90,
            )
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        _, assistant_msg = send_co_reader_message(
            user=user,
            thread_id=thread.id,
            action_kind="qa",
            prompt="How does Cloudflare AI Gateway handle billing and keys?",
            response_language="en",
            selected_locator_ids=[],
            selected_quote="",
            allow_external_context=False,
            idempotency_key=f"aig-cr-msg-{uuid.uuid4().hex[:8]}",
            provider=CloudflareAIGatewayLLMProvider(),
        )

    assert (
        captured["url"]
        == "https://gateway.ai.cloudflare.com/v1/acct_cr/readerpod-gw/compat/chat/completions"
    )
    assert captured["headers"]["cf-aig-authorization"] == "Bearer cf-cr-token"
    assert captured["headers"]["cf-skip-cache"] == "true"
    assert assistant_msg.verification_status == "all_verified"
    assert len(assistant_msg.citations) == 2
    assert assistant_msg.citations[0]["locator_id"] == blocks[0].locator_id
    assert assistant_msg.citations[1]["locator_id"] == blocks[1].locator_id

    # Graceful fallback when gateway is unconfigured
    monkeypatch.delenv("CF_AIG_TOKEN", raising=False)
    monkeypatch.delenv("AI_PROVIDER_API_KEY", raising=False)
    _, fallback_msg = send_co_reader_message(
        user=user,
        thread_id=thread.id,
        action_kind="qa",
        prompt="Summarize this article",
        response_language="en",
        selected_locator_ids=[],
        selected_quote="",
        allow_external_context=False,
        idempotency_key=f"aig-cr-fb-{uuid.uuid4().hex[:8]}",
        provider=CloudflareAIGatewayLLMProvider(),
    )
    assert fallback_msg.verification_status == "all_verified"
    assert len(fallback_msg.citations) >= 1
    assert fallback_msg.citations[0]["locator_id"] == blocks[0].locator_id
