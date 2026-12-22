import io
import json
import zipfile
from datetime import UTC, datetime, timedelta
from urllib.parse import unquote, urlsplit
from uuid import uuid4

import httpx
import pytest
from django.db import connection, transaction
from django.test import Client
from django.test.utils import CaptureQueriesContext

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.models import ImportJob, TranscriptDocument
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, build_r2_content_key, content_store
from apps.sync.models import Note, ReadingHistoryEvent
from apps.sync.service import create_and_build_export, export_archive_store


@pytest.fixture(autouse=True)
def _clean_memory_store():
    content_store.clear_memory()
    yield
    content_store.clear_memory()


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="user_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="user_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def auth_client(monkeypatch, users):
    token_map = {
        "tok-alice": users["alice"],
        "tok-bob": users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    return Client()


def _headers(token: str, **extra: str) -> dict[str, str]:
    base = {"HTTP_AUTHORIZATION": f"Bearer {token}"}
    for k, v in extra.items():
        base[k] = v
    return base


@pytest.mark.django_db
def test_health_is_public_and_library_requires_auth(auth_client):
    health = auth_client.get("/v1/health")
    assert health.status_code == 200
    assert health.json()["status"] == "ok"

    unauth = auth_client.get("/v1/library/items")
    assert unauth.status_code == 401

    schema = auth_client.get("/v1/openapi.json")
    assert schema.status_code == 200
    paths = schema.json()["paths"]
    for expected in (
        "/v1/library/imports",
        "/v1/library/imports/{job_id}",
        "/v1/library/items",
        "/v1/library/items/bulk",
        "/v1/library/items/{item_id}",
        "/v1/library/items/{item_id}/content",
        "/v1/feeds/subscriptions",
        "/v1/feeds/subscriptions/{subscription_id}",
    ):
        assert expected in paths


@pytest.mark.django_db
def test_import_idempotency_and_duplicate_save_preserves_metadata(auth_client, users):
    # Missing Idempotency-Key -> 400
    resp_missing = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": "https://paulgraham.com/read.html", "saved_via": "manual"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp_missing.status_code == 400

    # First import -> 201
    resp1 = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {
                "url": "https://paulgraham.com/read.html?utm_source=x&fbclid=abc",
                "saved_via": "manual",
                "tags": ["Essays", "Reading", "essays"],
                "note": "Read on weekend",
            }
        ),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-key-0001"),
    )
    assert resp1.status_code == 201
    body1 = resp1.json()
    assert body1["deduplicated"] is False
    assert body1["import_job_id"] is not None
    item_id = body1["library_item"]["id"]
    job_id = body1["import_job_id"]
    assert body1["library_item"]["state"] == "queue"
    assert body1["library_item"]["tags"] == ["essays", "reading"]
    assert body1["library_item"]["note"] == "Read on weekend"
    assert body1["library_item"]["article"]["canonical_url"] == "https://paulgraham.com/read.html"
    assert body1["library_item"]["article"]["source_type"] == "web"

    # Poll import job status -> 200
    job_resp = auth_client.get(f"/v1/library/imports/{job_id}", **_headers("tok-alice"))
    assert job_resp.status_code == 200
    assert job_resp.json()["status"] == "queued"
    assert job_resp.json()["source_type"] == "web"

    # Retry with same Idempotency-Key -> 200 deduplicated
    resp_retry = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": "https://paulgraham.com/read.html", "saved_via": "manual"}),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-key-0001"),
    )
    assert resp_retry.status_code == 200
    assert resp_retry.json()["deduplicated"] is True
    assert resp_retry.json()["import_job_id"] == job_id
    assert resp_retry.json()["library_item"]["id"] == item_id

    # Update progress, favorite, pin, and archive state
    patch_resp = auth_client.patch(
        f"/v1/library/items/{item_id}",
        data=json.dumps(
            {
                "is_pinned": True,
                "is_favorite": True,
                "progress_locator_id": "blk_v1_0002_deadbeef",
                "progress_ratio": 0.45,
            }
        ),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert patch_resp.status_code == 200

    # Save duplicate URL with a DIFFERENT Idempotency-Key -> 200, preserves tags/note/progress
    resp_dup = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {
                "url": "https://paulgraham.com/read.html?ref=hn",
                "saved_via": "share_extension",
                "tags": ["overwrite-attempt"],
                "note": "should not overwrite",
            }
        ),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-key-0002"),
    )
    assert resp_dup.status_code == 200
    dup_item = resp_dup.json()["library_item"]
    assert resp_dup.json()["deduplicated"] is True
    assert dup_item["id"] == item_id
    assert dup_item["tags"] == ["essays", "reading"]
    assert dup_item["note"] == "Read on weekend"
    assert dup_item["is_pinned"] is True
    assert dup_item["is_favorite"] is True
    assert dup_item["progress_locator_id"] == "blk_v1_0002_deadbeef"
    assert dup_item["progress_ratio"] == pytest.approx(0.45)
    assert LibraryItem.objects.filter(user=users["alice"]).count() == 1


@pytest.mark.django_db
@pytest.mark.parametrize(
    "bad_url",
    [
        "file:///etc/passwd",
        "http://127.0.0.1:8000/admin",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.1/internal",
        "http://localhost/secret",
    ],
)
def test_import_blocks_ssrf_urls(auth_client, bad_url):
    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": bad_url, "saved_via": "manual"}),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-ssrf-0001"),
    )
    assert resp.status_code == 400
    assert resp.json()["code"] == "invalid_url"


@pytest.mark.django_db
@pytest.mark.parametrize(
    ("url", "expected_type"),
    [
        ("https://x.com/karpathy/status/123456", "x_post"),
        ("https://x.com/i/articles/987654", "x_article"),
        ("https://mp.weixin.qq.com/s/abcdef12345", "wechat"),
        ("https://www.youtube.com/watch?v=4leZ1Ca4f0g", "youtube"),
        ("https://open.spotify.com/episode/abc123", "podcast"),
    ],
)
def test_import_detects_source_types(auth_client, url, expected_type):
    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": url, "saved_via": "share_extension"}),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY=f"idem-src-{expected_type}-01"),
    )
    assert resp.status_code == 201
    assert resp.json()["library_item"]["article"]["source_type"] == expected_type


@pytest.mark.django_db
def test_list_items_filters_sort_search_and_cursor_pagination(auth_client, users):
    alice = users["alice"]
    now = datetime(2026, 12, 7, 12, 0, tzinfo=UTC)

    a1 = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url="https://example.com/short",
        url_hash="h1" * 32,
        source_domain="example.com",
        title="Short Swift Guide",
        authors=[{"name": "Jane Doe"}],
        published_at=now - timedelta(days=5),
        word_count=450,  # ~2 min
    )
    a2 = CanonicalArticle.objects.create(
        source_type="youtube",
        canonical_url="https://www.youtube.com/watch?v=abc",
        url_hash="h2" * 32,
        source_domain="www.youtube.com",
        title="Deep Django Talk",
        authors=["John Smith"],
        published_at=now - timedelta(days=1),
        word_count=0,
        duration_seconds=1800,  # 30 min
    )
    a3 = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url="https://example.com/medium",
        url_hash="h3" * 32,
        source_domain="example.com",
        title="Medium Rust Essay",
        authors=[{"name": "Alice Writer"}],
        published_at=now - timedelta(days=2),
        word_count=1100,  # ~4.9 min
    )

    i1 = LibraryItem.objects.create(
        user=alice,
        article=a1,
        state="queue",
        queue_order=30.0,
        is_pinned=False,
        is_favorite=True,
        tags=["swift", "ios"],
        note="great reference",
        progress_ratio=0.0,
    )
    i2 = LibraryItem.objects.create(
        user=alice,
        article=a2,
        state="queue",
        queue_order=10.0,
        is_pinned=True,
        is_favorite=False,
        tags=["python", "django"],
        progress_ratio=0.5,
    )
    i3 = LibraryItem.objects.create(
        user=alice,
        article=a3,
        state="archive",
        queue_order=20.0,
        is_pinned=False,
        is_favorite=False,
        tags=["rust"],
        progress_ratio=1.0,
    )

    # Manual sort: pinned first (i2), then queue_order asc (i3, i1)
    r_manual = auth_client.get("/v1/library/items?sort=manual", **_headers("tok-alice"))
    assert r_manual.status_code == 200
    assert [x["id"] for x in r_manual.json()["items"]] == [str(i2.id), str(i3.id), str(i1.id)]

    # Filter by state=queue & max_minutes=5 -> only i1 (2 min)
    r_short = auth_client.get(
        "/v1/library/items?state=queue&max_minutes=5", **_headers("tok-alice")
    )
    assert [x["id"] for x in r_short.json()["items"]] == [str(i1.id)]

    # Filter by source_type=youtube & read_status=in_progress -> i2
    r_yt = auth_client.get(
        "/v1/library/items?source_type=youtube&read_status=in_progress", **_headers("tok-alice")
    )
    assert [x["id"] for x in r_yt.json()["items"]] == [str(i2.id)]

    # Filter by favorite=true & tag=swift -> i1
    r_fav = auth_client.get(
        "/v1/library/items?favorite=true&tag=SWIFT", **_headers("tok-alice")
    )
    assert [x["id"] for x in r_fav.json()["items"]] == [str(i1.id)]

    # Filter by read_status=read -> i3
    r_read = auth_client.get("/v1/library/items?read_status=read", **_headers("tok-alice"))
    assert [x["id"] for x in r_read.json()["items"]] == [str(i3.id)]

    # Search q across author / title / tags / note
    r_search = auth_client.get("/v1/library/items?q=jane+doe", **_headers("tok-alice"))
    assert [x["id"] for x in r_search.json()["items"]] == [str(i1.id)]
    assert r_search.json()["items"][0]["article"]["authors"] == ["Jane Doe"]

    # Sort by length (pinned first: i2, then i1 (2m), then i3 (4.9m))
    r_len = auth_client.get("/v1/library/items?sort=length", **_headers("tok-alice"))
    assert [x["id"] for x in r_len.json()["items"]] == [str(i2.id), str(i1.id), str(i3.id)]

    # Sort by publish_date (pinned first: i2, then i3 (2d ago), then i1 (5d ago))
    r_pub = auth_client.get("/v1/library/items?sort=publish_date", **_headers("tok-alice"))
    assert [x["id"] for x in r_pub.json()["items"]] == [str(i2.id), str(i3.id), str(i1.id)]

    # Cursor pagination with limit=2
    page1 = auth_client.get("/v1/library/items?sort=manual&limit=2", **_headers("tok-alice"))
    assert page1.status_code == 200
    p1_data = page1.json()
    assert len(p1_data["items"]) == 2
    assert p1_data["next_cursor"] is not None

    page2 = auth_client.get(
        f"/v1/library/items?sort=manual&limit=2&cursor={p1_data['next_cursor']}",
        **_headers("tok-alice"),
    )
    assert page2.status_code == 200
    p2_data = page2.json()
    assert len(p2_data["items"]) == 1
    assert p2_data["next_cursor"] is None

    # Invalid cursor -> 400
    bad_cursor = auth_client.get("/v1/library/items?cursor=not-valid-b64!!!", **_headers("tok-alice"))
    assert bad_cursor.status_code == 400


@pytest.mark.django_db
def test_patch_bulk_and_delete_actions(auth_client, users):
    alice = users["alice"]
    items = []
    for idx in range(3):
        art = CanonicalArticle.objects.create(
            source_type="web",
            canonical_url=f"https://example.com/p/{idx}",
            url_hash=f"{idx}" * 64,
            source_domain="example.com",
            title=f"Post {idx}",
        )
        items.append(LibraryItem.objects.create(user=alice, article=art, state="inbox"))

    # Patch single item inbox -> queue -> archive -> queue
    r_q = auth_client.patch(
        f"/v1/library/items/{items[0].id}",
        data=json.dumps({"state": "queue", "queue_order": 5.5, "note": "priority"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_q.status_code == 200
    assert r_q.json()["state"] == "queue"
    assert r_q.json()["queue_order"] == pytest.approx(5.5)

    # Bulk add_tags
    r_add = auth_client.post(
        "/v1/library/items/bulk",
        data=json.dumps(
            {
                "item_ids": [str(items[0].id), str(items[1].id)],
                "action": "add_tags",
                "tags": ["AI", "Reading"],
            }
        ),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_add.status_code == 200
    assert r_add.json()["updated_count"] == 2
    items[0].refresh_from_db()
    assert items[0].tags == ["ai", "reading"]

    # Bulk remove_tags
    r_rem = auth_client.post(
        "/v1/library/items/bulk",
        data=json.dumps(
            {
                "item_ids": [str(items[0].id)],
                "action": "remove_tags",
                "tags": ["ai"],
            }
        ),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_rem.status_code == 200
    items[0].refresh_from_db()
    assert items[0].tags == ["reading"]

    # Bulk archive
    r_arch = auth_client.post(
        "/v1/library/items/bulk",
        data=json.dumps(
            {
                "item_ids": [str(items[0].id), str(items[1].id)],
                "action": "archive",
            }
        ),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_arch.status_code == 200
    items[0].refresh_from_db()
    assert items[0].state == "archive"
    assert items[0].archived_at is not None

    # Bulk delete
    r_del = auth_client.post(
        "/v1/library/items/bulk",
        data=json.dumps({"item_ids": [str(items[1].id), str(items[2].id)], "action": "delete"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_del.status_code == 200
    assert r_del.json()["updated_count"] == 2
    assert LibraryItem.objects.filter(user=alice).count() == 1

    # Single delete
    r_single_del = auth_client.delete(f"/v1/library/items/{items[0].id}", **_headers("tok-alice"))
    assert r_single_del.status_code == 204
    assert LibraryItem.objects.filter(user=alice).count() == 0


@pytest.mark.django_db(transaction=True)
def test_zone_a_b_c_tenant_isolation_and_content_endpoint(auth_client, users):
    alice = users["alice"]
    bob = users["bob"]

    # Alice imports a Zone C authorized_web private article
    imp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {"url": "https://private.substack.com/p/members-only", "saved_via": "authorized_web"}
        ),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-private-0001"),
    )
    assert imp.status_code == 201
    alice_item_id = imp.json()["library_item"]["id"]
    alice_job_id = imp.json()["import_job_id"]
    article_id = imp.json()["library_item"]["article_id"]

    article = CanonicalArticle.objects.get(id=article_id)
    assert article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
    assert article.owner_user_id == alice.id

    # Store Zone C content blocks + transcript in R2 memory store
    blocks = build_content_blocks(
        [
            {"block_type": "heading", "level": 1, "plain_text": "Private Report"},
            {"block_type": "paragraph", "plain_text": "Confidential subscriber analysis."},
        ]
    )
    r2_key = build_r2_content_key(
        article_id=article.id,
        content_version=1,
        visibility_zone="private",
        owner_user_id=alice.id,
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])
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

    segs = build_transcript_segments(
        [{"start_ms": 0, "end_ms": 3500, "speaker": "Host", "text": "Welcome subscribers."}]
    )
    trn_key = f"private/{alice.id}/{article.id}/transcript_v1.json"
    TranscriptDocument.objects.create(
        article=article,
        audio_language="en",
        transcript_language="en",
        source_kind=TranscriptDocument.SourceKind.AUTHORIZED_PROVIDER,
        is_translated_track=False,
        r2_transcript_key=trn_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
    )
    content_store.put_json(trn_key, {"segments": [s.to_dict() for s in segs]})

    # Alice can read her Zone C content + transcript
    alice_content = auth_client.get(
        f"/v1/library/items/{alice_item_id}/content", **_headers("tok-alice")
    )
    assert alice_content.status_code == 200
    c_body = alice_content.json()
    assert c_body["schema_version"] == 1
    assert len(c_body["blocks"]) == 2
    assert c_body["blocks"][0]["locator_id"] == blocks[0].locator_id
    assert c_body["transcript"]["source_kind"] == "authorized_provider"
    assert c_body["transcript"]["segments"][0]["locator_id"] == segs[0].locator_id

    # Zone B isolation: Bob cannot see Alice's list, job, patch, delete, bulk, or content
    assert auth_client.get("/v1/library/items", **_headers("tok-bob")).json()["items"] == []
    assert auth_client.get(f"/v1/library/imports/{alice_job_id}", **_headers("tok-bob")).status_code == 404
    assert (
        auth_client.patch(
            f"/v1/library/items/{alice_item_id}",
            data=json.dumps({"is_favorite": True}),
            content_type="application/json",
            **_headers("tok-bob"),
        ).status_code
        == 404
    )
    assert auth_client.delete(f"/v1/library/items/{alice_item_id}", **_headers("tok-bob")).status_code == 404
    assert auth_client.get(f"/v1/library/items/{alice_item_id}/content", **_headers("tok-bob")).status_code == 404

    bob_bulk = auth_client.post(
        "/v1/library/items/bulk",
        data=json.dumps({"item_ids": [alice_item_id], "action": "delete"}),
        content_type="application/json",
        **_headers("tok-bob"),
    )
    assert bob_bulk.status_code == 200
    assert bob_bulk.json()["updated_count"] == 0

    # Defense-in-depth Zone C isolation: even if a corrupt LibraryItem pointed Bob to Alice's Zone C article,
    # assert_can_read_article MUST block Bob from reading it!
    corrupt_bob_item = LibraryItem.objects.create(user=bob, article=article, state="queue")
    bob_content = auth_client.get(
        f"/v1/library/items/{corrupt_bob_item.id}/content", **_headers("tok-bob")
    )
    assert bob_content.status_code == 404
    corrupt_bob_item.delete()

    # Deleting Alice's last reference to Zone C private article cleans up R2 object + private article
    assert auth_client.delete(f"/v1/library/items/{alice_item_id}", **_headers("tok-alice")).status_code == 204
    assert not CanonicalArticle.objects.filter(id=article.id).exists()
    assert content_store.get_json(r2_key) is None
    assert content_store.get_json(trn_key) is None
    assert ImportJob.objects.filter(id=alice_job_id, user=alice).exists()


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("route", ["single", "bulk", "sync"])
def test_private_delete_cleans_only_owned_editions_after_commit(auth_client, users, route):
    from apps.extended.service import import_from_browser_extension

    owner = users["alice"]
    url, digest = canonicalize_url("https://example.org/editions")
    item, _ = import_from_browser_extension(
        user=owner, url=url, capture_mode="authorized_dom", page_title="Headline",
        dom_html="<p>Owner edition 1.</p>", tags=[], note="", idempotency_key="edition-1",
    )
    # Preserve coverage for historical objects with several editions, independently
    # of the ordinary import path, which cannot replace a successful save.
    item.article.content_version = 2
    item.article.save(update_fields=["content_version"])
    article_content_repo.write_article_content(item.article, markdown_body="Owner edition 2.")
    article_id = item.article_id
    prefix = f"private/{owner.pk}/{article_id}/"
    editions = {f"{prefix}v{v}.{suffix}" for v in (1, 2) for suffix in ("md", "sidecar.json", "json")}
    assert set(content_store.list_prefix(prefix)) == editions
    # Partial writes from a previous failed publication need not be reflected in the database.
    for leaf in ("v3.json", "v999.md", "v999.sidecar.json"):
        content_store.put_text(prefix + leaf, "Unpublished")
        editions.add(prefix + leaf)
    keep = {f"{prefix}v1.audit": "unrelated"}
    content_store.put_text(f"{prefix}v1.audit", "unrelated")
    for peer in (None, users["bob"]):
        sibling = CanonicalArticle.objects.create(
            canonical_url=url, url_hash=digest, source_domain="example.org", owner_user=peer,
            visibility_zone="private" if peer else "public", title="Independent save",
        )
        LibraryItem.objects.create(user=peer or owner, article=sibling)
        article_content_repo.write_article_content(sibling, markdown_body="Sibling content.")
        keep[sibling.r2_markdown_key] = "Sibling content."
    # A stale pointer must not authorize deletion of the other owner's object.
    CanonicalArticle.objects.filter(pk=article_id).update(r2_markdown_key=sibling.r2_markdown_key)
    headers = _headers("tok-alice")

    def remove():
        if route == "sync":
            return auth_client.post(
                "/v1/sync/push", data={
                    "device_id": "owner-device", "platform": "ios", "app_version": "test",
                    "mutations": [{"mutation_id": str(uuid4()), "entity_type": "library_item",
                                   "operation": "delete", "entity_id": str(item.pk),
                                   "client_ts": datetime.now(UTC).isoformat(), "payload": {}}],
                }, content_type="application/json", **headers,
            )
        if route == "bulk":
            return auth_client.post(
                "/v1/library/items/bulk", data={"item_ids": [str(item.pk)], "action": "delete"},
                content_type="application/json", **headers,
            )
        return auth_client.delete(f"/v1/library/items/{item.pk}", **headers)

    with transaction.atomic():
        assert remove().status_code == (204 if route == "single" else 200)
        transaction.set_rollback(True)
    assert LibraryItem.objects.filter(pk=item.pk).exists()
    assert all(content_store.get_text(key) is not None for key in editions)
    assert remove().status_code == (204 if route == "single" else 200)
    assert not CanonicalArticle.objects.filter(pk=article_id).exists()
    assert all(content_store.get_text(key) is None for key in editions)
    assert all(content_store.get_text(key) == text for key, text in keep.items())


@pytest.mark.django_db(transaction=True)
def test_concurrent_private_delete_never_repeats_storage_cleanup(auth_client, users, monkeypatch):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connections

    from apps.extended.service import import_from_browser_extension
    from apps.library import api

    if connection.vendor != "postgresql":
        pytest.skip("Row-lock serialization requires PostgreSQL.")
    item, _ = import_from_browser_extension(
        user=users["alice"], url="https://example.org/delete", capture_mode="authorized_dom",
        page_title="Private", dom_html="<p>Only me.</p>", tags=[], note="", idempotency_key="private-delete",
    )
    ready = Barrier(2, timeout=15)
    original = api.delete_item_and_orphan_private_article
    deleted = []
    delete_object = content_store.delete_object

    def simultaneous(item, user):
        ready.wait()
        original(item, user)

    def tracked(key):
        deleted.append(key)
        delete_object(key)

    def remove(_):
        try:
            return Client().delete(f"/v1/library/items/{item.pk}", **_headers("tok-alice")).status_code
        finally:
            connections.close_all()

    monkeypatch.setattr(api, "delete_item_and_orphan_private_article", simultaneous)
    monkeypatch.setattr(content_store, "delete_object", tracked)
    with ThreadPoolExecutor(max_workers=2) as pool:
        assert sorted(pool.map(remove, range(2))) in ([204, 204], [204, 404])
    assert len(deleted) == len(set(deleted)) == 3
    assert not content_store.list_prefix(f"private/{item.user_id}/")


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("outcome", ["success", "partial_error", "retained"])
def test_private_delete_streams_scoped_r2_batches_and_verifies_cleanup(users, monkeypatch, outcome):
    owner = users["alice"]
    article = CanonicalArticle.objects.create(
        title="Private", canonical_url="https://example.org/batches", url_hash="batches",
        source_domain="example.org", visibility_zone="private", owner_user=owner,
    )
    prefix = f"private/{owner.pk}/{article.pk}/v"
    keep = {prefix + "1.audit", prefix + "1.md.bak", f"private/{users['bob'].pk}/{article.pk}/v1.md"}
    objects = keep | {f"{prefix}{n}.md" for n in range(1, 1004)}
    batches = []

    class Objects:
        def get_paginator(self, operation):
            assert operation == "list_objects_v2"
            return self

        def paginate(self, *, Bucket, Prefix):
            assert Prefix == prefix
            keys = sorted(objects)
            for i in range(0, len(keys), 500):
                yield {"Contents": [{"Key": key} for key in keys[i:i + 500]]}

        def delete_object(self, *, Bucket, Key):
            objects.discard(Key)

        def delete_objects(self, *, Bucket, Delete):
            keys = {entry["Key"] for entry in Delete["Objects"]}
            assert not keys.intersection(keep)
            batches.append(len(keys))
            if outcome == "partial_error":
                return {"Errors": [{"Code": "InternalError"}]}
            if outcome != "retained":
                objects.difference_update(keys)
            return {}

    monkeypatch.setattr(content_store, "_r2_enabled", lambda: True)
    monkeypatch.setattr(content_store, "_client", Objects)
    if outcome == "success":
        assert article_content_repo.delete_article_objects(article) == 1003
        assert objects == keep and batches == [1000, 3]
    else:
        with pytest.raises(OSError):
            article_content_repo.delete_article_objects(article)
        assert batches == [1000, 3]


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("route", ["single", "bulk", "sync"])
def test_private_delete_attempts_all_objects_before_reporting_failure(auth_client, users, monkeypatch, route):
    from apps.extended.service import import_from_browser_extension

    owner = users["alice"]
    items = [
        import_from_browser_extension(
            user=owner, url=f"https://example.org/batch-{n}", capture_mode="authorized_dom",
            page_title="Private", dom_html="<p>Private body.</p>", tags=[], note="", idempotency_key=f"capture-{n}",
        )[0]
        for n in range(1 if route == "single" else 3)
    ]
    ids = [str(item.pk) for item in items]
    prefix = f"private/{owner.pk}/"
    expected = set(content_store.list_prefix(prefix))
    assert len(expected) == 3 * len(items)
    attempted = []
    delete = content_store.delete_object

    def transient(key):
        attempted.append(key)
        if len(attempted) == 1:
            raise OSError("One key could not be deleted")
        delete(key)

    monkeypatch.setattr(content_store, "delete_object", transient)
    headers = _headers("tok-alice")
    with pytest.raises(OSError, match="One key could not be deleted"):
        if route == "single":
            auth_client.delete(f"/v1/library/items/{ids[0]}", **headers)
        elif route == "bulk":
            auth_client.post(
                "/v1/library/items/bulk", data={"item_ids": ids, "action": "delete"},
                content_type="application/json", **headers,
            )
        else:
            auth_client.post(
                "/v1/sync/push", data={
                    "device_id": "owner-device", "platform": "ios", "app_version": "test",
                    "mutations": [
                        {"mutation_id": str(uuid4()), "entity_type": "library_item", "operation": "delete",
                         "entity_id": item_id, "client_ts": datetime.now(UTC).isoformat(), "payload": {}}
                        for item_id in ids
                    ],
                }, content_type="application/json", **headers,
            )
    assert not LibraryItem.objects.filter(pk__in=ids).exists()
    assert set(attempted) == expected
    assert content_store.list_prefix(prefix) == [attempted[0]]


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("route", ["single", "bulk", "sync"])
@pytest.mark.parametrize("leftover", ["markdown", "transcript", "translation"])
def test_private_delete_replay_finishes_only_the_original_owners_interrupted_purge(
    auth_client, users, monkeypatch, tmp_path, route, leftover,
):
    from apps.extended.service import import_from_browser_extension
    from apps.translation.models import TranslationArtifact

    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path))
    owner = users["alice"]

    def capture(user, key):
        return import_from_browser_extension(
            user=user, url="https://example.org/retired", capture_mode="authorized_dom",
            page_title="Private", dom_html=f"<p>Body of {key}.</p>", tags=[], note="", idempotency_key=key,
        )[0]

    item = capture(owner, "private-original")
    old = item.article
    transcript = f"private/{owner.pk}/{old.pk}/transcript_v1.json"
    translation = f"private/{owner.pk}/translations/{old.pk}/v1/zh-Hans/v1.json"
    TranscriptDocument.objects.create(
        article=old, source_kind="stt", r2_transcript_key=transcript, visibility_zone="private", owner_user=owner,
    )
    TranslationArtifact.objects.create(
        article=old, source_lang="en", target_lang="zh-Hans", r2_translation_key=translation,
        visibility_zone="private", owner_user=owner,
    )
    content_store.put_json(transcript, {"segments": []})
    content_store.put_json(translation, {"blocks": []})
    key = {"markdown": old.r2_markdown_key, "transcript": transcript, "translation": translation}[leftover]
    original_body = content_store.get_text(key)
    assert original_body is not None
    unowned = capture(users["bob"], "independent-same-url")
    mutation = {"mutation_id": str(uuid4()), "entity_type": "library_item", "operation": "delete",
                "entity_id": str(item.pk), "client_ts": datetime.now(UTC).isoformat(),
                "payload": {"article_id": str(unowned.article_id), "read_action": "unread",
                            "_retired_private_artifacts": [unowned.article.r2_markdown_key]}}

    def remove(token="tok-alice"):
        headers = _headers(token)
        if route == "sync":
            return auth_client.post(
                "/v1/sync/push", data={"device_id": "owner-device", "platform": "ios", "app_version": "test",
                                       "mutations": [mutation]}, content_type="application/json", **headers,
            )
        if route == "bulk":
            return auth_client.post(
                "/v1/library/items/bulk", data={"item_ids": [str(item.pk)], "action": "delete"},
                content_type="application/json", **headers,
            )
        return auth_client.delete(f"/v1/library/items/{item.pk}", **headers)

    delete = content_store.delete_object

    def transient(candidate):
        if candidate == key:
            raise OSError("Temporary deletion error")
        delete(candidate)

    with monkeypatch.context() as outage, pytest.raises(OSError, match="Temporary deletion error"):
        outage.setattr(content_store, "delete_object", transient)
        remove()
    assert not LibraryItem.objects.filter(pk=item.pk).exists()
    assert not CanonicalArticle.objects.filter(pk=old.pk).exists()
    assert content_store.get_text(key) == original_body
    fresh = capture(owner, "new-same-url")
    remove("tok-bob")
    assert content_store.get_text(key) == original_body
    mutation["payload"]["article_id"] = str(fresh.article_id)
    mutation["payload"]["_retired_private_artifacts"] = [fresh.article.r2_markdown_key]
    with transaction.atomic():
        remove()
        transaction.set_rollback(True)
    assert content_store.get_text(key) == original_body
    retried = remove()
    assert retried.status_code == (204 if route == "single" else 200)
    assert content_store.get_text(key) is None
    if route == "sync":
        assert retried.json()["results"][0]["status"] == "duplicate_ignored"
        assert "_retired_private_artifacts" not in retried.content.decode()
        assert "private/" not in retried.content.decode()
    delta = auth_client.get("/v1/sync/pull", {"cursor": 0, "device_id": "other-device"}, **_headers("tok-alice"))
    assert delta.status_code == 200
    changes = delta.json()["changes"]
    delete_changes = [c for c in changes if c["operation"] == "delete"]
    assert len(delete_changes) == 1
    assert delete_changes[0]["payload"]["article_id"] == str(old.pk)
    assert [c["payload"]["article_id"] for c in changes if c["operation"] == "upsert"] == [
        str(old.pk),
        str(fresh.article_id),
    ]
    assert "_retired_private_artifacts" not in delta.content.decode() and "private/" not in delta.content.decode()
    assert content_store.get_text(fresh.article.r2_markdown_key) == "Body of new-same-url."
    assert content_store.get_text(unowned.article.r2_markdown_key) == "Body of independent-same-url."


@pytest.mark.django_db(transaction=True)
def test_private_delete_surfaces_storage_failure_after_database_commit(auth_client, users, monkeypatch):
    article = CanonicalArticle.objects.create(
        title="Private", canonical_url="https://example.org/owner", url_hash="owner",
        source_domain="example.org", visibility_zone="private", owner_user=users["alice"],
    )
    item = LibraryItem.objects.create(user=users["alice"], article=article)
    article_content_repo.write_article_content(article, markdown_body="Private document.")

    def fail(key):
        raise OSError("Storage unavailable")

    monkeypatch.setattr(content_store, "delete_object", fail)
    with pytest.raises(OSError, match="Storage unavailable"):
        auth_client.delete(f"/v1/library/items/{item.pk}", **_headers("tok-alice"))
    assert not LibraryItem.objects.filter(pk=item.pk).exists()


@pytest.mark.django_db
@pytest.mark.parametrize("wrong_url", [False, True])
def test_replay_cannot_rebind_a_key_to_another_url_or_owner(auth_client, users, wrong_url):
    url, digest = canonicalize_url("https://example.org/receipt")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=digest, source_domain="example.org", title="Private",
        visibility_zone="private", owner_user=users["alice" if wrong_url else "bob"],
    )
    LibraryItem.objects.create(user=users["alice"], article=article, idempotency_key="bound-receipt")
    ImportJob.objects.create(user=users["alice"], submitted_url=url, idempotency_key="bound-receipt")
    response = auth_client.post(
        "/v1/library/imports",
        data={"url": url + "/other" if wrong_url else url, "saved_via": "authorized_web"},
        content_type="application/json", **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="bound-receipt"),
    )
    assert response.status_code == 400
    assert response.json()["code"] == "invalid_idempotency_key"


@pytest.mark.django_db
def test_import_with_edge_preextracted_content_persists_cover_and_skips_scraper(
    auth_client, monkeypatch
):
    from apps.extraction.service import ContentExtractionService

    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-ssot-secret-2026")

    def _forbid_scraper(*args, **kwargs):
        raise AssertionError("Django BeautifulSoup scraper must not execute when trusted Edge SSOT content is provided")

    monkeypatch.setattr(ContentExtractionService, "extract", _forbid_scraper)

    preextracted = {
        "title": "How Space and Time Could Be a Quantum Error-Correcting Code",
        "authors": ["Natalie Wolchover"],
        "detected_language": "en",
        "access_state": "public_full",
        "word_count": 420,
        "hero_image_url": "https://media.example.org/quantum-lede-2880x1220.jpg",
        "extractor_provider": "dom_defuddle",
        "blocks": [
            {
                "locator_id": "blk_v1_0000_1111aaaa",
                "position": 0,
                "block_type": "cover",
                "plain_text": "Spacetime emerging from quantum entanglement.",
                "media_ref": "https://media.example.org/quantum-lede-2880x1220.jpg",
            },
            {
                "locator_id": "blk_v1_0001_2222bbbb",
                "position": 1,
                "block_type": "paragraph",
                "plain_text": "Physicists have uncovered an astonishing connection between spacetime geometry and quantum error correction.",
            },
            {
                "locator_id": "blk_v1_0002_3333cccc",
                "position": 2,
                "block_type": "image",
                "plain_text": "Hyperbolic Escher tiling diagram",
                "media_ref": "https://media.example.org/escher-tiling.png",
            },
            {
                "locator_id": "blk_v1_0003_4444dddd",
                "position": 3,
                "block_type": "video",
                "plain_text": "Holographic lecture clip",
                "media_ref": "https://media.example.org/video-poster.jpg",
            },
            {
                "locator_id": "blk_v1_0004_5555eeee",
                "position": 4,
                "block_type": "tweet",
                "plain_text": "Quoted thread highlight",
            },
        ],
    }

    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {
                "url": "https://www.quantamagazine.org/quantum-error-correcting-code-20190103/",
                "saved_via": "manual",
                "preextracted_content": preextracted,
            }
        ),
        content_type="application/json",
        **_headers(
            "tok-alice",
            HTTP_IDEMPOTENCY_KEY="idem-ssot-0001",
            HTTP_X_WORKER_SECRET="edge-ssot-secret-2026",
        ),
    )
    assert resp.status_code == 201
    body = resp.json()
    item_id = body["library_item"]["id"]
    job_id = body["import_job_id"]
    assert body["library_item"]["import_status"] == "ready"
    assert body["library_item"]["article"]["title"] == preextracted["title"]
    assert body["library_item"]["article"]["authors"] == ["Natalie Wolchover"]
    assert body["library_item"]["article"]["word_count"] == 420

    job = ImportJob.objects.get(id=job_id)
    assert job.status == ImportJob.Status.COMPLETED
    assert job.provider_used == "dom_defuddle"

    content_resp = auth_client.get(f"/v1/library/items/{item_id}/content", **_headers("tok-alice"))
    assert content_resp.status_code == 200
    c_body = content_resp.json()
    assert [b["block_type"] for b in c_body["blocks"]] == ["cover", "paragraph", "image", "video", "tweet"]
    assert c_body["blocks"][0]["locator_id"] == "blk_v1_0000_1111aaaa"
    assert c_body["blocks"][0]["media_ref"] == "https://media.example.org/quantum-lede-2880x1220.jpg"
    assert c_body["blocks"][2]["media_ref"] == "https://media.example.org/escher-tiling.png"


@pytest.mark.django_db
@pytest.mark.parametrize("kind", ["metadata_only", "unsupported_format", "image_blocks", "image_markdown"])
def test_import_does_not_confirm_unreadable_web_article(auth_client, monkeypatch, kind):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-ssot-test")
    preextracted = {
        "title": "A synthetic web article",
        "authors": ["Ada Lovelace"],
        "detected_language": "en",
        "access_state": kind if kind in ("metadata_only", "unsupported_format") else "public_full",
        "word_count": 420,
        "blocks": [
            {
                "locator_id": "blk_v1_0000_1111aaaa",
                "position": 0,
                "block_type": "image",
                "plain_text": "A caption is not a saved article",
                "media_ref": "https://media.example.org/illustration.jpg",
            },
        ],
    }
    if kind == "image_markdown":
        preextracted.update(
            content_format="markdown_v1",
            markdown_body="![A caption](https://media.example.org/illustration.jpg)",
        )
    if kind in ("metadata_only", "unsupported_format"):
        preextracted["blocks"][0].update(block_type="paragraph", plain_text="A metadata teaser.")

    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-body-boundary-1")
    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({
            "url": "https://example.org/body-boundary",
            "saved_via": "manual",
            "preextracted_content": preextracted,
        }),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="edge-ssot-test",
        **headers,
    )
    assert resp.status_code == 201  # Submission acknowledged, not a completed save.
    payload = resp.json()
    unsupported = kind == "unsupported_format"
    assert payload["library_item"]["import_status"] == ("failed" if unsupported else "fallback")
    assert payload["library_item"]["article"]["title"] == "A synthetic web article"
    assert payload["library_item"]["article"]["authors"] == ["Ada Lovelace"]
    assert payload["library_item"]["article"]["word_count"] == 0
    job = ImportJob.objects.get(id=payload["import_job_id"])
    assert job.status == (ImportJob.Status.FAILED if unsupported else ImportJob.Status.FALLBACK)
    assert job.error_category == ("unsupported_format" if unsupported else "content_not_ready")
    article = LibraryItem.objects.select_related("article").get(id=payload["library_item"]["id"]).article
    assert article.title == "A synthetic web article"
    assert article.authors == ["Ada Lovelace"]
    assert article.word_count == 0
    assert article.access_state == ("unsupported_format" if unsupported else "metadata_only")
    assert article.fallback_reason == job.error_category
    body = auth_client.get(f"/v1/library/items/{payload['library_item']['id']}/content", **headers)
    assert body.status_code == 404
    assert body.json()["code"] == "content_not_ready"


@pytest.mark.django_db
@pytest.mark.parametrize(("status", "route"), [
    (401, "manual"), (403, "queue"), (404, "manual"), (500, "queue"),
    (403, "edge"), (500, "edge"),
])
def test_http_error_import_preserves_feed_metadata_without_publishing_a_body(
    auth_client, monkeypatch, status, route,
):
    url, url_hash = canonicalize_url("https://example.org/feature")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=url_hash, source_domain="example.org",
        title="Publisher headline" if route == "edge" else url,
        authors=["Reporter"], detected_language="zh-Hans", word_count=835,
        access_state="metadata_only",
    )
    denied = status in {401, 403}
    state = "paywall_preview" if denied else "fetch_failed"
    reason = "paywall_401_403" if denied else f"http_{status}"
    error = f"HTTP {status}. This page could not be opened. Please contact support."
    calls = []

    def fetch(_client, target):
        calls.append(target)
        # Publisher metadata can arrive while the article request is in flight.
        CanonicalArticle.objects.filter(pk=article.pk).update(title="Publisher headline", word_count=996)
        return httpx.Response(status, text=f"<title>Error {status}</title><article><p>{error}</p></article>")

    monkeypatch.setattr(httpx.Client, "get", fetch)
    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-ssot-test")
    payload = {"url": url, "saved_via": "manual"}
    if route == "edge":
        payload["preextracted_content"] = {
            "access_state": state, "fallback_reason": f"http_{status}", "title": "Error",
            "content_format": "markdown_v1", "markdown_body": error,
            "blocks": [{"block_type": "paragraph", "plain_text": error}],
        }
    if route != "queue":
        monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="http-error-import", HTTP_X_WORKER_SECRET="edge-ssot-test")
    response = auth_client.post("/v1/library/imports", data=payload, content_type="application/json", **headers)
    assert response.status_code == 201
    if route != "queue":
        assert response.json()["library_item"]["article"]["title"] == "Publisher headline"
    job_id = response.json()["import_job_id"]
    if route == "queue":
        processed = auth_client.post(
            "/v1/internal/imports/process", data={"job_id": job_id, "url": url},
            content_type="application/json", **headers,
        )
        assert processed.status_code == 200
    assert calls == ([] if route == "edge" else [url])
    item = LibraryItem.objects.get(article=article)
    article.refresh_from_db()
    job = ImportJob.objects.get(id=job_id)
    assert job.status == item.import_status == ("fallback" if denied else "failed")
    assert article.access_state == state
    assert article.title == "Publisher headline" and article.authors == ["Reporter"]
    assert article.detected_language == "zh-Hans" and article.word_count == (835 if route == "edge" else 996)
    assert article.fallback_reason == (f"http_{status}" if route == "edge" else reason)
    assert job.error_category == f"http_{status}"
    assert not article.content_json and not article.r2_content_key and not article.r2_markdown_key
    assert content_store.list_prefix(f"public-catalog/{article.id}/") == []
    summary = auth_client.get(f"/v1/library/items/{item.id}", **headers).json()["article"]
    assert summary["title"] == "Publisher headline" and summary["authors"] == ["Reporter"]
    assert summary["word_count"] == article.word_count
    body = auth_client.get(f"/v1/library/items/{item.id}/content", **headers)
    assert body.status_code == 404 and body.json()["code"] == "content_not_ready"


@pytest.mark.django_db
@pytest.mark.parametrize("path", ["edge", "origin"])
def test_first_successful_save_can_follow_an_explicit_retry_of_a_bodyless_failure(auth_client, monkeypatch, path):
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
    url = "https://example.org/retry-story"
    requests = []

    def fetch(_client, target):
        requests.append(target)
        if len(requests) == 1:
            return httpx.Response(500, text="<p>Failure</p>")
        if len(requests) > 2 or path == "edge":
            pytest.fail("No further publisher request is authorized.")
        return httpx.Response(200, text="<title>Accepted</title><article><p>"
                              + "First content. " * 30 + "</p><p>Conclusion.</p></article>")

    def submit(key, evidence=None):
        payload = {"url": url, "saved_via": "manual", "note": key}
        if evidence:
            payload["preextracted_content"] = evidence
        return auth_client.post(
            "/v1/library/imports", data=payload, content_type="application/json",
            HTTP_IDEMPOTENCY_KEY=key, HTTP_X_WORKER_SECRET="fixture-worker-secret", **_headers("tok-alice"),
        ).json()["library_item"]

    monkeypatch.setattr(httpx.Client, "get", fetch)
    initial = submit("original-import")
    assert initial["import_status"] == "failed"
    assert submit("original-import")["import_status"] == "failed" and requests == [url]
    evidence = {"title": "Accepted", "access_state": "public_full",
                "blocks": [{"block_type": "paragraph", "plain_text": "First content."}]}
    accepted = submit("explicit-retry", evidence if path == "edge" else None)
    assert accepted["id"] == initial["id"] and accepted["import_status"] == "ready"
    assert accepted["note"] == "original-import"
    assert requests == [url] * (1 if path == "edge" else 2)
    assert submit("explicit-retry")["id"] == initial["id"]
    assert submit("original-import")["id"] == initial["id"]
    content_store.clear_memory()
    CanonicalArticle.objects.filter(pk=initial["article_id"]).update(content_json=None)
    assert submit("after-storage-failure")["article"]["title"] == "Accepted"


@pytest.mark.django_db
@pytest.mark.parametrize("delayed", ["origin", "edge", "denied", "empty", "preview", "format"])
def test_first_successful_public_edition_survives_late_delivery(auth_client, monkeypatch, delayed):
    from apps.library import api

    url = "https://example.org/permanent"
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
    stored = []

    def submit(token, key, evidence=None):
        data = {"url": url, "saved_via": "manual"}
        if evidence is not None:
            data["preextracted_content"] = evidence
        response = auth_client.post(
            "/v1/library/imports", data=data, content_type="application/json",
            HTTP_IDEMPOTENCY_KEY=key, HTTP_X_WORKER_SECRET="fixture-worker-secret", **_headers(token),
        )
        assert response.status_code == 201
        return response.json()["library_item"]

    def winner():
        accepted = submit("tok-bob", "accepted-first", {
            "title": "First headline", "authors": ["Author"], "access_state": "public_full",
            "blocks": [{"block_type": "paragraph", "plain_text": "First published body."}],
        })
        assert accepted["import_status"] == "ready"
        stored.append(CanonicalArticle.objects.values().get(pk=accepted["article_id"]))

    def fetch(_client, target):
        assert target == url
        winner()
        if delayed == "denied":
            return httpx.Response(403, text="<p>Forbidden.</p>")
        if delayed == "empty":
            return httpx.Response(200, text="")
        if delayed == "preview":
            return httpx.Response(200, text="<article><p>Excerpt.</p><p>Subscribe to continue reading</p></article>")
        if delayed == "format":
            return httpx.Response(200, headers={"content-type": "application/pdf"}, content=b"%PDF-1.7")
        return httpx.Response(200, text="<title>Later headline</title><article><p>"
                              + "Different words. " * 50 + "</p><p>Final paragraph.</p></article>")

    apply = api._apply_preextracted_content

    def interleave(**kwargs):
        if kwargs["job"].idempotency_key == "late-delivery":
            winner()
        return apply(**kwargs)

    monkeypatch.setattr(httpx.Client, "get", fetch)
    evidence = None
    if delayed == "edge":
        monkeypatch.setattr(api, "_apply_preextracted_content", interleave)
        evidence = {"title": "Later headline", "access_state": "public_full",
                    "blocks": [{"block_type": "paragraph", "plain_text": "Changed body."}]}
    result = submit("tok-alice", "late-delivery", evidence)
    assert len(stored) == 1 and result["import_status"] == "ready"
    assert CanonicalArticle.objects.values().get(pk=result["article_id"]) == stored[0]
    for item in LibraryItem.objects.select_related("user"):
        token = "tok-alice" if item.user.clerk_user_id == "user_alice" else "tok-bob"
        response = auth_client.get(f"/v1/library/items/{item.id}/content", **_headers(token))
        assert response.status_code == 200 and response.json()["blocks"][0]["plain_text"] == "First published body."


@pytest.mark.django_db
def test_existing_readable_import_distinguishes_first_collection_from_stored_content(auth_client, users, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
    url, digest = canonicalize_url("https://example.org/collected")

    def probe():
        return auth_client.post(
            "/v1/library/imports/existing-readable", data={"url": url, "saved_via": "manual"},
            content_type="application/json", HTTP_IDEMPOTENCY_KEY="lookup-before-origin",
            HTTP_X_WORKER_SECRET="fixture-worker-secret", HTTP_X_READERPOD_IMPORT_REPLAY="1", **_headers("tok-alice"),
        )

    missing = probe()
    assert missing.status_code == 404 and missing.json()["code"] == "not_found"
    assert missing.headers.get("X-ReaderPod-Import-Lookup") == "miss"
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=digest, source_domain="example.org", title="Original",
        visibility_zone="public", access_state="public_full",
    )
    article_content_repo.write_article_content(article, markdown_body="A published body.")
    LibraryItem.objects.create(user=users["bob"], article=article, import_status="ready")
    other = probe()
    assert other.status_code == 404 and other.headers.get("X-ReaderPod-Import-Lookup") == "stored"
    assert "Original" not in other.content.decode()
    LibraryItem.objects.create(user=users["alice"], article=article, import_status="ready", idempotency_key="first-save")
    unconfirmed = probe()
    assert unconfirmed.status_code == 404 and unconfirmed.headers.get("X-ReaderPod-Import-Lookup") == "stored"
    receipt = ImportJob.objects.create(
        user=users["alice"], idempotency_key="first-save", submitted_url=url,
        status="failed", provider_used="edge_preextracted", completed_at=datetime.now(UTC),
    )
    CanonicalArticle.objects.filter(pk=article.pk).update(word_count=3)
    assert probe().status_code == 404
    receipt.status = "completed"
    receipt.save(update_fields=["status"])
    assert probe().status_code == 200
    content_store.clear_memory()
    CanonicalArticle.objects.filter(pk=article.pk).update(content_json=None)
    unavailable = probe()
    assert unavailable.status_code == 404 and unavailable.headers.get("X-ReaderPod-Import-Lookup") == "stored"


@pytest.mark.django_db
def test_resolved_alias_import_binds_original_url_key_source_and_owner(auth_client, users, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
    wrapper_url = "https://apple.news/AopenAccessAliasBinding123"
    redirect_url = "https://short.example.org/alias-binding"
    canonical_target = "https://sample-journal.example.org/library/alias-target"

    preextracted = {
        "title": "Alias Target Edition",
        "access_state": "public_full",
        "blocks": [{"block_type": "paragraph", "plain_text": "Durable original text."}],
    }
    first = auth_client.post(
        "/v1/library/imports",
        data={
            "url": canonical_target,
            "original_url": wrapper_url,
            "saved_via": "manual",
            "preextracted_content": preextracted,
        },
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-owner-01",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        **_headers("tok-alice"),
    )
    assert first.status_code == 201
    first_item = first.json()["library_item"]
    first_job_id = first.json()["import_job_id"]
    assert first_item["import_status"] == "ready"

    # Replaying the exact same wrapper URL, key and source hits existing-readable without origin access.
    replay_lookup = auth_client.post(
        "/v1/library/imports/existing-readable",
        data={"url": wrapper_url, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-owner-01",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        HTTP_X_READERPOD_IMPORT_REPLAY="1",
        **_headers("tok-alice"),
    )
    assert replay_lookup.status_code == 200
    assert replay_lookup.json()["library_item"]["id"] == first_item["id"]
    assert replay_lookup.json()["import_job_id"] == first_job_id

    # Direct replay against /v1/library/imports also returns 200 for the same original URL, key and source.
    replay_import = auth_client.post(
        "/v1/library/imports",
        data={"url": wrapper_url, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-owner-01",
        **_headers("tok-alice"),
    )
    assert replay_import.status_code == 200
    assert replay_import.json()["deduplicated"] is True
    assert replay_import.json()["library_item"]["id"] == first_item["id"]

    # Wrong URL or wrong saved_via cannot reuse the key.
    for bad_payload in (
        {"url": "https://other.example.org/unrelated", "saved_via": "manual"},
        {"url": canonical_target, "saved_via": "manual"},
        {"url": wrapper_url, "saved_via": "share_extension"},
    ):
        bad_lookup = auth_client.post(
            "/v1/library/imports/existing-readable",
            data=bad_payload,
            content_type="application/json",
            HTTP_IDEMPOTENCY_KEY="alias-owner-01",
            HTTP_X_WORKER_SECRET="fixture-worker-secret",
            HTTP_X_READERPOD_IMPORT_REPLAY="1",
            **_headers("tok-alice"),
        )
        assert bad_lookup.status_code == 404
        assert bad_lookup.headers.get("X-ReaderPod-Import-Lookup") == "stored"
        bad_import = auth_client.post(
            "/v1/library/imports",
            data=bad_payload,
            content_type="application/json",
            HTTP_IDEMPOTENCY_KEY="alias-owner-01",
            **_headers("tok-alice"),
        )
        assert bad_import.status_code == 400
        assert bad_import.json()["code"] == "invalid_idempotency_key"

    # A fresh key for the resolved canonical URL also hits existing-readable for the same owner.
    fresh_canonical = auth_client.post(
        "/v1/library/imports/existing-readable",
        data={"url": canonical_target, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="fresh-canonical-02",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        HTTP_X_READERPOD_IMPORT_REPLAY="1",
        **_headers("tok-alice"),
    )
    assert fresh_canonical.status_code == 200
    assert fresh_canonical.json()["library_item"]["id"] == first_item["id"]

    # A second owner saving via an HTTP 301 alias attaches to the stored public article without leaking Alice's item.
    peer_save = auth_client.post(
        "/v1/library/imports",
        data={"url": canonical_target, "original_url": redirect_url, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-owner-01",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        **_headers("tok-bob"),
    )
    assert peer_save.status_code == 201
    peer_item = peer_save.json()["library_item"]
    assert peer_item["id"] != first_item["id"]
    assert peer_item["article_id"] == first_item["article_id"]
    assert peer_item["import_status"] == "ready"
    peer_replay = auth_client.post(
        "/v1/library/imports/existing-readable",
        data={"url": redirect_url, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-owner-01",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        HTTP_X_READERPOD_IMPORT_REPLAY="1",
        **_headers("tok-bob"),
    )
    assert peer_replay.status_code == 200
    assert peer_replay.json()["library_item"]["id"] == peer_item["id"]

    # Reuse-alias binding: Bob re-saves the same article via a second alias + fresh key, then replays it.
    second_alias = "https://short.example.org/second-alias"
    reuse_first = auth_client.post(
        "/v1/library/imports",
        data={"url": canonical_target, "original_url": second_alias, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-reuse-bob-02",
        HTTP_X_WORKER_SECRET="fixture-worker-secret",
        **_headers("tok-bob"),
    )
    assert reuse_first.status_code == 200
    assert reuse_first.json()["library_item"]["id"] == peer_item["id"]
    assert reuse_first.json()["import_job_id"] is None
    reuse_replay = auth_client.post(
        "/v1/library/imports",
        data={"url": second_alias, "saved_via": "manual"},
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="alias-reuse-bob-02",
        **_headers("tok-bob"),
    )
    assert reuse_replay.status_code == 200
    assert reuse_replay.json()["library_item"]["id"] == peer_item["id"]
    assert reuse_replay.json()["import_job_id"] is None
    assert (
        auth_client.post(
            "/v1/library/imports",
            data={"url": second_alias, "saved_via": "share_extension"},
            content_type="application/json",
            HTTP_IDEMPOTENCY_KEY="alias-reuse-bob-02",
            **_headers("tok-bob"),
        ).status_code
        == 400
    )

    # An untrusted caller cannot spoof original_url without X-Worker-Secret.
    spoof = auth_client.post(
        "/v1/library/imports",
        data={
            "url": "https://sample-journal.example.org/library/untrusted-target",
            "original_url": "https://spoof.example.org/forged",
            "saved_via": "manual",
        },
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="untrusted-alias-01",
        **_headers("tok-alice"),
    )
    assert spoof.status_code == 201
    assert (
        auth_client.post(
            "/v1/library/imports",
            data={"url": "https://spoof.example.org/forged", "saved_via": "manual"},
            content_type="application/json",
            HTTP_IDEMPOTENCY_KEY="untrusted-alias-01",
            **_headers("tok-alice"),
        ).status_code
        == 400
    )


@pytest.mark.django_db
def test_http_200_publisher_preview_survives_import_and_readback(auth_client, monkeypatch):
    excerpt = "HTTP 403 is the subject of this essay."
    html = f"<title>Access codes</title><article><p>{excerpt}</p><p>Subscribe to continue reading</p></article>"
    monkeypatch.setattr(httpx.Client, "get", lambda *_: httpx.Response(200, text=html))
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="publisher-preview")
    response = auth_client.post(
        "/v1/library/imports", data={"url": "https://example.org/preview", "saved_via": "manual"},
        content_type="application/json", **headers,
    )
    assert response.status_code == 201
    item = response.json()["library_item"]
    assert item["import_status"] == "fallback"
    assert item["article"]["fallback_reason"] == "http200_incomplete"
    assert item["article"]["access_state"] == "paywall_preview"
    body = auth_client.get(f"/v1/library/items/{item['id']}/content", **headers)
    assert body.status_code == 200 and body.json()["blocks"][0]["plain_text"] == excerpt


@pytest.mark.django_db
@pytest.mark.parametrize(("state", "reason", "readable"), [
    ("fetch_failed", "parse_failed", False),
    ("paywall_preview", "paywall_401_403", False),
    ("paywall_preview", "http_401", False),
    ("paywall_preview", "http200_incomplete", True),
    ("partial_extraction", "http200_incomplete", True),
    ("public_full", None, True),
])
def test_legacy_content_uses_edition_verdict_without_guessing_from_prose(
    auth_client, users, state, reason, readable,
):
    article = CanonicalArticle.objects.create(
        canonical_url="https://example.org/legacy", url_hash="legacy", source_domain="example.org",
        title="Status codes", authors=["Reporter"], word_count=10, detected_language="fr",
        access_state=state, fallback_reason=reason,
    )
    item = LibraryItem.objects.create(user=users["alice"], article=article)
    text = "HTTP 404. This page could not be opened. Please contact support."
    article_content_repo.write_article_content(article, markdown_body=text)
    summary = auth_client.get(f"/v1/library/items/{item.id}", **_headers("tok-alice")).json()["article"]
    assert summary["title"] == ("Status codes" if readable else article.canonical_url)
    assert summary["authors"] == (["Reporter"] if readable else [])
    assert summary["word_count"] == (10 if readable else 0)
    assert summary["detected_language"] == ("fr" if readable else "und")
    for prefer_markdown in (True, False):
        stored = article_content_repo.read_article_content(article, prefer_markdown=prefer_markdown)
        assert bool(stored) == readable
    for fmt in ("markdown", "json"):
        body = auth_client.get(f"/v1/library/items/{item.id}/content?format={fmt}", **_headers("tok-alice"))
        if readable:
            assert body.status_code == 200 and body.json()["blocks"][0]["plain_text"] == text
        else:
            assert body.status_code == 404 and body.json()["code"] == "content_not_ready"
    assert content_store.get_text(article.r2_markdown_key) == text


@pytest.mark.django_db
def test_catalog_metadata_recovery_cannot_republish_a_failed_edition(auth_client, users):
    from apps.discovery.service import _upsert_public_catalog_item

    url, key = canonicalize_url("https://example.org/catalog-recovery")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=key, source_domain="example.org", title="Server Error",
        authors=["Error byline"], access_state="fetch_failed", fallback_reason="parse_failed", word_count=7,
    )
    item = LibraryItem.objects.create(user=users["alice"], article=article, import_status="failed")
    article_content_repo.write_article_content(article, markdown_body="This is an upstream error page.")
    path = f"/v1/library/items/{item.id}"
    headers = _headers("tok-alice")
    assert auth_client.get(f"{path}/content", **headers).status_code == 404
    _upsert_public_catalog_item(raw_url=url, title="Publisher headline", article_access_state="metadata_only")
    summary = auth_client.get(path, **headers).json()["article"]
    assert summary["access_state"] == "metadata_only" and summary["title"] == "Publisher headline"
    for fmt in ("markdown", "json"):
        assert auth_client.get(f"{path}/content?format={fmt}", **headers).status_code == 404
    assert summary["authors"] == [] and summary["word_count"] == 0


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("path", ["origin", "edge"])
def test_catalog_metadata_recovery_cannot_hide_a_newly_published_body(auth_client, users, monkeypatch, path):
    from concurrent.futures import ThreadPoolExecutor

    from django.db import connections

    from apps.discovery import service

    if connection.vendor != "postgresql":
        pytest.skip("Interleaved publication requires separate PostgreSQL transactions.")
    url, key = canonicalize_url("https://example.org/metadata-race")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=key, source_domain="example.org", title="Previous headline",
        access_state="fetch_failed", fallback_reason="http_500",
    )
    headers = _headers("tok-alice")
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
    monkeypatch.setattr(httpx.Client, "get", lambda *_: httpx.Response(
        200, text="<title>New headline</title><article><p>Published article. "
        "Each spring the river rises and carries downstream the seeds released by the forests farther up the valley.</p>"
        "<p>By the time the water recedes, a new fringe of seedlings starts to appear on the banks of the river.</p></article>",
    ))
    previous = service.effective_article_metadata
    published = []

    def publish():
        payload = {"url": url, "saved_via": "manual"}
        if path == "edge":
            payload["preextracted_content"] = {
                "title": "New headline", "access_state": "public_full",
                "blocks": [{"block_type": "paragraph", "plain_text": "Published article."}],
            }
        try:
            response = Client().post(
                "/v1/library/imports", data=payload, content_type="application/json",
                HTTP_IDEMPOTENCY_KEY="publish-during-refresh", HTTP_X_WORKER_SECRET="fixture-worker-secret", **headers,
            )
            assert response.status_code == 201
            return response.json()["library_item"]
        finally:
            connections.close_all()

    def publish_after_read(snapshot):
        previous_metadata = previous(snapshot)
        with ThreadPoolExecutor(max_workers=1) as pool:
            published.append(pool.submit(publish).result(timeout=10))
        assert published[0]["import_status"] == "ready"
        return previous_metadata

    monkeypatch.setattr(service, "effective_article_metadata", publish_after_read)
    entry = service._upsert_public_catalog_item(
        raw_url=url, title="Older catalog observation", article_access_state="metadata_only",
    )
    assert len(published) == 1
    assert entry.rights_state == "metadata_only"
    article.refresh_from_db()
    assert article.access_state == "public_full" and article.title == "New headline"
    content = auth_client.get(f"/v1/library/items/{published[0]['id']}/content", **headers)
    assert content.status_code == 200 and "Published article." in content.json()["blocks"][0]["plain_text"]


@pytest.mark.django_db
def test_authorized_media_without_prose_remains_readable(auth_client, users):
    article = CanonicalArticle.objects.create(
        canonical_url="https://example.org/gallery", url_hash="gallery", source_domain="example.org",
        title="Gallery", owner_user=users["alice"], visibility_zone="private", access_state="authorized_full",
    )
    item = LibraryItem.objects.create(user=users["alice"], article=article)
    image = "https://example.org/cover.jpg"
    article_content_repo.write_article_content(article, markdown_body=f"![Cover]({image})")
    path = f"/v1/library/items/{item.id}/content"
    response = auth_client.get(path, **_headers("tok-alice"))
    assert response.status_code == 200 and response.json()["blocks"][0]["media_ref"] == image
    assert auth_client.get(path, **_headers("tok-bob")).status_code == 404


@pytest.mark.django_db
def test_failed_json_only_editions_share_one_presence_query_and_keep_publisher_metadata(auth_client, users):
    expected = {}
    for index in range(6):
        url, key = canonicalize_url(f"https://example.org/legacy-{index}")
        stored = index % 2 == 0
        article = CanonicalArticle.objects.create(
            canonical_url=url, url_hash=key, source_domain="example.org",
            title="Server Error" if stored else "Publisher headline", authors=["Reporter"],
            access_state="paywall_preview" if index < 2 else "fetch_failed",
            fallback_reason="paywall_401_403" if index < 2 else "parse_failed",
            content_json={"blocks": []} if stored else None,
        )
        item = LibraryItem.objects.create(user=users["alice"], article=article, import_status="failed")
        expected[str(item.id)] = (url, []) if stored else ("Publisher headline", ["Reporter"])
    headers = _headers("tok-alice")
    with CaptureQueriesContext(connection) as queries:
        rows = auth_client.get("/v1/library/items", **headers).json()["items"]
    assert len(queries) <= 2
    assert all("content_json" not in q["sql"].lower().split(" from ")[0] for q in queries)
    assert {row["id"]: (row["article"]["title"], row["article"]["authors"]) for row in rows} == expected
    for item_id, (title, _) in expected.items():
        assert auth_client.get(f"/v1/library/items/{item_id}", **headers).json()["article"]["title"] == title
    assert not auth_client.get("/v1/library/items", {"q": "Server Error"}, **headers).json()["items"]


@pytest.mark.django_db
@pytest.mark.parametrize("stored", [False, True])
def test_failed_edition_search_history_and_export_use_the_same_metadata(auth_client, users, stored):
    user = users["alice"]
    url, key = canonicalize_url("https://example.org/search")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=key, source_domain="example.org", title="Server Error" if stored else "Publisher headline",
        authors=["Reporter"], access_state="fetch_failed", fallback_reason="parse_failed", detected_language="fr",
        content_json={"blocks": []} if stored else None,
    )
    item = LibraryItem.objects.create(user=user, article=article, import_status="failed")
    Note.objects.create(user=user, library_item=item, body="Private thought")
    ReadingHistoryEvent.objects.create(
        user=user, library_item=item, verified_article=article, event_type="read_session",
        duration_seconds=35, occurred_at=datetime.now(UTC),
    )
    title, authors = (url, []) if stored else ("Publisher headline", ["Reporter"])
    headers = _headers("tok-alice")
    assert auth_client.get("/v1/sync/search", {"q": "Server Error"}, **headers).json()["hits"] == []
    hits = auth_client.get("/v1/sync/search", {"q": "Private thought"}, **headers).json()["hits"]
    assert [(hit["title"], hit["authors"]) for hit in hits] == [(title, authors)]
    recent = auth_client.get("/v1/sync/snapshot", {"entity_type": "recent_read"}, **headers).json()["items"]
    assert [row["title"] for row in recent] == [title]
    job, _ = create_and_build_export(user=user, idempotency_key="failed-edition-export")
    with zipfile.ZipFile(io.BytesIO(export_archive_store.get_bytes(job.r2_object_key))) as archive:
        exported = json.loads(archive.read("library.json"))[0]["article"]
        assert (exported["title"], exported["authors"]) == (title, authors)
        assert exported["detected_language"] == ("und" if stored else "fr")
        name = next(name for name in archive.namelist() if name.endswith(".md"))
        assert "server-error" not in name
        assert f"# {title}" in archive.read(name).decode()


@pytest.mark.django_db
@pytest.mark.parametrize("read_fails", [False, True])
def test_first_web_save_reopens_existing_public_body_before_ready(auth_client, monkeypatch, read_fails):
    from apps.extraction.security import canonicalize_url
    from apps.library.storage import article_content_repo

    url, hash_value = canonicalize_url("https://example.org/previously-extracted-body")
    article = CanonicalArticle.objects.create(
        source_type="web", canonical_url=url, url_hash=hash_value,
        source_domain="example.org", title="Existing body",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    text = "Previously extracted ordinary article body."
    article_content_repo.write_article_content(article, blocks=[{
        "locator_id": "blk_v1_0000_1111aaaa", "position": 0,
        "block_type": "paragraph", "plain_text": text,
    }])
    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-existing-body-first-save")
    if read_fails:
        def unavailable(*args, **kwargs):
            raise OSError("synthetic stored body unavailable")

        monkeypatch.setattr(article_content_repo, "read_article_content", unavailable)
    initial = CanonicalArticle.objects.filter(pk=article.pk).values().get()
    resp = auth_client.post(
        "/v1/library/imports", data=json.dumps({"url": url, "saved_via": "manual"}),
        content_type="application/json", **headers,
    )
    assert resp.status_code == 201
    row = resp.json()["library_item"]
    if read_fails:
        assert row["import_status"] == "failed"
        job = ImportJob.objects.get(id=resp.json()["import_job_id"])
        assert job.status == ImportJob.Status.FAILED
        assert job.error_category == "stored_content_unavailable"
        assert job.completed_at is not None
        assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == initial
        return
    assert row["import_status"] == "ready"
    content = auth_client.get(f"/v1/library/items/{row['id']}/content", **headers)
    assert content.status_code == 200
    assert content.json()["blocks"][0]["plain_text"] == text
    other = auth_client.get(f"/v1/library/items/{row['id']}/content", **_headers("tok-bob"))
    assert other.status_code == 404


@pytest.mark.django_db
def test_first_web_save_rejects_stale_markdown_edition_and_reports_stored_version(auth_client):
    from apps.extraction.security import canonicalize_url
    from apps.library.storage import article_content_repo

    url, hash_value = canonicalize_url("https://example.org/stale-markdown-edition")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=hash_value,
        source_domain="example.org",
        title="Edition drift essay",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article,
        blocks=[
            {
                "locator_id": "blk_v1_0000_9999eeee",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Edition one markdown body.",
            }
        ],
    )
    article.content_version = 2
    article.save(update_fields=["content_version"])
    initial = CanonicalArticle.objects.filter(pk=article.pk).values().get()

    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-stale-md-edition-1")
    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": url, "saved_via": "manual"}),
        content_type="application/json",
        **headers,
    )
    assert resp.status_code == 201
    row = resp.json()["library_item"]
    assert row["import_status"] == "fallback"
    job = ImportJob.objects.get(id=resp.json()["import_job_id"])
    assert job.status == ImportJob.Status.FALLBACK
    assert job.error_category == "content_not_ready"
    assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == initial

    content = auth_client.get(f"/v1/library/items/{row['id']}/content", **headers)
    assert content.status_code == 200
    assert content.json()["content_version"] == 1


@pytest.mark.django_db
def test_preextracted_storage_write_failure_never_reports_ready(auth_client, monkeypatch):
    from apps.library.storage import content_store

    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-ssot-write-fail")

    def fail_markdown_write(key, text, content_type="text/markdown; charset=utf-8"):
        if key.endswith(".md"):
            raise OSError("simulated R2 markdown put failure")
        return original_put_text(key, text, content_type=content_type)

    original_put_text = content_store.put_text
    monkeypatch.setattr(content_store, "put_text", fail_markdown_write)

    headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-write-fail-01")
    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {
                "url": "https://example.org/storage-write-fail",
                "saved_via": "manual",
                "preextracted_content": {
                    "title": "Write failure test",
                    "access_state": "public_full",
                    "blocks": [
                        {"block_type": "paragraph", "plain_text": "Body whose R2 write fails."}
                    ],
                },
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="edge-ssot-write-fail",
        **headers,
    )
    assert resp.status_code == 201
    row = resp.json()["library_item"]
    assert row["import_status"] != "ready"
    article = LibraryItem.objects.select_related("article").get(id=row["id"]).article
    assert not article.r2_markdown_key
    assert not article.r2_content_key
    assert article.content_json is None
    assert auth_client.get(f"/v1/library/items/{row['id']}/content", **headers).status_code == 404


@pytest.mark.django_db
def test_import_ignores_untrusted_preextracted_content_without_worker_secret(
    auth_client, monkeypatch
):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-ssot-secret-2026")

    resp = auth_client.post(
        "/v1/library/imports",
        data=json.dumps(
            {
                "url": "https://example.org/untrusted-spoof-check",
                "saved_via": "manual",
                "preextracted_content": {
                    "title": "Spoofed Title",
                    "authors": ["Attacker"],
                    "blocks": [{"block_type": "paragraph", "plain_text": "Injected text"}],
                },
            }
        ),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="idem-ssot-untrusted-01"),
    )
    assert resp.status_code == 201
    body = resp.json()
    assert body["library_item"]["import_status"] == "queued"
    assert body["library_item"]["article"]["title"] != "Spoofed Title"
    item_id = body["library_item"]["id"]
    assert auth_client.get(f"/v1/library/items/{item_id}/content", **_headers("tok-alice")).status_code == 404


@pytest.mark.django_db
def test_root_sync_queue_retry_and_second_device(auth_client, users):
    """Exercise the mounted API, not a detached Router test double (D-Q02)."""
    article = CanonicalArticle.objects.create(
        source_type="web", canonical_url="https://example.org/sync-queue",
        url_hash="d" * 64, source_domain="example.org", title="Synthetic saved essay",
    )
    item = LibraryItem.objects.create(
        user=users["alice"], article=article, state="queue", note="Preserve me",
        tags=["science"], progress_ratio=0.45, progress_locator_id="paragraph7",
    )
    phone, tablet = auth_client, Client()
    paths = phone.get("/v1/openapi.json").json()["paths"]
    for name in ("push", "pull", "snapshot"):
        assert f"/v1/sync/{name}" in paths
        assert f"/v1/sync/sync/{name}" not in paths
    alice = _headers("tok-alice")
    second_query = {"cursor": 0, "device_id": "test-tablet"}
    assert phone.post("/v1/sync/push", data={}, content_type="application/json").status_code == 401
    assert phone.get("/v1/sync/pull", second_query).status_code == 401
    assert phone.get("/v1/sync/snapshot", {"entity_type": "library_item"}).status_code == 401

    def write(token, mutation_id, state):
        response = phone.post(
            "/v1/sync/push",
            data={
                "device_id": "test-phone", "platform": "ios", "app_version": "1.0",
                "mutations": [{
                    "mutation_id": mutation_id, "entity_type": "library_item",
                    "entity_id": str(item.id), "operation": "upsert",
                    "client_ts": "2026-12-14T11:00:00Z", "payload": {"state": state},
                }],
            },
            content_type="application/json",
            **_headers(token),
        )
        assert response.status_code == 200
        return response.json()["results"][0]

    mutation = "a1a1a1a1-abcd-41aa-addd-000000000001"
    assert write("tok-bob", mutation, "archive")["status"] == "rejected"
    original = write("tok-alice", mutation, "archive")
    assert original["status"] == "applied"
    item.refresh_from_db()
    first_archive = item.archived_at
    assert first_archive is not None
    # Simulate a dropped acknowledgement: retry the *same* command on the canonical route.
    retry = write("tok-alice", mutation, "archive")
    assert retry["status"] == "duplicate_ignored"
    assert retry["server_seq"] == original["server_seq"]
    item.refresh_from_db()
    assert item.archived_at == first_archive
    refreshed = phone.get("/v1/library/items", {"state": "archive"}, **alice)
    assert [row["id"] for row in refreshed.json()["items"]] == [str(item.id)]
    first_page = tablet.get("/v1/sync/pull", second_query, **alice).json()
    assert [(row["entity_id"], row["payload"]["state"]) for row in first_page["changes"]] == [
        (str(item.id), "archive")
    ]
    snap = tablet.get("/v1/sync/snapshot", {"entity_type": "library_item"}, **alice)
    assert [row["state"] for row in snap.json()["items"]] == ["archive"]
    assert tablet.get("/v1/sync/pull", second_query, **_headers("tok-bob")).json()["changes"] == []
    second_query["cursor"] = first_page["next_cursor"]
    assert tablet.get("/v1/sync/pull", second_query, **alice).json()["changes"] == []
    requeue = write("tok-alice", "a1a1a1a1-abcd-41aa-addd-000000000002", "queue")
    assert requeue["status"] == "applied"
    assert write("tok-alice", mutation, "archive")["status"] == "duplicate_ignored"
    final = tablet.get("/v1/sync/pull", second_query, **alice).json()["changes"]
    assert [row["payload"]["state"] for row in final] == ["queue"]
    item.refresh_from_db()
    assert item.state == "queue" and item.archived_at is None
    assert item.note == "Preserve me" and item.tags == ["science"]
    assert item.progress_ratio == 0.45 and item.progress_locator_id == "paragraph7"


@pytest.mark.django_db
@pytest.mark.parametrize("fresh_key", [False, True], ids=["existing-job", "new-key"])
def test_existing_readable_import_reuses_owner_copy_without_writes(auth_client, monkeypatch, fresh_key):
    from django.db import connection

    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-import-secret")
    base = {"url": "https://readable.example.org/essay", "saved_via": "manual"}
    idem = "idem-art-copy-01"
    seed = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({**base, "preextracted_content": {
            "title": "Saved copy", "access_state": "public_full",
            "blocks": [{"block_type": "paragraph", "plain_text": "Durable original article prose."}],
        }}),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY=idem, HTTP_X_WORKER_SECRET="fixture-import-secret"),
    )
    assert seed.status_code == 201
    assert seed.json()["library_item"]["import_status"] == "ready"
    lookup_key = "idem-art-copy-02" if fresh_key else idem
    expected_job = None if fresh_key else seed.json()["import_job_id"]
    assert ImportJob.objects.filter(idempotency_key=lookup_key).count() == (0 if fresh_key else 1)
    counts = (LibraryItem.objects.count(), ImportJob.objects.count())
    unknown = auth_client.post(
        "/v1/library/imports/existing-readable",
        data=json.dumps(base), content_type="application/json",
        HTTP_X_READERPOD_API_USER_ID="missing-import-fixture-owner",
        HTTP_X_WORKER_SECRET="fixture-import-secret", HTTP_X_READERPOD_IMPORT_REPLAY="1",
        HTTP_IDEMPOTENCY_KEY=idem,
    )
    assert unknown.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id="missing-import-fixture-owner").exists()

    def read_only(execute, sql, params, many, context):
        assert sql.split()[0].upper() not in {"INSERT", "UPDATE", "DELETE"}
        return execute(sql, params, many, context)

    def lookup(token="tok-alice", payload=base, purpose="1"):
        with connection.execute_wrapper(read_only):
            return auth_client.post(
                "/v1/library/imports/existing-readable",
                data=json.dumps(payload), content_type="application/json",
                **_headers(token, HTTP_IDEMPOTENCY_KEY=lookup_key, HTTP_X_WORKER_SECRET="fixture-import-secret",
                           HTTP_X_READERPOD_IMPORT_REPLAY=purpose),
            )

    article = CanonicalArticle.objects.get(library_items__id=seed.json()["library_item"]["id"])
    content_before = CanonicalArticle.objects.filter(pk=article.pk).values().get()

    def forbid_extraction(*args, **kwargs):
        pytest.fail("existing-save lookup must not invoke extraction or touch object storage")

    monkeypatch.setattr("apps.library.api.mark_import_job_extracted", forbid_extraction)
    monkeypatch.setattr(content_store, "put_text", forbid_extraction)
    monkeypatch.setattr(content_store, "get_text", forbid_extraction)
    monkeypatch.setattr(content_store, "head_object", forbid_extraction)
    monkeypatch.setattr(content_store, "iter_prefix", forbid_extraction)

    hit = lookup()
    assert hit.status_code == 200
    assert hit.json()["deduplicated"] is True
    assert hit.json()["library_item"] == seed.json()["library_item"]
    assert hit.json()["import_job_id"] == expected_job
    assert lookup("tok-bob").status_code == 404
    assert lookup(purpose="").status_code == 404
    assert lookup(payload={**base, "saved_via": "authorized_web"}).status_code == 404
    for replacement in ("other", "Essay", "essay/next", "essay?edition=2", "essay?edition=中文"):
        other_url = "https://readable.example.org/" + replacement
        assert lookup(payload={**base, "url": other_url}).status_code == 404
        assert lookup().json()["library_item"] == seed.json()["library_item"]
    assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == content_before
    # A hit must not survive a version change or leak across readers. Alternate
    # misses and hits to catch both sticky positive and sticky negative caches.
    for version in [2, 1, 7, 255, 1, 4096, 1]:
        CanonicalArticle.objects.filter(pk=article.pk).update(content_version=version)
        for token in ["tok-bob", "tok-alice", "tok-bob"]:
            candidate = lookup(token)
            if token == "tok-alice" and version == 1:
                assert candidate.status_code == 200
                assert candidate.json()["library_item"] == seed.json()["library_item"]
                assert candidate.json()["import_job_id"] == expected_job
            else:
                assert candidate.status_code == 404
        assert (LibraryItem.objects.count(), ImportJob.objects.count()) == counts
    content_store.clear_memory()
    CanonicalArticle.objects.filter(pk=article.pk).update(
        content_json=None,
    )
    assert lookup().status_code == 404
    assert (LibraryItem.objects.count(), ImportJob.objects.count()) == counts


def _build_synthetic_pdf(text: str | None = "Synthetic PDF chapter") -> bytes:
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    ]
    if text is not None:
        stream = f"BT /F1 12 Tf 20 80 Td ({text}) Tj ET".encode("latin-1")
        objects.extend(
            [
                b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 180 120] "
                b"/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
                b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
                b"<< /Length %d >>\nstream\n%b\nendstream" % (len(stream), stream),
            ]
        )
    else:
        objects.append(b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 180 120] >>")

    pdf = b"%PDF-1.4\n"
    offsets: list[int] = []
    for index, obj in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf += b"%d 0 obj\n%b\nendobj\n" % (index, obj)
    xref = len(pdf)
    pdf += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    pdf += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    pdf += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (
        len(objects) + 1,
        xref,
    )
    return pdf


def _build_synthetic_epub(chapter_text: str = "Synthetic EPUB chapter") -> bytes:
    import io
    from zipfile import ZipFile

    buffer = io.BytesIO()
    with ZipFile(buffer, "w") as epub:
        epub.writestr("mimetype", "application/epub+zip")
        epub.writestr(
            "META-INF/container.xml",
            '<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>',
        )
        epub.writestr(
            "book.opf",
            "<package><metadata><title>Fixture Book</title><creator>Ada Author</creator>"
            "<language>en</language></metadata>"
            '<manifest><item id="chapter" href="chapter.xhtml"/></manifest>'
            '<spine><itemref idref="chapter"/></spine></package>',
        )
        epub.writestr(
            "chapter.xhtml",
            f"<html><body><h1>Chapter One</h1><p>{chapter_text}</p></body></html>",
        )
    return buffer.getvalue()


@pytest.mark.django_db
@pytest.mark.parametrize("seed", range(6))
def test_parsed_pdf_epub_keep_exact_library_types_reopen_download_and_owner_isolation(
    auth_client, users, monkeypatch, seed
):
    import hashlib
    from random import Random

    from apps.extended import service
    from apps.extended.models import ExtendedDocument

    # #344. Vary both the imported bytes and the interleaving of the two formats.
    rng = Random(seed)
    suffix = "" if seed == 0 else " " + rng.randbytes(rng.randint(1, 128)).hex()
    pdf_bytes = _build_synthetic_pdf("Synthetic PDF chapter" + suffix)
    epub_bytes = _build_synthetic_epub("Synthetic EPUB chapter" + suffix)

    monkeypatch.setattr(content_store, "_r2_enabled", lambda: False)
    monkeypatch.setattr(content_store, "_local_dir", lambda: None)
    monkeypatch.setattr(service.document_binary_store, "_r2_enabled", lambda: False)
    monkeypatch.setattr(service.document_binary_store, "_memory", {})

    # Ordinary web saves for both Alice and Bob remain untouched throughout.
    alice_web_url = "https://fixture.invalid/alice-ordinary-web"
    alice_web_article = CanonicalArticle.objects.create(
        canonical_url=alice_web_url,
        url_hash=hashlib.sha256(alice_web_url.encode()).hexdigest(),
        source_type=CanonicalArticle.SourceType.WEB,
        source_domain="fixture.invalid",
        title="Alice synthetic web save",
    )
    alice_web_item = LibraryItem.objects.create(
        user=users["alice"], article=alice_web_article, saved_via="authorized_web"
    )

    bob_web_url = "https://fixture.invalid/bob-ordinary-web"
    bob_web_article = CanonicalArticle.objects.create(
        canonical_url=bob_web_url,
        url_hash=hashlib.sha256(bob_web_url.encode()).hexdigest(),
        source_type=CanonicalArticle.SourceType.WEB,
        source_domain="fixture.invalid",
        title="Bob synthetic web save",
    )
    bob_web_item = LibraryItem.objects.create(
        user=users["bob"], article=bob_web_article, saved_via="manual"
    )

    # Unauthenticated callers rejected on upload endpoint.
    assert (
        auth_client.post(
            "/v1/extended/documents/uploads",
            data=json.dumps(
                {
                    "asset_kind": "pdf",
                    "filename": "unauth.pdf",
                    "file_size_bytes": len(pdf_bytes),
                    "sha256": hashlib.sha256(pdf_bytes).hexdigest(),
                }
            ),
            content_type="application/json",
            HTTP_IDEMPOTENCY_KEY="unauth-doc-upload",
        ).status_code
        == 401
    )

    documents: dict[str, dict[str, object]] = {}
    imports = [
        ("pdf", pdf_bytes, "application/pdf"),
        ("epub", epub_bytes, "application/epub+zip"),
    ]
    if seed % 2:
        imports.reverse()
    for kind, payload, expected_mime in imports:
        upload = auth_client.post(
            "/v1/extended/documents/uploads",
            data=json.dumps(
                {
                    "asset_kind": kind,
                    "filename": f"fixture.{kind}",
                    "file_size_bytes": len(payload),
                    "sha256": hashlib.sha256(payload).hexdigest(),
                    "tags": ["Reading", kind],
                }
            ),
            content_type="application/json",
            **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY=f"fixture-document-{kind}"),
        )
        assert upload.status_code == 201
        document_id = upload.json()["document_id"]
        document = ExtendedDocument.objects.get(id=document_id)
        assert document.r2_binary_key.startswith(f"private/{users['alice'].id}/")
        stage = unquote(urlsplit(upload.json()["upload_url"]).path.lstrip("/"))
        assert stage == service.document_upload_key(document)
        assert stage != document.r2_binary_key
        service.document_binary_store.put_bytes(stage, payload)

        complete_endpoint = f"/v1/extended/documents/{document_id}/complete"
        assert auth_client.post(complete_endpoint).status_code == 401
        assert auth_client.post(complete_endpoint, **_headers("tok-bob")).status_code == 404
        first_complete = auth_client.post(complete_endpoint, **_headers("tok-alice"))
        assert first_complete.status_code == 202
        # Retrying /complete is idempotent and does not raise IntegrityError.
        retry_complete = auth_client.post(complete_endpoint, **_headers("tok-alice"))
        assert retry_complete.status_code == 202
        assert retry_complete.json()["article_id"] == first_complete.json()["article_id"]

        document.refresh_from_db()
        assert document.status == ExtendedDocument.Status.READY
        item = LibraryItem.objects.get(user=users["alice"], article=document.article)
        documents[kind] = {
            "document_id": str(document_id),
            "item_id": str(item.id),
            "article": document.article,
            "payload": payload,
            "mime": expected_mime,
        }

    def read_page(token: str, cursor: str | None = None) -> dict:
        params: dict[str, object] = {"limit": 1}
        if cursor:
            params["cursor"] = cursor
        response = auth_client.get("/v1/library/items", params, **_headers(token))
        assert response.status_code == 200
        return response.json()

    # Signed-out list rejected with 401.
    assert auth_client.get("/v1/library/items").status_code == 401
    assert auth_client.get("/v1/library/items", {"source_type": "pdf"}).status_code == 401

    # Alice paginates across all 3 items (PDF, EPUB, ordinary web) with exact types preserved.
    one = read_page("tok-alice")
    assert one["next_cursor"]
    two = read_page("tok-alice", one["next_cursor"])
    assert two["next_cursor"]
    three = read_page("tok-alice", two["next_cursor"])
    assert three["next_cursor"] is None
    alice_items = one["items"] + two["items"] + three["items"]
    assert len(alice_items) == 3
    assert {(row["id"], row["article"]["source_type"], row["saved_via"]) for row in alice_items} == {
        (documents["pdf"]["item_id"], "pdf", "file_import"),
        (documents["epub"]["item_id"], "epub", "file_import"),
        (str(alice_web_item.id), "web", "authorized_web"),
    }

    # Bob sees ONLY his own ordinary web save; filtering for pdf/epub returns empty.
    bob_page = read_page("tok-bob")
    assert bob_page["next_cursor"] is None
    assert [(r["id"], r["article"]["source_type"], r["saved_via"]) for r in bob_page["items"]] == [
        (str(bob_web_item.id), "web", "manual")
    ]
    assert auth_client.get("/v1/library/items", {"source_type": "pdf"}, **_headers("tok-bob")).json()["items"] == []
    assert auth_client.get("/v1/library/items", {"source_type": "epub"}, **_headers("tok-bob")).json()["items"] == []

    # Verify filter, detail, patch, content reopen, asset metadata, and raw asset download for both PDF & EPUB.
    for kind, meta in documents.items():
        item_id = str(meta["item_id"])
        document_id = str(meta["document_id"])
        expected_bytes = meta["payload"]
        expected_mime = str(meta["mime"])

        # Filter by exact source_type
        filtered = auth_client.get(
            "/v1/library/items", {"source_type": kind}, **_headers("tok-alice")
        )
        assert filtered.status_code == 200
        assert [(row["id"], row["article"]["source_type"], row["saved_via"]) for row in filtered.json()["items"]] == [
            (item_id, kind, "file_import")
        ]

        # Single-item detail endpoint
        detail_url = f"/v1/library/items/{item_id}"
        assert auth_client.get(detail_url).status_code == 401
        assert auth_client.get(detail_url, **_headers("tok-bob")).status_code == 404
        detail = auth_client.get(detail_url, **_headers("tok-alice"))
        assert detail.status_code == 200
        detail_body = detail.json()
        assert detail_body["id"] == item_id
        assert detail_body["article"]["source_type"] == kind
        assert detail_body["saved_via"] == "file_import"

        # Content reopen endpoint
        content_url = f"/v1/library/items/{item_id}/content"
        assert auth_client.get(content_url).status_code == 401
        assert auth_client.get(content_url, **_headers("tok-bob")).status_code == 404
        content_resp = auth_client.get(content_url, **_headers("tok-alice"))
        assert content_resp.status_code == 200
        blocks = content_resp.json()["blocks"]
        assert any(block["plain_text"] == f"Synthetic {kind.upper()} chapter{suffix}" for block in blocks)
        first_locator = blocks[0]["locator_id"]
        assert first_locator.startswith(f"{kind}_v1_")

        # PATCH mutation preserves exact source_type & saved_via while rejecting Bob & signed-out
        patch_payload = json.dumps(
            {"is_favorite": True, "progress_ratio": 0.4, "progress_locator_id": first_locator}
        )
        assert auth_client.patch(detail_url, data=patch_payload, content_type="application/json").status_code == 401
        assert (
            auth_client.patch(
                detail_url, data=patch_payload, content_type="application/json", **_headers("tok-bob")
            ).status_code
            == 404
        )
        patched = auth_client.patch(
            detail_url, data=patch_payload, content_type="application/json", **_headers("tok-alice")
        )
        assert patched.status_code == 200
        patched_body = patched.json()
        assert patched_body["is_favorite"] is True
        assert patched_body["progress_locator_id"] == first_locator
        assert patched_body["article"]["source_type"] == kind
        assert patched_body["saved_via"] == "file_import"

        # Asset metadata & signed URLs endpoint
        asset_url = f"/v1/extended/documents/{document_id}"
        assert auth_client.get(asset_url).status_code == 401
        assert auth_client.get(asset_url, **_headers("tok-bob")).status_code == 404
        asset = auth_client.get(asset_url, **_headers("tok-alice"))
        assert asset.status_code == 200
        asset_body = asset.json()
        assert asset_body["asset_kind"] == kind
        assert asset_body["drm_status"] == "drm_free"
        assert f"private/{users['alice'].id}/" in asset_body["signed_binary_url"]
        if kind == "epub":
            assert asset_body["signed_locator_map_url"] is not None
            assert f"private/{users['alice'].id}/" in asset_body["signed_locator_map_url"]

        # Original PDF / EPUB asset binary download endpoint
        download_url = f"/v1/extended/documents/{document_id}/download"
        assert auth_client.get(download_url).status_code == 401
        assert auth_client.get(download_url, **_headers("tok-bob")).status_code == 404
        download = auth_client.get(download_url, **_headers("tok-alice"))
        assert download.status_code == 200
        assert download.content == expected_bytes
        assert download["Content-Type"] == expected_mime
        assert "private" in download["Cache-Control"] and "no-store" in download["Cache-Control"]
        assert download["X-Content-Type-Options"] == "nosniff"
        assert download["X-ReaderPod-Source-Type"] == kind

        # Defense-in-depth: even if a corrupt LibraryItem pointed Bob at Alice's private file article,
        # list, detail, patch, and content endpoints MUST refuse Bob.
        corrupt_bob_item = LibraryItem.objects.create(
            user=users["bob"], article=meta["article"], saved_via="file_import"
        )
        try:
            bob_list_ids = [
                row["id"]
                for row in auth_client.get("/v1/library/items", **_headers("tok-bob")).json()["items"]
            ]
            assert str(corrupt_bob_item.id) not in bob_list_ids
            assert (
                auth_client.get(f"/v1/library/items/{corrupt_bob_item.id}", **_headers("tok-bob")).status_code
                == 404
            )
            assert (
                auth_client.patch(
                    f"/v1/library/items/{corrupt_bob_item.id}",
                    data=json.dumps({"is_favorite": True}),
                    content_type="application/json",
                    **_headers("tok-bob"),
                ).status_code
                == 404
            )
            assert (
                auth_client.get(
                    f"/v1/library/items/{corrupt_bob_item.id}/content", **_headers("tok-bob")
                ).status_code
                == 404
            )
        finally:
            corrupt_bob_item.delete()

    # Two-owner identical-file isolation: Bob uploading identical PDF bytes gets his own isolated copy.
    bob_upload = auth_client.post(
        "/v1/extended/documents/uploads",
        data=json.dumps(
            {
                "asset_kind": "pdf",
                "filename": "bob-copy.pdf",
                "file_size_bytes": len(pdf_bytes),
                "sha256": hashlib.sha256(pdf_bytes).hexdigest(),
            }
        ),
        content_type="application/json",
        **_headers("tok-bob", HTTP_IDEMPOTENCY_KEY="fixture-document-bob-pdf"),
    )
    assert bob_upload.status_code == 201
    bob_doc_id = bob_upload.json()["document_id"]
    assert bob_doc_id != documents["pdf"]["document_id"]
    bob_doc = ExtendedDocument.objects.get(id=bob_doc_id)
    assert bob_doc.r2_binary_key.startswith(f"private/{users['bob'].id}/")
    service.document_binary_store.put_bytes(service.document_upload_key(bob_doc), pdf_bytes)
    assert auth_client.post(f"/v1/extended/documents/{bob_doc_id}/complete", **_headers("tok-bob")).status_code == 202
    assert auth_client.get(f"/v1/extended/documents/{bob_doc_id}/download", **_headers("tok-alice")).status_code == 404
    bob_dl = auth_client.get(f"/v1/extended/documents/{bob_doc_id}/download", **_headers("tok-bob"))
    assert bob_dl.status_code == 200 and bob_dl.content == pdf_bytes

    # Ordinary web saves for Alice and Bob remain unchanged.
    alice_web_detail = auth_client.get(f"/v1/library/items/{alice_web_item.id}", **_headers("tok-alice"))
    assert alice_web_detail.status_code == 200
    assert alice_web_detail.json()["article"]["source_type"] == "web"
    assert alice_web_detail.json()["saved_via"] == "authorized_web"
    bob_web_detail = auth_client.get(f"/v1/library/items/{bob_web_item.id}", **_headers("tok-bob"))
    assert bob_web_detail.status_code == 200
    assert bob_web_detail.json()["article"]["source_type"] == "web"
    assert bob_web_detail.json()["saved_via"] == "manual"


@pytest.mark.django_db
def test_scanned_pdf_fallback_and_openapi_file_import_contract(auth_client, users, monkeypatch):
    import hashlib

    from apps.extended import service
    from apps.extended.models import ExtendedDocument

    monkeypatch.setattr(content_store, "_r2_enabled", lambda: False)
    monkeypatch.setattr(content_store, "_local_dir", lambda: None)
    monkeypatch.setattr(service.document_binary_store, "_r2_enabled", lambda: False)
    monkeypatch.setattr(service.document_binary_store, "_memory", {})

    # 1. Scanned (image-only) PDF still preserves exact source_type=pdf, saved_via=file_import, and intact binary.
    scanned_pdf = _build_synthetic_pdf(text=None)
    up = auth_client.post(
        "/v1/extended/documents/uploads",
        data=json.dumps(
            {
                "asset_kind": "pdf",
                "filename": 'scanned "notes";v1.pdf',
                "file_size_bytes": len(scanned_pdf),
                "sha256": hashlib.sha256(scanned_pdf).hexdigest(),
            }
        ),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="fixture-scanned-pdf"),
    )
    assert up.status_code == 201
    doc_id = up.json()["document_id"]
    doc = ExtendedDocument.objects.get(id=doc_id)
    stage = unquote(urlsplit(up.json()["upload_url"]).path.lstrip("/"))
    assert stage == service.document_upload_key(doc)
    service.document_binary_store.put_bytes(stage, scanned_pdf)
    comp = auth_client.post(f"/v1/extended/documents/{doc_id}/complete", **_headers("tok-alice"))
    assert comp.status_code == 202
    assert comp.json()["status"] == "fallback_original_only"
    assert comp.json()["has_text_layer"] is False

    doc.refresh_from_db()
    item = LibraryItem.objects.get(user=users["alice"], article=doc.article)
    detail = auth_client.get(f"/v1/library/items/{item.id}", **_headers("tok-alice"))
    assert detail.status_code == 200
    assert detail.json()["article"]["source_type"] == "pdf"
    assert detail.json()["saved_via"] == "file_import"
    assert detail.json()["import_status"] == "fallback"

    content = auth_client.get(f"/v1/library/items/{item.id}/content", **_headers("tok-alice"))
    assert content.status_code == 200
    assert content.json()["blocks"] == []

    dl = auth_client.get(f"/v1/extended/documents/{doc_id}/download", **_headers("tok-alice"))
    assert dl.status_code == 200
    assert dl.content == scanned_pdf
    assert dl["Content-Type"] == "application/pdf"
    assert 'filename="scanned notesv1.pdf"' in dl["Content-Disposition"]

    # 2. URL import endpoint still rejects saved_via=file_import (only document upload pipeline sets it).
    forged = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": "https://example.org/not-a-file", "saved_via": "file_import"}),
        content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="forged-file-import-01"),
    )
    assert forged.status_code == 422

    # 3. OpenAPI schema advertises pdf/epub/file_import and detail/download endpoints accurately.
    schema = auth_client.get("/v1/openapi.json").json()
    assert "get" in schema["paths"]["/v1/library/items/{item_id}"]
    assert "get" in schema["paths"]["/v1/extended/documents/{document_id}/download"]
    article_source_enum = schema["components"]["schemas"]["ArticleSummarySchema"]["properties"][
        "source_type"
    ]["enum"]
    assert "pdf" in article_source_enum and "epub" in article_source_enum
    saved_via_enum = schema["components"]["schemas"]["LibraryItemSchema"]["properties"][
        "saved_via"
    ]["enum"]
    assert "file_import" in saved_via_enum
    import_req_saved_via = schema["components"]["schemas"]["ImportRequestSchema"]["properties"][
        "saved_via"
    ]["enum"]
    assert "file_import" not in import_req_saved_via


@pytest.mark.django_db
def test_list_library_items_defers_content_json_and_pushes_down_sql_pagination(auth_client, users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext
    from django.utils import timezone

    alice = users["alice"]
    now = timezone.now()
    large_body = {
        "schema_version": 1,
        "blocks": [{"locator_id": "blk_1", "block_type": "paragraph", "plain_text": "body " * 512}],
    }

    created_items: list[LibraryItem] = []
    for idx in range(12):
        published_at = None if idx % 4 == 0 else now - timedelta(days=idx + 1)
        duration_seconds = 0 if idx == 1 else (idx * 90 if idx % 3 == 0 else None)
        article = CanonicalArticle.objects.create(
            source_type="podcast" if duration_seconds is not None else "web",
            canonical_url=f"https://perf.example.com/articles/{idx}",
            url_hash=f"perf_hash_{idx:054d}",
            source_domain="perf.example.com",
            title=f"Perf Article {idx}",
            authors=[f"Author {idx}"],
            published_at=published_at,
            word_count=300 + idx * 150,
            duration_seconds=duration_seconds,
            content_json=large_body,
        )
        item = LibraryItem.objects.create(
            user=alice,
            article=article,
            state="queue",
            queue_order=float(100 - idx * 5),
            is_pinned=(idx in {2, 9}),
            tags=["perf", f"batch-{idx % 3}"],
            note=f"note-{idx}",
        )
        # Ensure distinct saved_at timestamps for deterministic ordering comparison.
        LibraryItem.objects.filter(pk=item.pk).update(saved_at=now - timedelta(minutes=idx))
        item.refresh_from_db()
        created_items.append(item)

    def _py_expected_ids(sort_mode: str) -> list[str]:
        def _est_min(art: CanonicalArticle) -> float:
            if art.duration_seconds is not None:
                return art.duration_seconds / 60.0
            return art.word_count / 225.0

        rows = list(created_items)
        if sort_mode == "manual":
            rows.sort(key=lambda i: (not i.is_pinned, i.queue_order, -i.saved_at.timestamp(), i.id))
        elif sort_mode == "date_added":
            rows.sort(key=lambda i: (not i.is_pinned, -i.saved_at.timestamp(), i.id))
        elif sort_mode == "length":
            rows.sort(key=lambda i: (not i.is_pinned, _est_min(i.article), -i.saved_at.timestamp(), i.id))
        elif sort_mode == "publish_date":
            rows.sort(
                key=lambda i: (
                    not i.is_pinned,
                    i.article.published_at is None,
                    -(i.article.published_at.timestamp()) if i.article.published_at else 0.0,
                    -i.saved_at.timestamp(),
                    i.id,
                )
            )
        return [str(i.id) for i in rows]

    for sort_mode in ("manual", "date_added", "length", "publish_date"):
        collected_ids: list[str] = []
        cursor = None
        pages = 0
        while True:
            url = f"/v1/library/items?sort={sort_mode}&limit=5"
            if cursor:
                url += f"&cursor={cursor}"
            with CaptureQueriesContext(connection) as ctx:
                resp = auth_client.get(url, **_headers("tok-alice"))
            assert resp.status_code == 200, resp.content
            assert len(ctx.captured_queries) == 1, (
                f"Expected 1 SQL query for sort={sort_mode}, got {len(ctx.captured_queries)}: {ctx.captured_queries}"
            )
            sql_lower = ctx.captured_queries[0]["sql"].lower()
            assert "content_json" not in sql_lower, f"content_json must be deferred: {sql_lower}"
            assert "limit" in sql_lower, f"SQL LIMIT must be pushed down: {sql_lower}"
            payload = resp.json()
            collected_ids.extend(row["id"] for row in payload["items"])
            cursor = payload["next_cursor"]
            pages += 1
            if cursor is None:
                break
        assert pages == 3
        assert collected_ids == _py_expected_ids(sort_mode), f"Sort order mismatch for {sort_mode}"

    # Python-only filters (tag / q / max_minutes) still defer content_json with 1 SQL query.
    for query_string in ("tag=batch-1", "q=Perf+Article+3", "max_minutes=3"):
        with CaptureQueriesContext(connection) as ctx:
            resp = auth_client.get(f"/v1/library/items?{query_string}", **_headers("tok-alice"))
        assert resp.status_code == 200
        assert len(ctx.captured_queries) == 1
        assert "content_json" not in ctx.captured_queries[0]["sql"].lower()

    # Single-item detail endpoint also defers content_json with 1 SQL query.
    with CaptureQueriesContext(connection) as ctx:
        detail = auth_client.get(f"/v1/library/items/{created_items[0].id}", **_headers("tok-alice"))
    assert detail.status_code == 200
    assert len(ctx.captured_queries) == 1
    assert "content_json" not in ctx.captured_queries[0]["sql"].lower()
