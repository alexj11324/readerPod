"""Issue #14 / ADR-0014 Invariant Suite: Zero Background Generative AI & Preserved User-Initiated Flows.

Proves two hard product invariants on the Django backend without relying on self-attesting
hardcoded ledger zeroes:
1. Static + runtime spy proof that Discover collection (including official Podcast RSS
   enclosure pass-through), recommendation feeds/sections/related/signals, Library save/open,
   and Sync invoke ZERO translation, AI summary/Folio, TTS, or STT generation calls.
2. User-initiated on-demand translation, TTS, Folio summary/Q&A, and Transcript-First
   resolution continue to work cleanly, reuse authorized Zone A caches on repeat reads
   (zero upstream billing), and strictly isolate Zone C private content.
"""

from __future__ import annotations

from datetime import UTC, datetime
from pathlib import Path

import httpx
import pytest
from django.test import Client

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ai_companion.models import CoReaderMessage, CoReaderThread
from apps.ai_companion.service import (
    CloudflareAIGatewayLLMProvider,
    LLMGenerationResult,
    LLMRequestContext,
    send_co_reader_message,
)
from apps.audio.models import AudioQuotaLedger, AudioTrack
from apps.audio.service import DeterministicMockTTSProvider, request_audio_track
from apps.audio.tts_providers import FishAudioSTTService, UnifiedTTSService
from apps.core.provider_governance import TranscriptAvailabilityState
from apps.discovery.models import CatalogItem, DiscoverySource, UserPreference
from apps.discovery.service import (
    build_discover_feed,
    get_discover_section_page,
    get_related_catalog_items,
    record_discover_url_signal,
    record_engagement_event,
)
from apps.discovery.supply import HttpConditionalResponse, run_daily_discover_pipeline
from apps.extraction.transcripts import TranscriptResolver, TranscriptTrack
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import TenantIsolationError, article_content_repo
from apps.translation.models import UserLanguagePreference
from apps.translation.service import (
    CardTranslationResult,
    OpenAIGatewayTranslationClient,
    SegmentTranslationResult,
    request_article_translation,
)


def _auth_headers(clerk_user_id: str) -> dict[str, str]:
    return {"HTTP_AUTHORIZATION": f"Bearer {clerk_user_id}"}


def test_static_boundary_discover_ingestion_library_sync_never_import_generative_ai_clients() -> None:
    """Discover, ingestion, library, and sync modules must never import AI generation, TTS, or STT clients."""
    backend_apps_root = Path(__file__).resolve().parents[2]
    audited_apps = ("discovery", "ingestion", "library", "sync")
    forbidden_symbols = (
        "OpenAIGatewayTranslationClient",
        "translate_discover_cards",
        "request_article_translation",
        "UnifiedTTSService",
        "FishAudioSTTService",
        "request_audio_track",
        "CloudflareAIGatewayLLMProvider",
        "send_co_reader_message",
    )

    violations: list[str] = []
    for app_name in audited_apps:
        app_dir = backend_apps_root / app_name
        for py_file in sorted(app_dir.rglob("*.py")):
            if "tests" in py_file.parts or "migrations" in py_file.parts:
                continue
            source = py_file.read_text(encoding="utf-8")
            for symbol in forbidden_symbols:
                if symbol in source:
                    violations.append(f"{py_file.relative_to(backend_apps_root)} references {symbol}")

    assert violations == [], f"Background/non-AI apps must not couple to generative AI clients: {violations}"


@pytest.mark.django_db
def test_runtime_provider_spy_discover_collection_recommend_save_open_sync_trigger_zero_ai(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Spy on ALL real translation, Folio LLM, TTS, and STT clients/services and prove 0 calls fire."""
    prohibited_calls: list[str] = []

    def _forbid(name: str):
        def _boom(*args, **kwargs):
            prohibited_calls.append(name)
            raise AssertionError(f"Prohibited background AI/media call triggered: {name}")

        return _boom

    monkeypatch.setattr(OpenAIGatewayTranslationClient, "translate_blocks", _forbid("translation:blocks"))
    monkeypatch.setattr(OpenAIGatewayTranslationClient, "translate_card", _forbid("translation:card"))
    monkeypatch.setattr(CloudflareAIGatewayLLMProvider, "generate", _forbid("folio:llm_generate"))
    monkeypatch.setattr(UnifiedTTSService, "synthesize_fish_audio", _forbid("tts:fish"))
    monkeypatch.setattr(UnifiedTTSService, "stream_fish_audio", _forbid("tts:fish_stream"))
    monkeypatch.setattr(UnifiedTTSService, "synthesize_mimo_tts", _forbid("tts:mimo"))
    monkeypatch.setattr(UnifiedTTSService, "stream_mimo_tts", _forbid("tts:mimo_stream"))
    monkeypatch.setattr(UnifiedTTSService, "synthesize_edge_tts", _forbid("tts:edge"))
    monkeypatch.setattr(UnifiedTTSService, "stream_edge_tts", _forbid("tts:edge_stream"))
    monkeypatch.setattr(FishAudioSTTService, "transcribe_audio_url", _forbid("stt:url"))
    monkeypatch.setattr(FishAudioSTTService, "transcribe_bytes", _forbid("stt:bytes"))
    monkeypatch.setattr(FishAudioSTTService, "download_audio_url", _forbid("stt:download_audio"))

    # Also spy on outbound httpx so official podcast enclosures are NEVER downloaded/mirrored
    def _forbid_httpx(*args, **kwargs):
        prohibited_calls.append(f"httpx:{args[:2]}")
        raise AssertionError(f"Unexpected outbound HTTP call during Discover/Save/Open/Sync: {args[:2]}")

    monkeypatch.setattr(httpx, "get", _forbid_httpx)
    monkeypatch.setattr(httpx, "post", _forbid_httpx)

    article_src = DiscoverySource.objects.create(
        name="Essays Weekly",
        feed_url="https://essays.example.org/rss.xml",
        site_domain="essays.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        is_active=True,
        daily_candidate_budget=15,
    )
    podcast_src = DiscoverySource.objects.create(
        name="Systems Radio",
        feed_url="https://radio.example.org/podcast.xml",
        site_domain="radio.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.PODCAST_EPISODES,
        is_active=True,
        daily_candidate_budget=15,
    )

    def _mock_feed_fetcher(url: str, etag: str | None, lm: str | None, timeout: float) -> HttpConditionalResponse:
        if "podcast.xml" in url:
            xml = """<?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0"><channel><title>Systems Radio</title>
              <item>
                <title>Episode 9: Storage Engines</title>
                <link>https://radio.example.org/episodes/ep-9</link>
                <description>Original podcast episode notes about LSM trees.</description>
                <enclosure url="https://cdn.radio.example.org/ep-9.mp3" type="audio/mpeg" length="12345678" />
              </item>
            </channel></rss>"""
            return HttpConditionalResponse(status_code=200, text=xml, etag='"pod-1"')
        xml = """<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Essays Weekly</title>
          <item>
            <title>Designing Calm Reading Software</title>
            <link>https://essays.example.org/calm-reading</link>
            <description>An original essay on durable reading tools without speculative background AI.</description>
          </item>
        </channel></rss>"""
        return HttpConditionalResponse(status_code=200, text=xml, etag='"essay-1"')

    # 1. Daily Discover collection (RSS article + official podcast RSS enclosure)
    ledger = run_daily_discover_pipeline(
        run_date="2026-12-16",
        sources=[article_src, podcast_src],
        fetcher=_mock_feed_fetcher,
    )
    assert ledger.status == "completed"
    assert ledger.items_created == 2

    podcast_item = CatalogItem.objects.get(canonical_url="https://radio.example.org/episodes/ep-9")
    assert podcast_item.audio_enclosure_url == "https://cdn.radio.example.org/ep-9.mp3"

    # 2. User preferences default translate_discover_cards to False
    user = UserProfile.objects.create(clerk_user_id="zero_ai_user", email="zero-ai@example.com")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["technology"])
    lang_pref, _ = UserLanguagePreference.objects.get_or_create(user=user)
    assert lang_pref.translate_discover_cards is False

    # 3. Discover feed, section detail, related items, signals, and engagement events
    now = datetime(2026, 12, 16, 12, 0, tzinfo=UTC)
    feed = build_discover_feed(user=user, preferred_lang="zh-Hans", limit_per_section=10, now=now)
    cards = [card for section in feed["sections"] for card in section["cards"]]
    assert len(cards) >= 1
    assert all(card["translated_title"] is None for card in cards)
    assert all(card["translated_summary"] is None for card in cards)

    section_page = get_discover_section_page(
        section_key="top_picks", user=user, preferred_lang="zh-Hans", limit=10, now=now
    )
    assert all(card["translated_title"] is None for card in section_page["cards"])

    article_catalog = CatalogItem.objects.get(canonical_url="https://essays.example.org/calm-reading")
    get_related_catalog_items(article_id=article_catalog.article_id, user=user, limit=6, now=now)
    record_discover_url_signal(user=user, item_url=article_catalog.canonical_url, signal="open")
    record_engagement_event(user=user, catalog_item_id=article_catalog.id, event_type="open", dwell_seconds=12)

    # 4. Library Save (Zone A public article), Open (/content), Refresh (list), and Sync (pull/snapshot)
    article = article_catalog.article
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.save(update_fields=["access_state"])
    article_content_repo.write_article_content(
        article,
        blocks=[
            {
                "locator_id": "blk_v1_0001",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Durable reading software never generates translations or audio until requested.",
                "text_sha256": "abc",
            }
        ],
        detected_language="en",
    )
    lib_item = LibraryItem.objects.create(
        user=user,
        article=article,
        import_status=LibraryItem.ImportStatus.READY,
    )

    monkeypatch.setattr(
        ClerkBearerAuth,
        "authenticate",
        lambda self, request, token: user if token == user.clerk_user_id else None,
    )
    client = Client()
    headers = _auth_headers(user.clerk_user_id)
    save_resp = client.post(
        "/v1/library/imports",
        data='{"url":"https://essays.example.org/calm-reading","saved_via":"manual"}',
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="issue14-save-zero-ai-1",
        **headers,
    )
    assert save_resp.status_code in (200, 201, 202)
    assert client.get("/v1/library/items", **headers).status_code == 200
    assert client.get(f"/v1/library/items/{lib_item.id}/content", **headers).status_code == 200
    assert client.get("/v1/sync/pull?cursor=0&device_id=device-issue14-test", **headers).status_code == 200
    assert client.get("/v1/sync/snapshot?entity_type=library_item", **headers).status_code == 200

    assert prohibited_calls == [], f"Zero background AI/media calls allowed; saw: {prohibited_calls}"


@pytest.mark.django_db
def test_user_initiated_translation_tts_folio_and_transcript_first_work_with_zone_a_cache_and_zone_c_isolation() -> None:
    """Explicit user requests work end-to-end, hit Zone A caches across users, and isolate Zone C private content."""
    alice = UserProfile.objects.create(clerk_user_id="alice_ondemand", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="bob_ondemand", email="bob@example.com")

    # Public Zone A article shared between Alice and Bob
    pub_article = CanonicalArticle.objects.create(
        canonical_url="https://public.example.org/distributed-caching",
        url_hash="issue14_pub_hash_1",
        source_domain="public.example.org",
        title="Distributed Caching",
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        content_version=1,
    )
    article_content_repo.write_article_content(
        pub_article,
        blocks=[
            {
                "locator_id": "blk_v1_0001",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Authorized Zone A caches avoid redundant translation and TTS synthesis.",
                "text_sha256": "h1",
            }
        ],
        detected_language="en",
    )
    alice_pub_item = LibraryItem.objects.create(
        user=alice, article=pub_article, import_status=LibraryItem.ImportStatus.READY
    )
    bob_pub_item = LibraryItem.objects.create(
        user=bob, article=pub_article, import_status=LibraryItem.ImportStatus.READY
    )

    # Private Zone C article owned exclusively by Alice
    priv_article = CanonicalArticle.objects.create(
        canonical_url="https://private.example.org/newsletter-1",
        url_hash="issue14_priv_hash_1",
        source_domain="private.example.org",
        title="Private Memo",
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
        content_version=1,
    )
    article_content_repo.write_article_content(
        priv_article,
        blocks=[
            {
                "locator_id": "blk_v1_0001",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Confidential Zone C content belongs only to Alice.",
                "text_sha256": "h2",
            }
        ],
        detected_language="en",
    )
    LibraryItem.objects.create(
        user=alice, article=priv_article, import_status=LibraryItem.ImportStatus.READY
    )

    # 1. On-demand Translation: Alice miss -> Bob Zone A cache hit (0 provider calls) -> Bob blocked on Alice's Zone C
    tr_calls = {"count": 0}

    class CountingTranslationClient:
        def translate_card(self, *, title: str, summary: str, source_lang: str, target_lang: str) -> CardTranslationResult:
            tr_calls["count"] += 1
            return CardTranslationResult(translated_title=f"[{target_lang}] {title}", translated_summary=summary)

        def translate_blocks(self, *, blocks, source_lang: str, target_lang: str, glossary, segment_index: int) -> SegmentTranslationResult:
            tr_calls["count"] += 1
            return SegmentTranslationResult(
                translations_by_locator={
                    b["locator_id"]: f"[{target_lang}] {b.get('plain_text') or b.get('text') or ''}"
                    for b in blocks
                },
                input_tokens=50,
                output_tokens=40,
            )

    tr_client = CountingTranslationClient()
    tr_alice, alice_hit = request_article_translation(
        user=alice,
        article_id=pub_article.id,
        target_lang="zh-Hans",
        idempotency_key="tr-alice-pub-001",
        client=tr_client,
    )
    assert alice_hit is False
    assert tr_calls["count"] == 1
    assert tr_alice["visibility_zone"] == "public"

    tr_bob, bob_hit = request_article_translation(
        user=bob,
        article_id=pub_article.id,
        target_lang="zh-Hans",
        idempotency_key="tr-bob-pub-001",
        client=tr_client,
    )
    assert bob_hit is True
    assert tr_calls["count"] == 1, "Zone A translation cache hit must incur 0 provider calls"
    assert tr_bob["blocks"] == tr_alice["blocks"]

    with pytest.raises(TenantIsolationError):
        request_article_translation(
            user=bob,
            article_id=priv_article.id,
            target_lang="zh-Hans",
            idempotency_key="tr-bob-priv-001",
            client=tr_client,
        )

    # 2. On-demand TTS: Alice miss -> Bob Zone A cache hit ($0 ledger entry, 0 synthesis calls)
    tts_calls = {"count": 0}
    base_tts = DeterministicMockTTSProvider()

    class CountingTTSProvider(DeterministicMockTTSProvider):
        def synthesize_segment(self, *args, **kwargs):
            tts_calls["count"] += 1
            return base_tts.synthesize_segment(*args, **kwargs)

    tts_provider = CountingTTSProvider()
    track_alice, tts_hit_alice = request_audio_track(
        user=alice,
        library_item_id=alice_pub_item.id,
        audio_mode="original",
        language="en",
        provider=tts_provider,
    )
    assert tts_hit_alice is False
    assert track_alice.status == AudioTrack.Status.READY
    assert tts_calls["count"] >= 1
    calls_after_alice = tts_calls["count"]

    track_bob, tts_hit_bob = request_audio_track(
        user=bob,
        library_item_id=bob_pub_item.id,
        audio_mode="original",
        language="en",
        provider=tts_provider,
    )
    assert tts_hit_bob is True
    assert track_bob.id == track_alice.id
    assert tts_calls["count"] == calls_after_alice, "Zone A TTS cache hit must incur 0 synthesis calls"
    bob_ledger = AudioQuotaLedger.objects.filter(user=bob, cache_hit=True).order_by("-created_at").first()
    assert bob_ledger is not None
    assert bob_ledger.char_count == 0
    assert float(bob_ledger.estimated_cost_usd) == 0.0

    # 3. On-demand Folio Summary/Q&A works cleanly on explicit user action
    class StubFolioProvider:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            return LLMGenerationResult(
                answer_sections=[
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Zone A caches speed up repeated on-demand reader actions [1].",
                        "citation_indices": [1],
                        "external_ref_indices": [],
                    }
                ],
                citations=[
                    {
                        "citation_index": 1,
                        "locator_id": "blk_v1_0001",
                        "quoted_snippet": "Authorized Zone A caches",
                    }
                ],
                external_sources=[],
                gateway_provider="stub",
                gateway_model="stub-folio-model",
                prompt_tokens=40,
                completion_tokens=20,
                latency_ms=5,
            )

    thread = CoReaderThread.objects.create(
        user=alice,
        library_item=alice_pub_item,
        article=pub_article,
        title="Summary thread",
    )
    _, assistant_msg = send_co_reader_message(
        user=alice,
        thread_id=thread.id,
        action_kind=CoReaderMessage.ActionKind.QA,
        prompt="Summarize this article",
        response_language="en",
        selected_locator_ids=[],
        selected_quote="",
        allow_external_context=False,
        idempotency_key="folio-alice-sum-001",
        provider=StubFolioProvider(),
    )
    assert assistant_msg.status == CoReaderMessage.Status.COMPLETED
    assert "Zone A caches" in assistant_msg.content_markdown

    # 4. Transcript-First: lawful RSS transcript succeeds with 0 STT calls; transient caption error fails closed without STT
    stt_invoked = {"count": 0}

    class SpySTTProvider:
        provider_name = "spy_stt"

        def transcribe(self, audio_url: str, *, audio_language_hint: str | None = None) -> TranscriptTrack:
            stt_invoked["count"] += 1
            raise AssertionError("STT must not fire when RSS transcript exists or caption provider transiently fails")

    class FailingCaptionProvider:
        provider_name = "caption_outage"

        def fetch_tracks(self, url: str, *, external_media_id=None, audio_language_hint=None):
            raise TimeoutError("upstream caption timeout")

    resolver_with_rss = TranscriptResolver(stt_provider=SpySTTProvider())
    resolved_rss, rss_state = resolver_with_rss.resolve_with_status(
        canonical_url="https://radio.example.org/episodes/ep-9",
        audio_url="https://cdn.radio.example.org/ep-9.mp3",
        audio_lawfully_accessible=True,
        inline_tracks=[
            TranscriptTrack(
                audio_language="en",
                transcript_language="en",
                source_kind="rss_transcript",
                segments=[{"start_ms": 0, "end_ms": 3000, "text": "Welcome to Systems Radio episode nine on storage."}],
            )
        ],
    )
    assert resolved_rss is not None
    assert resolved_rss.source_kind == "rss_transcript"
    assert rss_state == TranscriptAvailabilityState.EXISTS
    assert stt_invoked["count"] == 0

    resolver_transient = TranscriptResolver(
        existing_providers=[FailingCaptionProvider()],
        stt_provider=SpySTTProvider(),
    )
    resolved_outage, outage_state = resolver_transient.resolve_with_status(
        canonical_url="https://youtube.com/watch?v=test123",
        audio_url="https://cdn.radio.example.org/ep-9.mp3",
        audio_lawfully_accessible=True,
    )
    assert resolved_outage is None
    assert outage_state == TranscriptAvailabilityState.PROVIDER_TEMPORARY_FAILURE
    assert stt_invoked["count"] == 0
