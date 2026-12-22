import uuid
from unittest.mock import MagicMock

import pytest
from django.db import connection
from django.test import override_settings
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.audio.api import router as audio_router
from apps.audio.models import Highlight
from apps.audio.service import (
    AudioBinaryStore,
    AudioValidationError,
    create_or_upsert_highlight,
    get_related_articles,
    list_notebook_entries,
)
from apps.extraction import markdown_content
from apps.extraction.locators import build_transcript_segments
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store


@pytest.fixture(autouse=True)
def _clean_store():
    content_store.clear_memory()
    yield
    content_store.clear_memory()


@pytest.fixture
def audio_user(db):
    return UserProfile.objects.create(
        clerk_user_id="perf_audio_alice",
        email="perf_audio_alice@example.com",
    )


@pytest.fixture
def audio_client(monkeypatch, audio_user):
    def fake_auth(self, request, token: str):
        return audio_user if token == "tok-audio" else None

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_auth)
    api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"perf_audio_{uuid.uuid4().hex[:8]}")
    api.add_router("", audio_router)
    return TestClient(api)


def test_audio_binary_store_caches_boto3_client_with_botocore_config(monkeypatch):
    import boto3

    store = AudioBinaryStore()
    calls: list[dict] = []
    fake_s3 = MagicMock()
    fake_s3.generate_presigned_url.return_value = "https://r2.signed/seg.m4a"

    def fake_boto3_client(service_name, **kwargs):
        calls.append({"service": service_name, **kwargs})
        return fake_s3

    monkeypatch.setattr(boto3, "client", fake_boto3_client)

    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://acct.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="audio-key",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="audio-secret",
        CLOUDFLARE_R2_BUCKET="readerpod-content",
    ):
        for idx in range(30):
            url, _ = store.generate_signed_url(
                f"public-audio/track1/{idx}.m4a", user_id=uuid.uuid4()
            )
            assert url == "https://r2.signed/seg.m4a"

    assert len(calls) == 1
    cfg = calls[0]["config"]
    assert cfg.connect_timeout == 5
    assert cfg.read_timeout == 30
    assert cfg.max_pool_connections == 32


@pytest.mark.django_db
def test_create_highlight_validates_non_transcript_locator_via_sidecar_only(
    audio_user, monkeypatch
):
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/fast-highlight",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Fast Highlight Article",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    written = article_content_repo.write_article_content(
        article,
        markdown_body="# Title\n\nParagraph one for fast sidecar locator validation.",
    )
    target_locator = written["blocks"][1]["locator_id"]
    item = LibraryItem.objects.create(user=audio_user, article=article)

    # Also seed a TranscriptDocument to prove we don't query/download it for blk_ locators
    trn_segs = build_transcript_segments(
        [{"start_ms": 0, "end_ms": 3000, "text": "Spoken audio segment."}]
    )
    trn_key = f"public-transcripts/{article.id}/v1.json"
    content_store.put_json(trn_key, {"segments": [s.to_dict() for s in trn_segs]})
    TranscriptDocument.objects.create(
        article=article,
        audio_language="en",
        transcript_language="en",
        source_kind=TranscriptDocument.SourceKind.MANUAL_CAPTION,
        r2_transcript_key=trn_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )

    real_get_text = content_store.get_text
    read_keys: list[str] = []

    def tracking_get_text(key: str) -> str | None:
        read_keys.append(key)
        return real_get_text(key)

    monkeypatch.setattr(content_store, "get_text", tracking_get_text)
    monkeypatch.setattr(
        markdown_content,
        "parse_markdown_to_canonical_document",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("Must not parse Markdown AST")),
    )
    monkeypatch.setattr(
        "apps.library.storage.parse_markdown_to_canonical_document",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("Must not parse Markdown AST")),
    )

    with CaptureQueriesContext(connection) as queries:
        hl, created = create_or_upsert_highlight(
            user=audio_user,
            library_item_id=item.id,
            annotation_id=uuid.uuid4(),
            kind=Highlight.Kind.HIGHLIGHT,
            content_version=1,
            start_locator_id=target_locator,
            end_locator_id=target_locator,
            start_offset=0,
            end_offset=10,
            quoted_text="Paragraph ",
            note_body="",
            color=Highlight.Color.YELLOW,
            view_language="en",
            view_mode=Highlight.ViewMode.ORIGINAL,
            idempotency_key="idem-fast-hl-0001",
        )
    assert created is True
    assert hl.start_locator_id == target_locator
    # Only sidecar was read — NEVER the .md body or transcript JSON!
    assert read_keys == [article.r2_sidecar_key]
    assert all("transcript_document" not in q["sql"].lower() for q in queries)
    assert all("content_json" not in q["sql"] for q in queries)

    # Transcript locator still validates against TranscriptDocument
    trn_loc = trn_segs[0].locator_id
    hl_trn, created_trn = create_or_upsert_highlight(
        user=audio_user,
        library_item_id=item.id,
        annotation_id=uuid.uuid4(),
        kind=Highlight.Kind.HIGHLIGHT,
        content_version=1,
        start_locator_id=trn_loc,
        end_locator_id=trn_loc,
        start_offset=0,
        end_offset=6,
        quoted_text="Spoken",
        note_body="",
        color=Highlight.Color.BLUE,
        view_language="en",
        view_mode=Highlight.ViewMode.ORIGINAL,
        idempotency_key="idem-fast-hl-0002",
    )
    assert created_trn is True
    assert hl_trn.start_locator_id == trn_loc

    # Bogus block locator is still rejected
    with pytest.raises(AudioValidationError):
        create_or_upsert_highlight(
            user=audio_user,
            library_item_id=item.id,
            annotation_id=uuid.uuid4(),
            kind=Highlight.Kind.HIGHLIGHT,
            content_version=1,
            start_locator_id="blk_v1_9999_deadbeef",
            end_locator_id="blk_v1_9999_deadbeef",
            start_offset=0,
            end_offset=5,
            quoted_text="Bogus",
            note_body="",
            color=Highlight.Color.YELLOW,
            view_language="en",
            view_mode=Highlight.ViewMode.ORIGINAL,
            idempotency_key="idem-fast-hl-0003",
        )


@pytest.mark.django_db
def test_list_notebook_entries_pushes_filters_and_limit_into_sql_and_defers_content_json(
    audio_user,
):
    art = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/notebook-perf",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="notes.example.org",
        title="Notebook Performance Essay",
        content_json={"blocks": [{"plain_text": "HEAVY"}]},
    )
    item = LibraryItem.objects.create(
        user=audio_user, article=art, tags=["research", "systems"]
    )
    for i in range(20):
        Highlight.objects.create(
            user=audio_user,
            library_item=item,
            article=art,
            start_locator_id=f"blk_v1_{i:04d}_1111aaaa",
            end_locator_id=f"blk_v1_{i:04d}_1111aaaa",
            start_offset=0,
            end_offset=10,
            quoted_text=f"Key insight number {i}",
            note_body=f"Note {i}",
            color=Highlight.Color.YELLOW,
        )

    with CaptureQueriesContext(connection) as q_search:
        page, next_cursor = list_notebook_entries(
            user=audio_user, q="insight", limit=5
        )
    assert len(page) == 5
    assert next_cursor is not None
    assert len(q_search) == 1
    assert "LIMIT" in q_search[0]["sql"].upper()
    assert "content_json" not in q_search[0]["sql"]

    with CaptureQueriesContext(connection) as q_tag:
        tag_page, tag_cursor = list_notebook_entries(
            user=audio_user, tag="Research", limit=4
        )
    assert len(tag_page) == 4
    assert tag_cursor is not None
    assert len(q_tag) == 1
    assert "LIMIT" in q_tag[0]["sql"].upper()
    assert "content_json" not in q_tag[0]["sql"]


@pytest.mark.django_db
def test_get_related_articles_scopes_library_lookup_to_candidate_ids_and_defers_content_json(
    audio_user,
):
    source = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://related.example.org/source",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="related.example.org",
        title="Source Article",
        authors=["Grace Hopper"],
        content_json={"blocks": [{"plain_text": "TOAST"}]},
    )
    cand = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://related.example.org/match",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="related.example.org",
        title="Matching Article",
        authors=["Grace Hopper"],
        content_json={"blocks": [{"plain_text": "TOAST"}]},
    )
    LibraryItem.objects.create(user=audio_user, article=cand)

    with CaptureQueriesContext(connection) as queries:
        results = get_related_articles(user=audio_user, article_id=source.id, limit=5)

    assert len(results) == 1
    assert results[0]["article_id"] == cand.id
    assert results[0]["in_user_library"] is True
    assert all("content_json" not in q["sql"] for q in queries)
    lib_queries = [q["sql"] for q in queries if "library_item" in q["sql"]]
    assert len(lib_queries) == 1
    assert "article_id" in lib_queries[0] and "IN" in lib_queries[0].upper()


@pytest.mark.django_db
def test_replace_audio_playback_queue_uses_bulk_create_and_defers_content_json(
    audio_client, audio_user
):
    items: list[LibraryItem] = []
    for i in range(12):
        art = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://example.org/audio-q-{i}",
            url_hash=uuid.uuid4().hex,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            source_domain="example.org",
            title=f"Audio Queue Article {i}",
            content_json={"blocks": [{"plain_text": "TOAST"}]},
        )
        items.append(LibraryItem.objects.create(user=audio_user, article=art))

    payload = {
        "items": [
            {
                "library_item_id": str(item.id),
                "audio_mode": "original",
                "language": "en",
                "voice_id": "voice_en_01",
                "queue_order": float(idx * 100),
            }
            for idx, item in enumerate(items)
        ]
    }
    with CaptureQueriesContext(connection) as queries:
        resp = audio_client.put(
            "/audio/queue",
            json=payload,
            headers={
                "Authorization": "Bearer tok-audio",
                "Idempotency-Key": "idem-audio-queue-bulk-01",
            },
        )
    assert resp.status_code == 200
    assert len(resp.json()["items"]) == 12
    assert all("content_json" not in q["sql"] for q in queries)
    insert_queries = [q for q in queries if "INSERT INTO" in q["sql"].upper()]
    assert len(insert_queries) == 1
