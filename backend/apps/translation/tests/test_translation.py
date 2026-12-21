import json
from types import SimpleNamespace

import pytest
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle
from apps.library.storage import build_r2_content_key, content_store
from apps.translation.api import router as translation_router
from apps.translation.api import user_preferences_router
from apps.translation.models import TranslationArtifact, TranslationQuotaLedger
from apps.translation.service import (
    DEFAULT_MONTHLY_TOKEN_QUOTA,
    CardTranslationResult,
    OpenAIGatewayTranslationClient,
    SegmentTranslationResult,
    TranslationProviderError,
    request_article_translation,
    set_default_translation_client,
)


@pytest.mark.parametrize("transport", ["vertex", "compat"])
def test_full_text_omits_gateway_payload_without_changing_public_card_policy(monkeypatch, transport):
    calls: list[tuple[str, dict[str, str]]] = []
    metadata = SimpleNamespace(model="fixture/mock", prompt_tokens=4, completion_tokens=3)

    class GatewayFixture:
        def is_vertex_configured(self):
            return transport == "vertex"

        def is_configured(self):
            return transport == "compat"

        def vertex_generate_json(self, *, prompt, system_instruction, extra_headers):
            return self.respond("vertex", prompt, extra_headers)

        def chat_json(self, *, messages, extra_headers):
            return self.respond("compat", messages[-1]["content"], extra_headers)

        def respond(self, used_transport, prompt, headers):
            calls.append((used_transport, dict(headers)))
            if "synthetic passage" in prompt:
                return {"blocks": [{"locator_id": "p1", "translated_text": "测试"}]}, metadata
            return {"translated_title": "测试标题", "translated_summary": "测试摘要"}, metadata

    client = OpenAIGatewayTranslationClient(gateway_client=GatewayFixture())
    monkeypatch.setattr(client, "_can_call_gateway", lambda *args, **kwargs: True)
    full = client.translate_blocks(
        blocks=[{"locator_id": "p1", "plain_text": "synthetic passage"}],
        source_lang="en",
        target_lang="zh-Hans",
        glossary={},
        segment_index=0,
    )
    assert full.translations_by_locator == {"p1": "测试"}
    card = client.translate_card(
        title="Public fixture",
        summary="Public description",
        source_lang="en",
        target_lang="zh-Hans",
    )
    assert card.translated_title == "测试标题"

    assert [name for name, _ in calls] == [transport, transport]
    full_headers, card_headers = [headers for _, headers in calls]
    assert full_headers["cf-aig-collect-log-payload"] == "false"
    assert full_headers["cf-aig-skip-cache"] == "true"
    assert json.loads(full_headers["cf-aig-metadata"])["action"] == "translation:article_blocks"
    assert "cf-aig-collect-log-payload" not in card_headers
    assert "cf-aig-skip-cache" not in card_headers
    assert json.loads(card_headers["cf-aig-metadata"])["action"] == "translation:card_metadata"


class StubTranslationClient:
    """Deterministic pluggable translation client for offline tests."""

    def __init__(self, *, fail_segments: set[int] | None = None, fail_cards: bool = False) -> None:
        self.fail_segments: set[int] = set(fail_segments or set())
        self.fail_cards = fail_cards
        self.card_calls: list[tuple[str, str]] = []
        self.segment_calls: list[int] = []

    def translate_card(
        self,
        *,
        title: str,
        summary: str,
        source_lang: str,
        target_lang: str,
    ) -> CardTranslationResult:
        self.card_calls.append((title, target_lang))
        if self.fail_cards:
            raise TranslationProviderError("Simulated card timeout", error_category="provider_timeout")
        return CardTranslationResult(
            translated_title=f"[{target_lang}] {title}",
            translated_summary=f"[{target_lang}] {summary}",
            provider_model="stub/gemini-2.5-flash",
            input_tokens=40,
            output_tokens=50,
        )

    def translate_blocks(
        self,
        *,
        blocks: list[dict],
        source_lang: str,
        target_lang: str,
        glossary: dict[str, str],
        segment_index: int,
    ) -> SegmentTranslationResult:
        self.segment_calls.append(segment_index)
        if segment_index in self.fail_segments:
            raise TranslationProviderError(
                f"Simulated failure on segment {segment_index}",
                error_category="provider_timeout",
            )
        translated = {
            b["locator_id"]: f"[{target_lang}] {b.get('plain_text', '')}"
            for b in blocks
        }
        return SegmentTranslationResult(
            translations_by_locator=translated,
            glossary_updates={"Cloudflare Workers": "Cloudflare Workers"},
            provider_model="stub/gemini-2.5-flash",
            input_tokens=120,
            output_tokens=160,
        )


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="tr_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="tr_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def trans_client(monkeypatch, users):
    token_map = {
        "tok-alice": users["alice"],
        "tok-bob": users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)

    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_translation_api")
    test_api.add_router("/translations", translation_router)
    test_api.add_router("/users", user_preferences_router)
    return TestClient(test_api)


def _create_article_with_blocks(
    *,
    title: str,
    raw_blocks: list[dict],
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    access_state: str = CanonicalArticle.AccessState.PUBLIC_FULL,
    owner: UserProfile | None = None,
    detected_language: str = "en",
    url_suffix: str = "a1",
) -> tuple[CanonicalArticle, list]:
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=f"https://example.com/{url_suffix}",
        url_hash=f"{url_suffix:<64}".replace(" ", "0")[:64],
        visibility_zone=visibility_zone,
        owner_user=owner,
        source_domain="example.com",
        title=title,
        detected_language=detected_language,
        access_state=access_state,
    )
    blocks = build_content_blocks(raw_blocks)
    r2_key = build_r2_content_key(
        article_id=article.id,
        content_version=1,
        visibility_zone=visibility_zone,
        owner_user_id=owner.id if owner else None,
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])
    content_store.put_json(
        r2_key,
        {
            "schema_version": 1,
            "article_id": str(article.id),
            "content_version": 1,
            "detected_language": detected_language,
            "blocks": [b.to_dict() for b in blocks],
        },
    )
    return article, blocks


@pytest.mark.django_db
def test_language_preferences_defaults_and_bcp47_validation(trans_client):
    resp = trans_client.get(
        "/users/me/language-preferences", headers={"Authorization": "Bearer tok-alice"}
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["preferred_read_lang"] == "zh-Hans"
    assert body["preferred_audio_lang"] == "zh-Hans"
    assert body["default_reader_mode"] == "original"
    assert body["translate_discover_cards"] is False

    # Language-agnostic update to Japanese + bilingual mode
    patch_resp = trans_client.patch(
        "/users/me/language-preferences",
        json={
            "preferred_read_lang": "ja",
            "preferred_audio_lang": "es",
            "default_reader_mode": "bilingual",
            "translate_discover_cards": True,
        },
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert patch_resp.status_code == 200
    updated = patch_resp.json()
    assert updated["preferred_read_lang"] == "ja"
    assert updated["preferred_audio_lang"] == "es"
    assert updated["default_reader_mode"] == "bilingual"
    assert updated["translate_discover_cards"] is True

    # Invalid BCP-47 tag -> 400
    bad = trans_client.patch(
        "/users/me/language-preferences",
        json={"preferred_read_lang": "not valid lang!!!"},
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert bad.status_code == 400
    assert bad.json()["code"] == "invalid_language_tag"


@pytest.mark.django_db
def test_discover_cards_translation_disclosure_caching_and_graceful_fallback(trans_client):
    stub = StubTranslationClient()
    set_default_translation_client(stub)

    en_art, _ = _create_article_with_blocks(
        title="Cloudflare Architecture",
        raw_blocks=[{"block_type": "paragraph", "plain_text": "Edge compute."}],
        detected_language="en",
        url_suffix="card_en",
    )
    zh_art, _ = _create_article_with_blocks(
        title="中文长文",
        raw_blocks=[{"block_type": "paragraph", "plain_text": "原生中文内容。"}],
        detected_language="zh-Hans",
        url_suffix="card_zh",
    )
    en_card = CatalogItem.objects.create(
        article=en_art,
        canonical_url=en_art.canonical_url,
        url_hash=en_art.url_hash,
        title=en_art.title,
        summary="How Workers and Containers operate together.",
        source_name="Cloudflare Blog",
        source_domain="blog.cloudflare.com",
        detected_language="en",
    )
    zh_card = CatalogItem.objects.create(
        article=zh_art,
        canonical_url=zh_art.canonical_url,
        url_hash=zh_art.url_hash,
        title=zh_art.title,
        summary="摘要内容",
        source_name="Tech CN",
        source_domain="tech.cn",
        detected_language="zh-Hans",
    )

    # First call: translates en_card, skips zh_card
    r1 = trans_client.post(
        "/translations/discover-cards",
        json={"catalog_item_ids": [str(en_card.id), str(zh_card.id)], "target_lang": "zh-Hans"},
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert r1.status_code == 200
    items1 = {i["catalog_item_id"]: i for i in r1.json()["items"]}
    assert items1[str(en_card.id)]["is_translated"] is True
    assert items1[str(en_card.id)]["cache_hit"] is False
    assert items1[str(en_card.id)]["translated_title"] == "[zh-Hans] Cloudflare Architecture"
    assert items1[str(en_card.id)]["disclosure_label"] == "Machine translated from en"
    assert items1[str(zh_card.id)]["is_translated"] is False
    assert items1[str(zh_card.id)]["translated_title"] is None
    assert len(stub.card_calls) == 1

    # Second call: Zone A cache hit, 0 extra provider calls
    r2 = trans_client.post(
        "/translations/discover-cards",
        json={"catalog_item_ids": [str(en_card.id)], "target_lang": "zh-Hans"},
        headers={"Authorization": "Bearer tok-bob"},
    )
    assert r2.status_code == 200
    assert r2.json()["items"][0]["cache_hit"] is True
    assert len(stub.card_calls) == 1

    # Provider failure degrades gracefully without failing batch
    stub.fail_cards = True
    r3 = trans_client.post(
        "/translations/discover-cards",
        json={"catalog_item_ids": [str(en_card.id)], "target_lang": "ja"},
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert r3.status_code == 200
    assert r3.json()["items"][0]["is_translated"] is False


@pytest.mark.django_db
def test_segmented_translation_locator_id_preservation_passthrough_and_cache_hit(trans_client):
    stub = StubTranslationClient()
    set_default_translation_client(stub)

    raw_blocks = [
        {"block_type": "heading", "level": 1, "plain_text": "Deep Systems"},
        {"block_type": "paragraph", "plain_text": "Paragraph one about distributed consensus."},
        {"block_type": "code", "plain_text": "let locator = 'blk_v1_0002';"},
        {"block_type": "paragraph", "plain_text": "Paragraph two about Cloudflare Workers."},
    ]
    article, blocks = _create_article_with_blocks(
        title="Deep Systems", raw_blocks=raw_blocks, url_suffix="full_pub"
    )

    # First POST -> 202 (fresh translation)
    r1 = trans_client.post(
        f"/translations/articles/{article.id}",
        json={"target_lang": "zh-Hans"},
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "tr-idem-0001",
        },
    )
    assert r1.status_code == 202
    b1 = r1.json()
    assert b1["status"] == "completed"
    assert b1["cache_hit"] is False
    assert b1["visibility_zone"] == "public"
    assert b1["disclosure_label"] == "Machine translated from en"
    assert len(b1["blocks"]) == len(blocks)

    # Exact 1:1 locator_id preservation & code block passthrough
    for orig, tr in zip(blocks, b1["blocks"], strict=True):
        assert tr["locator_id"] == orig.locator_id
        if orig.block_type == "code":
            assert tr["is_passthrough"] is True
            assert tr["status"] == "skipped_passthrough"
            assert tr["translated_text"] == orig.plain_text
        else:
            assert tr["is_passthrough"] is False
            assert tr["status"] == "completed"
            assert tr["translated_text"] == f"[zh-Hans] {orig.plain_text}"

    calls_after_first = len(stub.segment_calls)
    assert calls_after_first == 1

    # Second POST by another user on Zone A public article -> 200 full cache hit, 0 provider calls!
    r2 = trans_client.post(
        f"/translations/articles/{article.id}",
        json={"target_lang": "zh-Hans"},
        headers={
            "Authorization": "Bearer tok-bob",
            "Idempotency-Key": "tr-idem-bob-0001",
        },
    )
    assert r2.status_code == 200
    assert r2.json()["cache_hit"] is True
    assert len(stub.segment_calls) == calls_after_first

    # GET endpoint returns the same translated blocks
    get_resp = trans_client.get(
        f"/translations/articles/{article.id}?target_lang=zh-Hans",
        headers={"Authorization": "Bearer tok-bob"},
    )
    assert get_resp.status_code == 200
    assert len(get_resp.json()["blocks"]) == len(blocks)

    # Job status endpoint works for job owner (Alice) and 404s for Bob
    job_id = b1["job"]["id"]
    assert (
        trans_client.get(
            f"/translations/jobs/{job_id}", headers={"Authorization": "Bearer tok-alice"}
        ).status_code
        == 200
    )
    assert (
        trans_client.get(
            f"/translations/jobs/{job_id}", headers={"Authorization": "Bearer tok-bob"}
        ).status_code
        == 404
    )


@pytest.mark.django_db
def test_zone_c_private_cache_isolation_blocks_other_users(trans_client, users):
    stub = StubTranslationClient()
    set_default_translation_client(stub)
    alice = users["alice"]

    priv_article, _blocks = _create_article_with_blocks(
        title="Private Subscriber Memo",
        raw_blocks=[
            {"block_type": "heading", "level": 1, "plain_text": "Confidential"},
            {"block_type": "paragraph", "plain_text": "Only Alice may read or translate this."},
        ],
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
        owner=alice,
        url_suffix="priv_alice",
    )

    # Alice translates her Zone C article
    r_alice = trans_client.post(
        f"/translations/articles/{priv_article.id}",
        json={"target_lang": "zh-Hans"},
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "priv-idem-0001",
        },
    )
    assert r_alice.status_code == 202
    assert r_alice.json()["visibility_zone"] == "private"

    # Verify R2 key is strictly under private/<alice_id>/translations/...
    artifact = TranslationArtifact.objects.get(article=priv_article)
    assert artifact.visibility_zone == "private"
    assert artifact.owner_user_id == alice.id
    assert artifact.r2_translation_key.startswith(f"private/{alice.id}/translations/")
    assert content_store.get_json(artifact.r2_translation_key) is not None

    # Bob MUST get 403 Forbidden on both POST and GET for Alice's Zone C article
    r_bob_post = trans_client.post(
        f"/translations/articles/{priv_article.id}",
        json={"target_lang": "zh-Hans"},
        headers={
            "Authorization": "Bearer tok-bob",
            "Idempotency-Key": "priv-idem-bob-0001",
        },
    )
    assert r_bob_post.status_code == 403

    r_bob_get = trans_client.get(
        f"/translations/articles/{priv_article.id}?target_lang=zh-Hans",
        headers={"Authorization": "Bearer tok-bob"},
    )
    assert r_bob_get.status_code == 403


@pytest.mark.django_db
def test_partial_failure_retry_preserves_completed_segments_and_priority_order(users):
    alice = users["alice"]
    # 6 blocks with segment_size=2 -> 3 segments (0, 1, 2)
    raw_blocks = [
        {"block_type": "paragraph", "plain_text": f"Paragraph number {i}."}
        for i in range(6)
    ]
    article, blocks = _create_article_with_blocks(
        title="Long Essay", raw_blocks=raw_blocks, url_suffix="long_retry"
    )

    # Fail segment 1 on first pass; prioritize locator in segment 2
    stub = StubTranslationClient(fail_segments={1})
    priority_loc = blocks[4].locator_id  # inside segment 2

    res1, hit1 = request_article_translation(
        user=alice,
        article_id=article.id,
        target_lang="zh-Hans",
        idempotency_key="retry-idem-0001",
        priority_locator_id=priority_loc,
        client=stub,
        segment_size=2,
    )
    assert hit1 is False
    # Priority segment 2 was translated FIRST; remaining segments 0 and 1 run concurrently!
    assert stub.segment_calls[0] == 2
    assert set(stub.segment_calls) == {0, 1, 2}
    assert res1["status"] == "partial_failed"
    assert res1["completed_segments"] == 2
    assert res1["total_segments"] == 3
    assert res1["failed_segment_indices"] == [1]

    # Segments 0 & 2 are completed; segment 1 is failed
    blocks_by_loc = {b["locator_id"]: b for b in res1["blocks"]}
    assert blocks_by_loc[blocks[0].locator_id]["status"] == "completed"
    assert blocks_by_loc[blocks[2].locator_id]["status"] == "failed"
    assert blocks_by_loc[blocks[4].locator_id]["status"] == "completed"

    # Now fix segment 1 and retry with retry_failed_only=True
    stub.fail_segments.clear()
    stub.segment_calls.clear()

    res2, hit2 = request_article_translation(
        user=alice,
        article_id=article.id,
        target_lang="zh-Hans",
        idempotency_key="retry-idem-0002",
        retry_failed_only=True,
        client=stub,
        segment_size=2,
    )
    assert hit2 is False
    # ONLY failed segment 1 was re-translated — completed segments 0 & 2 were NOT re-sent!
    assert stub.segment_calls == [1]
    assert res2["status"] == "completed"
    assert res2["completed_segments"] == 3
    assert res2["failed_segment_indices"] == []
    for orig, tr in zip(blocks, res2["blocks"], strict=True):
        assert tr["locator_id"] == orig.locator_id
        assert tr["status"] == "completed"
        assert tr["translated_text"] == f"[zh-Hans] {orig.plain_text}"


@pytest.mark.django_db
def test_transcript_translation_job_cancel_and_quota_enforcement(trans_client, users):
    alice = users["alice"]
    stub = StubTranslationClient()
    set_default_translation_client(stub)

    # Article backed by TranscriptDocument (trn_v1_*) instead of ContentBlocks
    yt_article = CanonicalArticle.objects.create(
        source_type="youtube",
        canonical_url="https://www.youtube.com/watch?v=abc123",
        url_hash="t" * 64,
        source_domain="www.youtube.com",
        title="Systems Talk",
        detected_language="en",
    )
    segs = build_transcript_segments(
        [
            {"start_ms": 0, "end_ms": 4000, "text": "Welcome to the talk."},
            {"start_ms": 4000, "end_ms": 8000, "text": "Today we cover Postgres."},
        ]
    )
    trn_key = f"public-catalog/{yt_article.id}/transcript_v1.json"
    TranscriptDocument.objects.create(
        article=yt_article,
        audio_language="en",
        transcript_language="en",
        source_kind=TranscriptDocument.SourceKind.MANUAL_CAPTION,
        r2_transcript_key=trn_key,
    )
    content_store.put_json(trn_key, {"segments": [s.to_dict() for s in segs]})

    r_tr = trans_client.post(
        f"/translations/articles/{yt_article.id}",
        json={"target_lang": "zh-Hans"},
        headers={"Authorization": "Bearer tok-alice", "Idempotency-Key": "trn-idem-0001"},
    )
    assert r_tr.status_code == 202
    assert [b["locator_id"] for b in r_tr.json()["blocks"]] == [s.locator_id for s in segs]

    # Cancel endpoint works cleanly
    job_id = r_tr.json()["job"]["id"]
    c_resp = trans_client.post(
        f"/translations/jobs/{job_id}/cancel",
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert c_resp.status_code == 200

    # Quota exceeded -> 429
    TranslationQuotaLedger.objects.update_or_create(
        user=alice,
        period_key=TranslationQuotaLedger.objects.get(user=alice).period_key,
        defaults={"input_tokens": DEFAULT_MONTHLY_TOKEN_QUOTA, "output_tokens": 1},
    )
    r_quota = trans_client.post(
        f"/translations/articles/{yt_article.id}",
        json={"target_lang": "ja"},
        headers={"Authorization": "Bearer tok-alice", "Idempotency-Key": "quota-idem-0001"},
    )
    assert r_quota.status_code == 429
    assert r_quota.json()["code"] == "quota_exceeded"


@pytest.mark.django_db
def test_longform_markdown_links_tables_bounded_concurrency_and_r2_cache_roundtrips(users, monkeypatch):
    import threading
    import time

    from apps.library.storage import article_content_repo

    alice = users["alice"]
    bob = users["bob"]

    md_sections = [
        "# Distributed Consensus & Markdown Preservation",
        (
            "Read the [Markdown v1 specification](https://example.org/specs/markdown-v1) "
            "and [RFC 9114](https://datatracker.ietf.org/doc/html/rfc9114) carefully."
        ),
        (
            "| Runtime | Parser | License |\n"
            "| --- | --- | --- |\n"
            "| Cloudflare Workers | [markdown-it](https://github.com/markdown-it/markdown-it) | MIT |\n"
            "| Django Backend | [markdown-it-py](https://github.com/executablebooks/markdown-it-py) | MIT |"
        ),
    ] + [f"Long-form paragraph {i} covering storage latency, streaming, and cache keys." for i in range(1, 22)]
    markdown_body = "\n\n".join(md_sections)

    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url="https://example.org/longform-md-tables-links",
        url_hash="m" * 64,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Distributed Consensus & Markdown Preservation",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article,
        markdown_body=markdown_body,
        save_article=True,
    )

    class ConcurrentMarkdownStubClient:
        def __init__(self) -> None:
            self.lock = threading.Lock()
            self.active = 0
            self.max_active = 0
            self.calls: list[int] = []
            self.received_source_md: dict[str, str] = {}

        def translate_card(self, **kwargs):
            raise NotImplementedError

        def translate_blocks(self, *, blocks, source_lang, target_lang, glossary, segment_index):
            with self.lock:
                self.calls.append(segment_index)
                self.active += 1
                if self.active > self.max_active:
                    self.max_active = self.active
            try:
                time.sleep(0.06)
                out = {}
                for b in blocks:
                    src_md = b.get("source_markdown") or b.get("plain_text", "")
                    self.received_source_md[b["locator_id"]] = src_md
                    if b.get("block_type") == "table":
                        out[b["locator_id"]] = (
                            "| 运行时 | 解析器 | 协议 |\n"
                            "| --- | --- | --- |\n"
                            "| Cloudflare Workers | [markdown-it](https://github.com/markdown-it/markdown-it) | MIT |\n"
                            "| Django Backend | [markdown-it-py](https://github.com/executablebooks/markdown-it-py) | MIT |"
                        )
                    elif "https://example.org/specs/markdown-v1" in src_md:
                        out[b["locator_id"]] = (
                            "请仔细阅读 [Markdown v1 规范](https://example.org/specs/markdown-v1) "
                            "与 [RFC 9114](https://datatracker.ietf.org/doc/html/rfc9114)。"
                        )
                    else:
                        out[b["locator_id"]] = f"中文译文：{b.get('plain_text', '')}"
                return SegmentTranslationResult(
                    translations_by_locator=out,
                    glossary_updates={"Markdown": "Markdown"} if segment_index == 0 else {},
                    provider_model="stub/gemini-3.8-flash",
                    input_tokens=100,
                    output_tokens=80,
                )
            finally:
                with self.lock:
                    self.active -= 1

    # Instrument content_store.get_text to count R2 GETs directly
    get_count = 0
    orig_get_text = content_store.get_text

    def counted_get_text(key: str):
        nonlocal get_count
        get_count += 1
        return orig_get_text(key)

    monkeypatch.setattr(content_store, "get_text", counted_get_text)

    stub = ConcurrentMarkdownStubClient()
    resp1, hit1 = request_article_translation(
        user=alice,
        article_id=article.id,
        target_lang="zh-Hans",
        idempotency_key="longform-cold-0001",
        client=stub,
        segment_size=6,
        max_concurrency=3,
    )
    assert hit1 is False
    assert resp1["status"] == "completed"
    # Segment 0 ran first; remaining 3 segments overlapped concurrently (max_active >= 2)
    assert stub.calls[0] == 0
    assert len(stub.calls) == 4
    assert stub.max_active >= 2
    # Cold path only read source .md + .sidecar.json (2 R2 GETs; 0 readback GETs, 0 post-write GETs!)
    assert get_count == 2

    # Verify clickable links survived into BOTH translated_rich_spans and translated_markdown!
    link_block = next(
        b for b in resp1["blocks"] if any(sp.get("kind") == "link" for sp in b.get("translated_rich_spans") or [])
    )
    link_hrefs = [sp["href"] for sp in link_block["translated_rich_spans"] if sp["kind"] == "link"]
    assert link_hrefs == [
        "https://example.org/specs/markdown-v1",
        "https://datatracker.ietf.org/doc/html/rfc9114",
    ]
    translated_md = resp1["translated_markdown"] or ""
    assert "[Markdown v1 规范](https://example.org/specs/markdown-v1)" in translated_md
    assert "[RFC 9114](https://datatracker.ietf.org/doc/html/rfc9114)" in translated_md
    assert "\\[Markdown v1 规范\\]" not in translated_md

    # Verify GFM table & cell links survived intact into translated_markdown (no double-piping/escaping)!
    assert "| 运行时 | 解析器 | 协议 |" in translated_md
    assert "| --- | --- | --- |" in translated_md
    assert "[markdown-it](https://github.com/markdown-it/markdown-it)" in translated_md
    assert "[markdown-it-py](https://github.com/executablebooks/markdown-it-py)" in translated_md

    # Repeat request by another user: 0 LLM calls, cache_hit=True, single R2 read (2 GETs, NOT 4!)
    get_count = 0
    stub.calls.clear()
    resp2, hit2 = request_article_translation(
        user=bob,
        article_id=article.id,
        target_lang="zh-Hans",
        idempotency_key="longform-warm-bob-0001",
        client=stub,
        segment_size=6,
    )
    assert hit2 is True
    assert stub.calls == []
    assert get_count == 2
    assert len(resp2["blocks"]) == len(resp1["blocks"])
    assert "[Markdown v1 规范](https://example.org/specs/markdown-v1)" in (resp2["translated_markdown"] or "")


@pytest.mark.parametrize("table_first", [False, True], ids=["prose-first", "table-first"])
def test_translation_preserves_same_label_links_in_provider_input_and_reopened_markdown(
    trans_client, monkeypatch, table_first
):
    from apps.extraction.markdown_content import parse_markdown_to_canonical_document
    from apps.library.storage import article_content_repo
    from apps.translation import service

    left, right = "https://docs.example/east", "https://docs.example/west"
    source = {
        "paragraph": f"Read [Docs🙂]({right}) and [Docs🙂]({left}).",
        "table": f"| East | West |\n| --- | --- |\n| **See** [Docs🙂]({left}) | [Docs🙂]({right}) |",
    }
    translated = {
        "paragraph": f"阅读 [资料🙂]({right}) 和 [资料🙂]({left})。",
        "table": f"| 东方 | 西方 |\n| --- | --- |\n| [资料🙂]({left}) **参阅** | [资料🙂]({right}) |",
    }
    order = ["table", "paragraph"] if table_first else ["paragraph", "table"]
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url="https://docs.example/essay",
        url_hash="f" * 64,
        source_domain="docs.example",
        title="Local reports",
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    doc = article_content_repo.write_article_content(
        article, markdown_body="\n\n".join(source[k] for k in order)
    )
    locators = [b["locator_id"] for b in doc["blocks"]]
    sent = []

    def respond(*, user_prompt, **kwargs):
        sent.append(json.loads(user_prompt.rsplit("\nInput: ", 1)[1]))
        replies = [
            {"locator_id": locator, "translated_text": translated[k]}
            for locator, k in zip(locators, order, strict=True)
        ]
        metadata = SimpleNamespace(model="fixture/mock", prompt_tokens=4, completion_tokens=3)
        return {"blocks": replies[::-1]}, metadata

    client = OpenAIGatewayTranslationClient()
    monkeypatch.setattr(client, "_request_json_translation", respond)
    monkeypatch.setattr(service, "get_default_translation_client", lambda: client)
    path = f"/translations/articles/{article.id}"
    auth = {"Authorization": "Bearer tok-alice"}
    first = trans_client.post(
        path, json={"target_lang": "zh-Hans"}, headers={**auth, "Idempotency-Key": "article-links"}
    )
    assert first.status_code == 202
    reopened = trans_client.get(path + "?target_lang=zh-Hans", headers=auth)
    assert reopened.status_code == 200
    expected_input = [
        {"locator_id": locator, "text": source[k]} for locator, k in zip(locators, order, strict=True)
    ]
    assert sent == [expected_input]
    for response in [first, reopened]:
        result = response.json()
        assert result["status"] == "completed"
        assert [b["locator_id"] for b in result["blocks"]] == locators
        parsed = parse_markdown_to_canonical_document(result["translated_markdown"])
        paragraph = parsed["blocks"][order.index("paragraph")]
        spans = [s for s in paragraph["rich_spans"] if s["kind"] == "link"]
        assert [s["href"] for s in spans] == [right, left]
        delivered = result["blocks"][order.index("paragraph")]
        assert delivered["translated_rich_spans"] == spans
        text = delivered["translated_text"].encode("utf-16-le")
        for span in spans:
            assert text[span["start"] * 2 : span["end"] * 2].decode("utf-16-le") == "资料🙂"
        table = parsed["sidecar"]["blocks"][order.index("table")]
        cells = table["media_meta"]["cell_links_v1"]
        assert [(c["row"], c["column"], link["href"]) for c in cells for link in c["links"]] == [
            (1, 0, left), (1, 1, right)
        ]


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("readers", [2, 3, 5])
def test_concurrent_duplicate_translation_requests_coalesce_zero_extra_llm_calls(
    users, readers, monkeypatch
):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connections

    from apps.translation import service

    accounts = [users["alice"], users["bob"]]
    accounts.extend(
        UserProfile.objects.create(clerk_user_id=f"reader-{i}", email=f"reader-{i}@example.org")
        for i in range(2, readers)
    )
    article, _ = _create_article_with_blocks(
        title="Single Flight Article",
        raw_blocks=[{"block_type": "paragraph", "plain_text": f"Paragraph {i} text."} for i in range(4)],
        url_suffix="single_flight_pub",
    )

    # Let every reader observe the cache miss before acquiring the real lock.
    # This also exercises the post-lock recheck without relying on wall time.
    ready = Barrier(readers, timeout=15)
    get_lock = service._get_article_translation_lock

    def concurrent_miss(key):
        lock = get_lock(key)
        ready.wait()
        return lock

    monkeypatch.setattr(service, "_get_article_translation_lock", concurrent_miss)
    stub = StubTranslationClient()

    def run_req(user):
        try:
            return request_article_translation(
                user=user,
                article_id=article.id,
                target_lang="zh-Hans",
                idempotency_key=f"sf-idem-{user.pk}",
                client=stub,
                segment_size=6,
            )
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=readers) as pool:
        results = list(pool.map(run_req, accounts))

    assert len(stub.segment_calls) == 1
    assert sorted(hit for _, hit in results) == [False] + [True] * (readers - 1)
    assert len({response["translated_markdown"] for response, _ in results}) == 1
    assert TranslationArtifact.objects.filter(article=article).count() == 1


def test_translation_storage_and_cache_keys_isolate_every_private_version():
    from itertools import product

    from apps.translation.service import (
        TenantIsolationError,
        build_r2_translation_key,
        build_translation_cache_key,
    )

    zones = CanonicalArticle.VisibilityZone
    for build, missing_owner in [(build_r2_translation_key, TenantIsolationError), (build_translation_cache_key, ValueError)]:
        unique = set()
        for article, version, language in product(["article-a", "article-b"], range(1, 12), ["en", "zh-Hans", "fr"]):
            common = {"article_id": article, "content_version": version, "target_lang": language}
            public = build(**common, visibility_zone=zones.PUBLIC)
            assert public not in unique
            unique.add(public)
            with pytest.raises(missing_owner, match="owner_user_id"):
                build(**common, visibility_zone=zones.PRIVATE)
            for owner in ["alice", "bob", "alice-2"]:
                assert build(**common, visibility_zone=zones.PUBLIC, owner_user_id=owner) == public
                private = build(**common, visibility_zone=zones.PRIVATE, owner_user_id=owner)
                assert private not in unique
                unique.add(private)
                assert private == build(**common, visibility_zone=zones.PRIVATE, owner_user_id=owner)


@pytest.mark.parametrize("size", [1, 2, 5, 6, 7, 19])
def test_translation_segments_partition_long_documents_without_losing_locators(size):
    from apps.translation.service import _partition_blocks

    for length in [0, 1, size - 1, size, size + 1, 99, 512]:
        blocks = [{"locator_id": f"p-{i}", "plain_text": f"第{i}段 📖", "position": i} for i in range(length)]
        chunks = _partition_blocks(blocks, segment_size=size)
        assert len(chunks) == (length + size - 1) // size
        assert all(0 < len(chunk) <= size for chunk in chunks)
        assert [block["locator_id"] for chunk in chunks for block in chunk] == [f"p-{i}" for i in range(length)]
