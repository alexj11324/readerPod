import base64
import hashlib
import json
import threading
import uuid
from datetime import UTC, datetime, timedelta
from unittest.mock import MagicMock

import pytest
from django.db import connection
from django.test import override_settings
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.extraction import markdown_content
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_MARKDOWN_V1,
    parse_markdown_to_canonical_document,
    sha256_text,
)
from apps.extraction.models import TranscriptDocument
from apps.library import import_processing
from apps.library.api import router as library_router
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import (
    ArticleContentRepository,
    ContentStore,
    article_content_repo,
    content_store,
)


@pytest.fixture(autouse=True)
def _clean_content_store():
    content_store.clear_memory()
    yield
    content_store.clear_memory()


@pytest.fixture
def perf_user(db):
    return UserProfile.objects.create(
        clerk_user_id="perf_lib_alice",
        email="perf_lib_alice@example.com",
    )


@pytest.fixture
def perf_client(monkeypatch, perf_user):
    def fake_auth(self, request, token: str):
        return perf_user if token == "tok-perf" else None

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_auth)
    api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"perf_lib_{uuid.uuid4().hex[:8]}")
    api.add_router("/library", library_router)
    return TestClient(api)


def _auth_headers(**extra: str) -> dict[str, str]:
    headers = {"Authorization": "Bearer tok-perf"}
    headers.update(extra)
    return headers


def test_parse_database_url_enables_conn_health_checks_for_postgres_only():
    from readerpod.settings import parse_database_url

    pg_cfg = parse_database_url(
        "postgresql://readerpod:secret@gcp-us-east4-1.pg.psdb.cloud:5432/postgres?sslmode=verify-full"
    )
    assert pg_cfg["CONN_MAX_AGE"] == 60
    assert pg_cfg["CONN_HEALTH_CHECKS"] is True

    sqlite_cfg = parse_database_url("sqlite:///tmp/readerpod-perf-check.sqlite3")
    assert sqlite_cfg["CONN_MAX_AGE"] == 0
    assert sqlite_cfg["CONN_HEALTH_CHECKS"] is False


def test_content_store_caches_boto3_client_with_explicit_botocore_config(monkeypatch):
    import boto3

    store = ContentStore()
    captured_calls: list[dict] = []
    fake_s3 = MagicMock()

    def fake_boto3_client(service_name, **kwargs):
        captured_calls.append({"service": service_name, **kwargs})
        return fake_s3

    monkeypatch.setattr(boto3, "client", fake_boto3_client)

    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://acct.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="r2-key",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="r2-secret",
        CLOUDFLARE_R2_BUCKET="readerpod-content",
    ):
        c1 = store._client()
        c2 = store._client()
        assert c1 is fake_s3
        assert c2 is fake_s3
        assert len(captured_calls) == 1
        cfg = captured_calls[0]["config"]
        assert cfg.connect_timeout == 5
        assert cfg.read_timeout == 30
        assert cfg.max_pool_connections == 32


@pytest.mark.django_db
def test_write_article_content_uses_r2_server_checksum_without_readback_downloads(monkeypatch):
    import boto3

    fake_s3 = MagicMock()
    put_calls: list[dict] = []

    def fake_put_object(**kwargs):
        put_calls.append(kwargs)
        return {}

    fake_s3.put_object.side_effect = fake_put_object
    fake_s3.get_object.side_effect = AssertionError("R2 write must not issue get_object readbacks")
    monkeypatch.setattr(boto3, "client", lambda *args, **kwargs: fake_s3)

    store = ContentStore()
    repo = ArticleContentRepository(store)
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/r2-checksum-article",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="R2 Checksum Test",
        detected_language="en",
    )

    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://acct.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="r2-key",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="r2-secret",
        CLOUDFLARE_R2_BUCKET="readerpod-content",
    ):
        repo.write_article_content(
            article,
            markdown_body="# Fast R2\n\nServer-side SHA-256 verification.",
            verify_readback=True,
            save_article=True,
        )

    assert fake_s3.get_object.call_count == 0
    md_puts = [c for c in put_calls if c["Key"].endswith(".md")]
    sc_puts = [c for c in put_calls if c["Key"].endswith(".sidecar.json")]
    assert len(md_puts) == 1
    assert len(sc_puts) == 1
    for call in (md_puts[0], sc_puts[0]):
        expected_b64 = base64.b64encode(hashlib.sha256(call["Body"]).digest()).decode("ascii")
        assert call["ChecksumSHA256"] == expected_b64


@pytest.mark.django_db
def test_write_article_content_local_memory_store_still_enforces_verify_readback():
    store = ContentStore()
    repo = ArticleContentRepository(store)
    orig_get_text = store.get_text

    def corrupted_get_text(key: str) -> str | None:
        if key.endswith(".md"):
            return "corrupted markdown bytes"
        return orig_get_text(key)

    store.get_text = corrupted_get_text  # type: ignore[method-assign]
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/local-readback-check",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Local Readback Check",
        detected_language="en",
    )

    with pytest.raises(OSError, match="SHA-256 read-back mismatch"):
        repo.write_article_content(
            article,
            markdown_body="# Integrity\n\nLocal store readback still validates.",
            verify_readback=True,
            save_article=False,
        )


def test_content_store_delete_prefix_batches_r2_delete_objects_in_chunks_of_1000(monkeypatch):
    import boto3

    keys = [f"private/u1/obj_{i:04d}.md" for i in range(1250)]
    fake_s3 = MagicMock()
    paginator = MagicMock()
    paginator.paginate.return_value = [{"Contents": [{"Key": k} for k in keys]}]
    fake_s3.get_paginator.return_value = paginator
    batch_sizes: list[int] = []

    def fake_delete_objects(**kwargs):
        batch_sizes.append(len(kwargs["Delete"]["Objects"]))
        return {"Deleted": kwargs["Delete"]["Objects"]}

    fake_s3.delete_objects.side_effect = fake_delete_objects
    fake_s3.delete_object.side_effect = AssertionError("delete_prefix must batch via delete_objects")
    monkeypatch.setattr(boto3, "client", lambda *args, **kwargs: fake_s3)

    store = ContentStore()
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://acct.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="r2-key",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="r2-secret",
        CLOUDFLARE_R2_BUCKET="readerpod-content",
    ):
        deleted = store.delete_prefix("private/u1/")

    assert deleted == 1250
    assert batch_sizes == [1000, 250]
    assert fake_s3.delete_object.call_count == 0


@pytest.mark.django_db
def test_read_article_content_parallelizes_r2_markdown_and_sidecar_fetches(monkeypatch):
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/parallel-r2-read",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Parallel R2 Read",
        detected_language="en",
        content_format=CONTENT_FORMAT_MARKDOWN_V1,
    )
    md_body = "# Parallel\n\nMarkdown and sidecar fetch concurrently."
    parsed = parse_markdown_to_canonical_document(md_body)
    article.r2_markdown_key = f"public-catalog/{article.id}/v1.md"
    article.r2_sidecar_key = f"public-catalog/{article.id}/v1.sidecar.json"
    article.content_sha256 = parsed["content_sha256"]
    article.save(update_fields=["r2_markdown_key", "r2_sidecar_key", "content_sha256"])

    barrier = threading.Barrier(2, timeout=2.0)
    store = ContentStore()
    repo = ArticleContentRepository(store)

    monkeypatch.setattr(store, "_r2_enabled", lambda: True)

    def concurrent_get_text(key: str) -> str | None:
        barrier.wait()
        assert key == article.r2_markdown_key
        return md_body

    def concurrent_get_json(key: str) -> dict | None:
        barrier.wait()
        assert key == article.r2_sidecar_key
        return parsed["sidecar"]

    monkeypatch.setattr(store, "get_text", concurrent_get_text)
    monkeypatch.setattr(store, "get_json", concurrent_get_json)

    result = repo.read_article_content(article)
    assert result is not None
    assert result["markdown_body"] == md_body
    assert len(result["blocks"]) == 2


@pytest.mark.django_db
def test_preextracted_import_and_reextract_parse_markdown_ast_only_once(
    perf_client, perf_user, monkeypatch
):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "ast-once-secret")
    md_body = "# Single Parse\n\nParse Markdown AST once per write."
    parsed_calls = 0
    real_parse = markdown_content.parse_markdown_to_canonical_document

    def counting_parse(*args, **kwargs):
        nonlocal parsed_calls
        parsed_calls += 1
        return real_parse(*args, **kwargs)

    monkeypatch.setattr(markdown_content, "parse_markdown_to_canonical_document", counting_parse)
    monkeypatch.setattr(
        "apps.library.storage.parse_markdown_to_canonical_document", counting_parse
    )
    monkeypatch.setattr(
        "apps.library.api.parse_markdown_to_canonical_document", counting_parse
    )

    resp = perf_client.post(
        "/library/imports",
        json={
            "url": "https://example.org/single-ast-parse",
            "saved_via": "manual",
            "preextracted_content": {
                "title": "Single Parse",
                "authors": ["Ada"],
                "detected_language": "en",
                "access_state": "public_full",
                "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                "markdown_body": md_body,
                "content_sha256": sha256_text(md_body),
            },
        },
        headers=_auth_headers(
            **{
                "Idempotency-Key": "idem-ast-once-0001",
                "X-Worker-Secret": "ast-once-secret",
            }
        ),
    )
    assert resp.status_code == 201
    assert parsed_calls == 1

    # Re-extract of an accepted edition must parse only the installed body.
    item_id = resp.json()["library_item"]["id"]
    parsed_calls = 0
    re_md = "# Single Parse v2\n\nUpdated edition parsed once during write."
    re_resp = perf_client.post(
        f"/library/items/{item_id}/reextract",
        json={
            "preextracted_content": {
                "title": "Single Parse v2",
                "authors": ["Ada"],
                "detected_language": "en",
                "access_state": "public_full",
                "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                "markdown_body": re_md,
                "content_sha256": sha256_text(re_md),
            }
        },
        headers=_auth_headers(
            **{
                "X-Worker-Secret": "ast-once-secret",
                "X-ReaderPod-Manual-Reextract": "1",
            }
        ),
    )
    assert re_resp.status_code == 200
    assert parsed_calls == 1
    assert re_resp.json()["content"]["content_version"] == 1
    assert re_resp.json()["content"]["markdown_body"].strip() == md_body

    # Preserve the original single-validation-parse performance property for a
    # genuinely unaccepted first capture, not an ordinary accepted overwrite.
    missing_url = "https://example.org/first-missing-ast-parse"
    missing = CanonicalArticle.objects.create(
        canonical_url=missing_url, url_hash=hashlib.sha256(missing_url.encode()).hexdigest(),
        source_domain="example.org", title="Missing capture", access_state=CanonicalArticle.AccessState.FETCH_FAILED,
    )
    missing_item = LibraryItem.objects.create(
        user=perf_user, article=missing, import_status=LibraryItem.ImportStatus.FAILED,
    )
    parsed_calls = 0
    repaired = perf_client.post(
        f"/library/items/{missing_item.id}/reextract",
        json={"preextracted_content": {
            "title": "First capture", "authors": ["Ada"], "detected_language": "en",
            "access_state": "public_full", "content_format": CONTENT_FORMAT_MARKDOWN_V1,
            "markdown_body": re_md, "content_sha256": sha256_text(re_md),
        }},
        headers=_auth_headers(**{"X-Worker-Secret": "ast-once-secret", "X-ReaderPod-Manual-Reextract": "1"}),
    )
    assert repaired.status_code == 200
    # One validation/write parse and one readback parse (formerly three).
    assert parsed_calls == 2
    assert repaired.json()["content"]["markdown_body"].strip() == re_md
    assert repaired.json()["content"]["content_version"] == 1
    assert hasattr(import_processing, "apply_preextracted_content")


@pytest.mark.django_db
def test_bulk_update_uses_queryset_update_and_bulk_update_and_defers_content_json(
    perf_client, perf_user
):
    items: list[LibraryItem] = []
    for i in range(15):
        art = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://example.org/bulk-perf-{i}",
            url_hash=uuid.uuid4().hex,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            source_domain="example.org",
            title=f"Bulk Article {i}",
            content_json={"blocks": [{"plain_text": "X" * 5000}]},
        )
        items.append(
            LibraryItem.objects.create(
                user=perf_user,
                article=art,
                state=LibraryItem.State.QUEUE,
                tags=["initial"],
            )
        )
    item_ids = [str(it.id) for it in items]

    with CaptureQueriesContext(connection) as archive_q:
        res = perf_client.post(
            "/library/items/bulk",
            json={"item_ids": item_ids, "action": "archive"},
            headers=_auth_headers(),
        )
    assert res.status_code == 200
    assert res.json()["updated_count"] == 15
    # Single UPDATE query instead of 15 per-item saves
    assert len(archive_q) <= 4
    assert all("content_json" not in q["sql"] for q in archive_q)

    with CaptureQueriesContext(connection) as queue_q:
        res = perf_client.post(
            "/library/items/bulk",
            json={"item_ids": item_ids, "action": "queue"},
            headers=_auth_headers(),
        )
    assert res.status_code == 200
    assert res.json()["updated_count"] == 15
    assert len(queue_q) <= 4

    with CaptureQueriesContext(connection) as add_tags_q:
        res = perf_client.post(
            "/library/items/bulk",
            json={"item_ids": item_ids, "action": "add_tags", "tags": ["Perf", "SQL"]},
            headers=_auth_headers(),
        )
    assert res.status_code == 200
    assert res.json()["updated_count"] == 15
    assert len(add_tags_q) <= 5
    assert all("content_json" not in q["sql"] for q in add_tags_q)
    assert set(LibraryItem.objects.get(id=items[0].id).tags) == {"initial", "perf", "sql"}

    with CaptureQueriesContext(connection) as rm_tags_q:
        res = perf_client.post(
            "/library/items/bulk",
            json={"item_ids": item_ids, "action": "remove_tags", "tags": ["perf"]},
            headers=_auth_headers(),
        )
    assert res.status_code == 200
    assert res.json()["updated_count"] == 15
    assert len(rm_tags_q) <= 5
    assert set(LibraryItem.objects.get(id=items[0].id).tags) == {"initial", "sql"}


@pytest.mark.django_db(transaction=True)
def test_private_delete_runs_r2_deletes_outside_transaction_atomic(
    perf_client, perf_user, monkeypatch
):
    atomic_states: list[bool] = []
    real_delete_objects = content_store.delete_objects

    def spy_delete_objects(keys):
        atomic_states.append(connection.in_atomic_block)
        return real_delete_objects(keys)

    monkeypatch.setattr(content_store, "delete_objects", spy_delete_objects)

    def make_private_item(slug: str) -> LibraryItem:
        art = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://private.example.org/{slug}",
            url_hash=uuid.uuid4().hex,
            visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
            owner_user=perf_user,
            source_domain="private.example.org",
            title=f"Private {slug}",
            access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
        )
        article_content_repo.write_article_content(
            art, markdown_body=f"# {slug}\n\nSecret private prose."
        )
        return LibraryItem.objects.create(
            user=perf_user,
            article=art,
            saved_via=LibraryItem.SavedVia.AUTHORIZED_WEB,
        )

    item_single = make_private_item("single-on-commit")
    res_single = perf_client.delete(
        f"/library/items/{item_single.id}", headers=_auth_headers()
    )
    assert res_single.status_code == 204
    assert atomic_states == [False]

    atomic_states.clear()
    item_bulk = make_private_item("bulk-on-commit")
    res_bulk = perf_client.post(
        "/library/items/bulk",
        json={"item_ids": [str(item_bulk.id)], "action": "delete"},
        headers=_auth_headers(),
    )
    assert res_bulk.status_code == 200
    assert atomic_states == [False]


@pytest.mark.django_db
def test_list_library_items_pushes_max_minutes_tag_and_q_into_sql_with_limit(
    perf_client, perf_user
):
    now = datetime.now(UTC)
    for i in range(25):
        art = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://example.org/list-pushdown-{i}",
            url_hash=uuid.uuid4().hex,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            source_domain="systems.example.org" if i % 2 == 0 else "other.example.org",
            title=f"Deep Systems Essay {i}" if i < 12 else f"Unrelated Note {i}",
            authors=["Ada Lovelace"] if i < 10 else ["Bob"],
            word_count=450 if i < 12 else 4500,  # 2 min vs 20 min
            published_at=now - timedelta(days=i),
            content_json={"blocks": [{"plain_text": "TOAST"}]},
        )
        LibraryItem.objects.create(
            user=perf_user,
            article=art,
            queue_order=float(i * 100),
            tags=["systems", "深度"] if i < 10 else ["misc"],
            note="must read" if i < 8 else "",
        )

    # 1) max_minutes filter runs purely in SQL with LIMIT
    with CaptureQueriesContext(connection) as q_min:
        r_min = perf_client.get(
            "/library/items?max_minutes=5&limit=4", headers=_auth_headers()
        )
    assert r_min.status_code == 200
    assert len(r_min.json()["items"]) == 4
    assert r_min.json()["next_cursor"] is not None
    assert any("LIMIT" in q["sql"].upper() for q in q_min)
    assert all("content_json" not in q["sql"] for q in q_min)

    # 2) tag filter (ASCII + CJK) pushes into SQL with LIMIT
    with CaptureQueriesContext(connection) as q_tag:
        r_tag = perf_client.get(
            "/library/items?tag=深度&limit=3", headers=_auth_headers()
        )
    assert r_tag.status_code == 200
    assert len(r_tag.json()["items"]) == 3
    assert r_tag.json()["next_cursor"] is not None
    assert any("LIMIT" in q["sql"].upper() for q in q_tag)
    assert all("content_json" not in q["sql"] for q in q_tag)

    # 3) q filter pushes into SQL with LIMIT and defers content_json
    with CaptureQueriesContext(connection) as q_search:
        r_search = perf_client.get(
            "/library/items?q=Ada&limit=3", headers=_auth_headers()
        )
    assert r_search.status_code == 200
    assert len(r_search.json()["items"]) == 3
    assert r_search.json()["next_cursor"] is not None
    assert any("LIMIT" in q["sql"].upper() for q in q_search)
    assert all("content_json" not in q["sql"] for q in q_search)


@pytest.mark.django_db
def test_get_article_content_defers_content_json_and_preserves_public_web_transcripts(
    perf_client, perf_user
):
    web_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/public-web-content-defer",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Public Web Essay",
        detected_language="en",
        duration_seconds=None,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        web_article,
        markdown_body="# Public Web Essay\n\nDeferred content_json on markdown read.",
    )
    web_item = LibraryItem.objects.create(user=perf_user, article=web_article)

    with CaptureQueriesContext(connection) as web_queries:
        res = perf_client.get(f"/library/items/{web_item.id}/content", headers=_auth_headers())
    assert res.status_code == 200
    assert res.json()["transcript"] is None
    assert all("content_json" not in q["sql"] for q in web_queries)

    # A public WEB article with duration_seconds=None that received a persisted TranscriptDocument
    # (e.g. via POST /v1/audio/transcribe) MUST still return its transcript accurately.
    web_segs = build_transcript_segments(
        [{"start_ms": 0, "end_ms": 2500, "speaker": "Author", "text": "Embedded web audio note."}]
    )
    web_trn_key = f"public-transcripts/{web_article.id}/v1.json"
    content_store.put_json(web_trn_key, {"segments": [s.to_dict() for s in web_segs]})
    TranscriptDocument.objects.create(
        article=web_article,
        audio_language="en",
        transcript_language="en",
        source_kind=TranscriptDocument.SourceKind.STT,
        r2_transcript_key=web_trn_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    with CaptureQueriesContext(connection) as web_trn_queries:
        res_with_trn = perf_client.get(
            f"/library/items/{web_item.id}/content", headers=_auth_headers()
        )
    assert res_with_trn.status_code == 200
    assert res_with_trn.json()["transcript"] is not None
    assert res_with_trn.json()["transcript"]["segments"][0]["text"] == "Embedded web audio note."
    assert all("content_json" not in q["sql"] for q in web_trn_queries)

    # Podcast articles also query and return TranscriptDocument
    pod_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.PODCAST,
        canonical_url="https://podcast.example.org/ep-1",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="podcast.example.org",
        title="Podcast Ep 1",
        detected_language="en",
        duration_seconds=1200,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    blocks = build_content_blocks([{"block_type": "paragraph", "plain_text": "Show notes."}])
    article_content_repo.write_article_content(
        pod_article, blocks=[b.to_dict() for b in blocks]
    )
    segs = build_transcript_segments(
        [{"start_ms": 0, "end_ms": 2000, "speaker": "Host", "text": "Hello listeners."}]
    )
    trn_key = f"public-transcripts/{pod_article.id}/v1.json"
    content_store.put_json(trn_key, {"segments": [s.to_dict() for s in segs]})
    TranscriptDocument.objects.create(
        article=pod_article,
        audio_language="en",
        transcript_language="en",
        source_kind=TranscriptDocument.SourceKind.RSS_TRANSCRIPT,
        r2_transcript_key=trn_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    pod_item = LibraryItem.objects.create(user=perf_user, article=pod_article)

    pod_res = perf_client.get(f"/library/items/{pod_item.id}/content", headers=_auth_headers())
    assert pod_res.status_code == 200
    assert pod_res.json()["transcript"] is not None
    assert pod_res.json()["transcript"]["segments"][0]["text"] == "Hello listeners."
    assert json.loads(json.dumps(pod_res.json()))["article_id"] == str(pod_article.id)
