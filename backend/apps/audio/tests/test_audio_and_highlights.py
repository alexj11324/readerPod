import uuid
from decimal import Decimal

import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.audio.api import router as audio_router
from apps.audio.models import (
    AnnotationNote,
    AudioPlaybackQueueItem,
    AudioQuotaLedger,
    AudioSegment,
    AudioTrack,
    Highlight,
)
from apps.audio.service import (
    FREE_TTS_CHAR_LIMIT,
    DeterministicMockTTSProvider,
    TTSSynthesisBlock,
    TTSSynthesisError,
    TTSSynthesisResult,
    audio_store,
    build_r2_audio_key,
    set_tts_provider,
)
from apps.extraction.locators import build_content_blocks
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import TenantIsolationError, build_r2_content_key, content_store

AUDIO_MODELS = (
    Highlight,
    AnnotationNote,
    AudioTrack,
    AudioSegment,
    AudioQuotaLedger,
    AudioPlaybackQueueItem,
)


@pytest.fixture(scope="session", autouse=True)
def _ensure_audio_tables(django_db_setup, django_db_blocker):
    with django_db_blocker.unblock():
        existing = set(connection.introspection.table_names())
        with connection.schema_editor() as editor:
            for model in AUDIO_MODELS:
                if model._meta.db_table not in existing:
                    editor.create_model(model)
                    existing.add(model._meta.db_table)


@pytest.fixture(autouse=True)
def _reset_stores_and_provider():
    content_store.clear_memory()
    audio_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())
    yield
    content_store.clear_memory()
    audio_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="audio_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="audio_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def api_client(monkeypatch, users):
    token_map = {"tok-alice": users["alice"], "tok-bob": users["bob"]}

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"audio_test_{uuid.uuid4().hex[:8]}")
    test_api.add_router("", audio_router)
    return TestClient(test_api)


def _auth(token: str, **extra: str) -> dict[str, str]:
    headers = {"Authorization": f"Bearer {token}"}
    headers.update(extra)
    return headers


def _seed_article_and_item(
    user: UserProfile,
    *,
    title: str = "Understanding Memory Bandwidth",
    domain: str = "systems.example.com",
    authors: list[str] | None = None,
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    tags: list[str] | None = None,
    raw_texts: list[str] | None = None,
):
    texts = raw_texts or [
        "Memory bandwidth is the primary bottleneck for modern inference workloads.",
        "Arithmetic intensity determines whether a kernel is compute-bound or memory-bound.",
        "Quantization reduces bytes transferred per weight and improves throughput.",
    ]
    blocks = build_content_blocks(
        [{"block_type": "paragraph", "plain_text": t} for t in texts]
    )
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=f"https://{domain}/article-{uuid.uuid4().hex[:8]}",
        url_hash=uuid.uuid4().hex,
        visibility_zone=visibility_zone,
        owner_user=user if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else None,
        source_domain=domain,
        title=title,
        authors=authors if authors is not None else ["Jane Doe"],
        detected_language="en",
        content_version=1,
        word_count=sum(len(t.split()) for t in texts),
    )
    r2_key = build_r2_content_key(
        article_id=article.id,
        content_version=article.content_version,
        visibility_zone=visibility_zone,
        owner_user_id=article.owner_user_id,
    )
    content_store.put_json(
        r2_key,
        {
            "schema_version": 1,
            "article_id": str(article.id),
            "content_version": 1,
            "detected_language": "en",
            "blocks": [b.to_dict() for b in blocks],
        },
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])

    item = LibraryItem.objects.create(
        user=user,
        article=article,
        tags=tags or ["systems", "ai"],
    )
    return article, item, blocks


@pytest.mark.django_db
def test_highlights_notes_crud_idempotency_and_notebook_filters(api_client, users):
    _, item, blocks = _seed_article_and_item(users["alice"], tags=["systems", "hardware"])
    loc0 = blocks[0].locator_id
    loc1 = blocks[1].locator_id

    # Invalid locator_id -> 400
    bad_resp = api_client.post(
        f"/library/items/{item.id}/annotations",
        json={
            "id": str(uuid.uuid4()),
            "kind": "highlight",
            "content_version": 1,
            "start_locator_id": "invalid_locator",
            "end_locator_id": loc0,
            "start_offset": 0,
            "end_offset": 10,
            "view_language": "en",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "hl-idem-0001"}),
    )
    assert bad_resp.status_code == 400

    # Create highlight + note -> 201
    hl_id = str(uuid.uuid4())
    create_resp = api_client.post(
        f"/library/items/{item.id}/annotations",
        json={
            "id": hl_id,
            "kind": "note",
            "content_version": 1,
            "start_locator_id": loc0,
            "end_locator_id": loc0,
            "start_offset": 0,
            "end_offset": 30,
            "quoted_text": "Memory bandwidth is the primary",
            "note_body": "Key hardware insight",
            "color": "blue",
            "view_language": "en",
            "view_mode": "bilingual",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "hl-idem-0002"}),
    )
    assert create_resp.status_code == 201
    assert create_resp.json()["id"] == hl_id
    assert create_resp.json()["color"] == "blue"
    assert AnnotationNote.objects.filter(highlight_id=hl_id).count() == 1

    # Idempotent retry -> 200
    retry_resp = api_client.post(
        f"/library/items/{item.id}/annotations",
        json={
            "id": hl_id,
            "kind": "note",
            "content_version": 1,
            "start_locator_id": loc0,
            "end_locator_id": loc0,
            "start_offset": 0,
            "end_offset": 30,
            "quoted_text": "Memory bandwidth is the primary",
            "note_body": "Key hardware insight",
            "color": "blue",
            "view_language": "en",
            "view_mode": "bilingual",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "hl-idem-0002"}),
    )
    assert retry_resp.status_code == 200

    # Create a second highlight (yellow)
    hl2_id = str(uuid.uuid4())
    resp2 = api_client.post(
        f"/library/items/{item.id}/annotations",
        json={
            "id": hl2_id,
            "kind": "highlight",
            "content_version": 1,
            "start_locator_id": loc1,
            "end_locator_id": loc1,
            "start_offset": 0,
            "end_offset": 20,
            "quoted_text": "Arithmetic intensity",
            "color": "yellow",
            "view_language": "en",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "hl-idem-0003"}),
    )
    assert resp2.status_code == 201

    # Cross-user tenant isolation -> Bob gets 404
    bob_list = api_client.get(
        f"/library/items/{item.id}/annotations", headers=_auth("tok-bob")
    )
    assert bob_list.status_code == 404

    # List item annotations filtered by kind
    notes_only = api_client.get(
        f"/library/items/{item.id}/annotations?kind=note", headers=_auth("tok-alice")
    )
    assert notes_only.status_code == 200
    assert len(notes_only.json()["items"]) == 1
    assert notes_only.json()["items"][0]["id"] == hl_id

    # Notebook search & filters (q, color, tag)
    nb_q = api_client.get(
        "/notebook/annotations?q=bandwidth&color=blue&tag=hardware",
        headers=_auth("tok-alice"),
    )
    assert nb_q.status_code == 200
    assert len(nb_q.json()["items"]) == 1
    assert nb_q.json()["items"][0]["article_title"] == "Understanding Memory Bandwidth"
    assert nb_q.json()["items"][0]["annotation"]["id"] == hl_id

    # Patch note & color
    patch_resp = api_client.patch(
        f"/library/items/{item.id}/annotations/{hl_id}",
        json={"note_body": "Updated hardware note", "color": "green"},
        headers=_auth("tok-alice"),
    )
    assert patch_resp.status_code == 200
    assert patch_resp.json()["note_body"] == "Updated hardware note"
    assert patch_resp.json()["color"] == "green"
    assert AnnotationNote.objects.get(highlight_id=hl_id).body == "Updated hardware note"

    # Soft delete -> 204 and excluded from Notebook
    del_resp = api_client.delete(
        f"/library/items/{item.id}/annotations/{hl_id}",
        headers=_auth("tok-alice"),
    )
    assert del_resp.status_code == 204
    nb_after = api_client.get("/notebook/annotations", headers=_auth("tok-alice"))
    assert len(nb_after.json()["items"]) == 1
    assert nb_after.json()["items"][0]["annotation"]["id"] == hl2_id


@pytest.mark.django_db
def test_original_and_translated_tts_r2_cache_hit_and_alignment(api_client, users):
    article, item, blocks = _seed_article_and_item(users["alice"])

    # Seed translated blocks for zh-Hans (simulating feature 003 output)
    translation_key = f"translations/{article.id}/v{article.content_version}/zh-Hans.json"
    content_store.put_json(
        translation_key,
        {
            "translation_version": 2,
            "segments": [
                {"locator_id": blocks[0].locator_id, "translated_text": "内存带宽是现代推理工作负载的主要瓶颈。"},
                {"locator_id": blocks[1].locator_id, "translated_text": "算术强度决定了内核是计算受限还是内存受限。"},
                {"locator_id": blocks[2].locator_id, "translated_text": "量化减少了每个权重传输的字节数并提高了吞吐量。"},
            ],
        },
    )

    class SpyTTSProvider(DeterministicMockTTSProvider):
        def __init__(self) -> None:
            self.calls = 0

        def synthesize_segment(
            self,
            *,
            blocks: list[TTSSynthesisBlock],
            language: str,
            voice_id: str,
            audio_format: str = "aac",
        ) -> TTSSynthesisResult:
            self.calls += 1
            return super().synthesize_segment(
                blocks=blocks, language=language, voice_id=voice_id, audio_format=audio_format
            )

    spy = SpyTTSProvider()
    set_tts_provider(spy)

    # List voices
    voices_resp = api_client.get("/audio/voices?language=zh-Hans", headers=_auth("tok-alice"))
    assert voices_resp.status_code == 200
    assert all(v["language"] == "zh-Hans" for v in voices_resp.json()["voices"])

    # 1) Request Original TTS (en) -> 202 synthesized
    orig_resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "original",
            "language": "en",
            "voice_id": "voice_en_01",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-orig-0001"}),
    )
    assert orig_resp.status_code == 202
    orig_body = orig_resp.json()
    assert orig_body["audio_mode"] == "original"
    assert orig_body["language"] == "en"
    assert orig_body["status"] == "ready"
    assert orig_body["cache_hit"] is False
    assert spy.calls == 1

    # Verify deterministic locator_id <-> start_ms/end_ms cues
    cues = orig_body["segments"][0]["timestamp_cues"]
    assert [c["locator_id"] for c in cues] == [b.locator_id for b in blocks]
    assert cues[0]["start_ms"] == 0
    assert cues[0]["end_ms"] == cues[1]["start_ms"]
    assert orig_body["segments"][0]["signed_audio_url"] is not None

    # 2) Replay same Original TTS -> 200 R2 cache hit, ZERO additional provider calls!
    replay_resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "original",
            "language": "en",
            "voice_id": "voice_en_01",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-orig-0002"}),
    )
    assert replay_resp.status_code == 200
    assert replay_resp.json()["cache_hit"] is True
    assert replay_resp.json()["id"] == orig_body["id"]
    assert spy.calls == 1  # Zero redundant TTS provider billing

    # 3) Independent Translated TTS (zh-Hans) -> separate track with translation_version=2
    trans_resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "translated",
            "language": "zh-Hans",
            "voice_id": "voice_zh_01",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-zh-0001"}),
    )
    assert trans_resp.status_code == 202
    trans_body = trans_resp.json()
    assert trans_body["id"] != orig_body["id"]
    assert trans_body["audio_mode"] == "translated"
    assert trans_body["language"] == "zh-Hans"
    assert trans_body["translation_version"] == 2
    assert spy.calls == 2


@pytest.mark.django_db
def test_zone_c_private_audio_isolation_and_r2_keys(api_client, users):
    _, item, _ = _seed_article_and_item(
        users["alice"],
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "original",
            "language": "en",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-priv-0001"}),
    )
    assert resp.status_code == 202
    track_id = resp.json()["id"]
    assert resp.json()["visibility_zone"] == "private"

    # Verify R2 key uses strict Zone C per-user prefix
    seg = AudioSegment.objects.get(track_id=track_id, segment_index=0)
    assert seg.r2_audio_key.startswith(f"private/{users['alice'].id}/audio/{track_id}/")

    # Bob MUST NOT read Alice's private Zone C audio track
    bob_get = api_client.get(f"/audio/tracks/{track_id}", headers=_auth("tok-bob"))
    assert bob_get.status_code == 404

    # Missing owner_user_id on private key raises TenantIsolationError
    with pytest.raises(TenantIsolationError):
        build_r2_audio_key(
            track_id=track_id,
            segment_index=0,
            visibility_zone="private",
            owner_user_id=None,
        )


@pytest.mark.django_db
def test_segment_failure_retry_and_cancellation_and_quota(api_client, users):
    _, item, _ = _seed_article_and_item(
        users["alice"],
        raw_texts=["A" * 700, "B" * 700, "C" * 700],
    )

    class FlakySecondSegmentProvider(DeterministicMockTTSProvider):
        def __init__(self) -> None:
            self.fail_second = True
            self.call_count = 0

        def synthesize_segment(
            self,
            *,
            blocks: list[TTSSynthesisBlock],
            language: str,
            voice_id: str,
            audio_format: str = "aac",
        ) -> TTSSynthesisResult:
            self.call_count += 1
            if self.fail_second and any(b.text.startswith("B") for b in blocks):
                raise TTSSynthesisError("provider_timeout", "Simulated timeout on segment 1")
            return super().synthesize_segment(
                blocks=blocks, language=language, voice_id=voice_id, audio_format=audio_format
            )

    flaky = FlakySecondSegmentProvider()
    set_tts_provider(flaky)

    # First attempt: segment 1 fails, segments 0 & 2 succeed -> partial track
    resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "original",
            "language": "en",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-flaky-0001"}),
    )
    assert resp.status_code == 202
    body = resp.json()
    assert body["status"] == "partial"
    assert body["total_segments"] == 3
    assert body["ready_segments"] == 2
    assert body["segments"][1]["status"] == "failed"
    assert body["segments"][1]["error_code"] == "provider_timeout"

    # Retry ONLY segment 1 -> succeeds and promotes track to ready
    flaky.fail_second = False
    calls_before_retry = flaky.call_count
    retry_resp = api_client.post(
        f"/audio/tracks/{body['id']}/segments/1/retry",
        headers=_auth("tok-alice"),
    )
    assert retry_resp.status_code == 202
    assert retry_resp.json()["status"] == "ready"
    assert flaky.call_count == calls_before_retry + 1  # Only segment 1 retried

    track_after = api_client.get(f"/audio/tracks/{body['id']}", headers=_auth("tok-alice"))
    assert track_after.json()["status"] == "ready"
    assert track_after.json()["ready_segments"] == 3

    # Test cancellation preserves ready segments while cancelling queued ones
    seg2 = AudioSegment.objects.get(track_id=body["id"], segment_index=2)
    seg2.status = AudioSegment.Status.QUEUED
    seg2.save(update_fields=["status"])
    cancel_resp = api_client.post(
        f"/audio/tracks/{body['id']}/cancel", headers=_auth("tok-alice")
    )
    assert cancel_resp.status_code == 200
    assert cancel_resp.json()["status"] == "cancelled"
    assert cancel_resp.json()["ready_segments"] == 2
    assert cancel_resp.json()["segments"][2]["status"] == "cancelled"

    # Test quota enforcement (exhaust free tier -> 429)
    track = AudioTrack.objects.get(id=body["id"])
    quota_before = api_client.get("/audio/quota", headers=_auth("tok-alice"))
    assert quota_before.status_code == 200
    AudioQuotaLedger.objects.create(
        user=users["alice"],
        track=track,
        provider_name="deterministic_tts",
        language="en",
        char_count=FREE_TTS_CHAR_LIMIT,
        duration_ms=1000,
        cache_hit=False,
        latency_ms=10,
        estimated_cost_usd=Decimal("0.750000"),
        billing_period=quota_before.json()["billing_period"],
    )
    exhausted_resp = api_client.post(
        "/audio/tracks",
        json={
            "library_item_id": str(item.id),
            "audio_mode": "original",
            "language": "ja",
            "voice_id": "voice_ja_01",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "tts-quota-0001"}),
    )
    assert exhausted_resp.status_code == 429
    assert exhausted_resp.json()["code"] == "quota_exceeded"


@pytest.mark.django_db
def test_progress_playback_queue_and_honest_related_articles(api_client, users):
    art1, item1, blocks1 = _seed_article_and_item(
        users["alice"], title="Article One", authors=["Ada Lovelace"], domain="blog.example.com"
    )
    art2, item2, _ = _seed_article_and_item(
        users["alice"], title="Article Two", authors=["Ada Lovelace"], domain="other.example.com"
    )
    art3, _, _ = _seed_article_and_item(
        users["alice"], title="Unrelated", authors=["Someone Else"], domain="random.example.net"
    )

    # Playback queue PUT + GET
    put_resp = api_client.put(
        "/audio/queue",
        json={
            "items": [
                {
                    "library_item_id": str(item1.id),
                    "audio_mode": "original",
                    "language": "en",
                    "voice_id": "voice_en_01",
                    "queue_order": 1.0,
                },
                {
                    "library_item_id": str(item2.id),
                    "audio_mode": "translated",
                    "language": "zh-Hans",
                    "voice_id": "voice_zh_01",
                    "queue_order": 2.0,
                },
            ]
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "queue-idem-0001"}),
    )
    assert put_resp.status_code == 200
    assert len(put_resp.json()["items"]) == 2

    # Update unified reading & audio listening progress
    prog_resp = api_client.patch(
        f"/library/items/{item1.id}/progress",
        json={
            "progress_locator_id": blocks1[1].locator_id,
            "progress_ratio": 0.5,
            "audio_offset_ms": 14500,
        },
        headers=_auth("tok-alice"),
    )
    assert prog_resp.status_code == 200
    assert prog_resp.json()["progress_locator_id"] == blocks1[1].locator_id
    assert prog_resp.json()["audio_offset_ms"] == 14500

    # Verify queue item preserved last_locator_id & last_offset_ms
    q_after = api_client.get("/audio/queue", headers=_auth("tok-alice"))
    assert q_after.json()["items"][0]["last_locator_id"] == blocks1[1].locator_id
    assert q_after.json()["items"][0]["last_offset_ms"] == 14500

    # Honest "More Like This": art1 matches art2 (Same Author), art3 has no real matches -> empty
    rel1 = api_client.get(f"/articles/{art1.id}/related", headers=_auth("tok-alice"))
    assert rel1.status_code == 200
    assert len(rel1.json()["items"]) == 1
    assert rel1.json()["items"][0]["article_id"] == str(art2.id)
    assert rel1.json()["items"][0]["reason_label"] == "Same Author"

    rel3 = api_client.get(f"/articles/{art3.id}/related", headers=_auth("tok-alice"))
    assert rel3.status_code == 200
    assert rel3.json()["items"] == []


@pytest.mark.django_db
def test_long_article_sentence_chunking_fast_chunk0_and_start_locator_ordering(api_client, users):
    from apps.audio.service import chunk_blocks_for_tts, request_audio_track, retry_audio_segment

    # Oversized single bilingual paragraph (> 1200 chars) + multiple normal paragraphs
    oversized_en = " ".join(
        f"Sentence {i} discusses long-form audio synthesis stability across complex paragraphs."
        for i in range(1, 26)
    )
    oversized_zh = "".join(
        f"第{i}句验证中文长段落按句号边界切分，绝不截断、不漏读、不重复。" for i in range(1, 35)
    )
    _, item, blocks = _seed_article_and_item(
        users["alice"],
        raw_texts=[
            oversized_en,
            "Short transition paragraph between two dense sections.",
            oversized_zh,
            "Closing summary paragraph for final verification.",
        ],
    )

    synth_blocks = [TTSSynthesisBlock(locator_id=b.locator_id, text=b.plain_text) for b in blocks]
    chunks = chunk_blocks_for_tts(
        synth_blocks,
        max_chars_per_segment=600,
        first_segment_max_chars=240,
    )
    assert len(chunks) >= 5
    # Chunk 0 uses fast-start TTFB budget (<= 240 chars); subsequent chunks scale up to 600 chars
    assert sum(len(b.text) for b in chunks[0]) <= 240
    assert all(sum(len(b.text) for b in c) <= 600 for c in chunks[1:])
    # Lossless coverage: every sentence from oversized_en and oversized_zh appears exactly once in order
    joined = " ".join(b.text for chunk in chunks for b in chunk)
    for i in range(1, 26):
        assert joined.count(f"Sentence {i} discusses") == 1
    for i in range(1, 35):
        assert joined.count(f"第{i}句验证中文长段落") == 1

    # Verify start_locator_id synthesizes target segment FIRST while keeping segment_index strictly monotonic
    synth_order: list[list[str]] = []
    seen_voices: set[str] = set()

    class OrderSpyProvider(DeterministicMockTTSProvider):
        def __init__(self) -> None:
            self.fail_once_text: str | None = None

        def synthesize_segment(
            self,
            *,
            blocks: list[TTSSynthesisBlock],
            language: str,
            voice_id: str,
            audio_format: str = "aac",
        ) -> TTSSynthesisResult:
            seen_voices.add(voice_id)
            synth_order.append([b.locator_id for b in blocks])
            if self.fail_once_text and any(self.fail_once_text in b.text for b in blocks):
                self.fail_once_text = None
                raise TTSSynthesisError("rate_limited", "Simulated 429 on split segment")
            return super().synthesize_segment(
                blocks=blocks, language=language, voice_id=voice_id, audio_format=audio_format
            )

    spy = OrderSpyProvider()
    spy.fail_once_text = "Sentence 18 discusses"
    target_locator = blocks[2].locator_id  # Mid-article zh paragraph

    track, cache_hit = request_audio_track(
        user=users["alice"],
        library_item_id=item.id,
        audio_mode="original",
        language="en",
        voice_id="voice_en_02",
        start_locator_id=target_locator,
        idempotency_key="tts-long-order-01",
        provider=spy,
    )
    assert cache_hit is False
    assert target_locator in synth_order[0], "Synthesis must start at segment containing start_locator_id first for fast TTFB"
    assert seen_voices == {"voice_en_02"}, "Voice must stay identical across all segments"

    persisted_segs = list(track.segments.all().order_by("segment_index"))
    assert [s.segment_index for s in persisted_segs] == list(range(len(persisted_segs)))
    assert persisted_segs[0].locator_ids[0] == blocks[0].locator_id, "segment_index 0 must stay document start"
    assert persisted_segs[-1].locator_ids[-1] == blocks[-1].locator_id, "last segment must stay document end"

    # Retry ONLY the failed split segment and verify it synthesizes the split slice with the exact same voice
    failed_seg = next(s for s in persisted_segs if s.status == AudioSegment.Status.FAILED)
    retried_seg = retry_audio_segment(
        user=users["alice"],
        track_id=track.id,
        segment_index=failed_seg.segment_index,
        provider=spy,
    )
    assert retried_seg.status == AudioSegment.Status.READY
    assert retried_seg.char_count < len(oversized_en), "Split-segment retry must synthesize only that slice"
    assert seen_voices == {"voice_en_02"}

    # Retrying an already-READY segment is idempotent with 0 provider calls
    calls_before = len(synth_order)
    idem_seg = retry_audio_segment(
        user=users["alice"],
        track_id=track.id,
        segment_index=failed_seg.segment_index,
        provider=spy,
    )
    assert idem_seg.status == AudioSegment.Status.READY
    assert len(synth_order) == calls_before


@pytest.mark.django_db
def test_mid_flight_track_cancellation_stops_remaining_segments_and_prevents_r2_or_quota_writes(users):
    from apps.audio.service import cancel_audio_track, request_audio_track

    _, item, _ = _seed_article_and_item(
        users["alice"],
        raw_texts=["First " + ("A" * 700), "Second " + ("B" * 700), "Third " + ("C" * 700)],
    )

    synthesized_indices: list[int] = []

    class CancelDuringSecondSegmentProvider(DeterministicMockTTSProvider):
        def synthesize_segment(
            self,
            *,
            blocks: list[TTSSynthesisBlock],
            language: str,
            voice_id: str,
            audio_format: str = "aac",
        ) -> TTSSynthesisResult:
            text = blocks[0].text
            if text.startswith("First"):
                synthesized_indices.append(0)
            elif text.startswith("Second"):
                synthesized_indices.append(1)
                # Simulate user tapping Stop/Cancel while segment 1 is in flight
                track = AudioTrack.objects.get(article=item.article)
                cancel_audio_track(user=users["alice"], track_id=track.id)
            else:
                synthesized_indices.append(2)
            return super().synthesize_segment(
                blocks=blocks, language=language, voice_id=voice_id, audio_format=audio_format
            )

    track, _ = request_audio_track(
        user=users["alice"],
        library_item_id=item.id,
        audio_mode="original",
        language="en",
        idempotency_key="tts-mid-cancel-01",
        provider=CancelDuringSecondSegmentProvider(),
    )

    assert synthesized_indices == [0, 1], "Segment 2 must never invoke provider after cancellation"
    assert track.status == AudioTrack.Status.CANCELLED
    assert track.ready_segments == 1
    segs = list(track.segments.all().order_by("segment_index"))
    assert segs[0].status == AudioSegment.Status.READY
    assert segs[1].status == AudioSegment.Status.CANCELLED
    assert segs[1].r2_audio_key is None, "Cancelled in-flight segment must not persist partial R2 object"
    assert segs[2].status == AudioSegment.Status.CANCELLED
    # Only segment 0 billed to AudioQuotaLedger
    assert AudioQuotaLedger.objects.filter(track=track, cache_hit=False).count() == 1

