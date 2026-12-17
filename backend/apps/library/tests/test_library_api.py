import json
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from threading import Barrier
from urllib.parse import unquote, urlsplit

import pytest
from django.db import connection, connections
from django.test import Client

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.models import ImportJob, LibraryOriginAttempt, TranscriptDocument
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import build_r2_content_key, content_store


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


@pytest.mark.django_db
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
def test_existing_readable_import_reuses_owner_copy_without_writes(auth_client, monkeypatch):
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

    def lookup(token="tok-alice", payload=base, purpose="1"):
        return auth_client.post(
            "/v1/library/imports/existing-readable",
            data=json.dumps(payload), content_type="application/json",
            **_headers(token, HTTP_IDEMPOTENCY_KEY=idem, HTTP_X_WORKER_SECRET="fixture-import-secret",
                       HTTP_X_READERPOD_IMPORT_REPLAY=purpose),
        )

    article = CanonicalArticle.objects.get(library_items__id=seed.json()["library_item"]["id"])
    content_before = CanonicalArticle.objects.filter(pk=article.pk).values().get()

    def forbid_extraction(*args, **kwargs):
        pytest.fail("existing-save lookup must not invoke extraction")

    monkeypatch.setattr("apps.library.api.mark_import_job_extracted", forbid_extraction)

    hit = lookup()
    assert hit.status_code == 200
    assert hit.json()["deduplicated"] is True
    assert hit.json()["library_item"] == seed.json()["library_item"]
    assert hit.json()["import_job_id"] == seed.json()["import_job_id"]
    assert lookup("tok-bob").status_code == 404
    assert lookup(purpose="").status_code == 404
    assert lookup(payload={**base, "saved_via": "authorized_web"}).status_code == 404
    assert lookup(payload={**base, "url": "https://readable.example.org/other"}).status_code == 404
    assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == content_before
    # Stale stored Markdown edition must not be replayed as a current readable copy.
    CanonicalArticle.objects.filter(pk=article.pk).update(content_version=2)
    assert lookup().status_code == 404
    CanonicalArticle.objects.filter(pk=article.pk).update(content_version=1)
    assert lookup().status_code == 200
    content_store.clear_memory()
    CanonicalArticle.objects.filter(pk=article.pk).update(
        content_json=None,
    )
    assert lookup().status_code == 404
    assert (LibraryItem.objects.count(), ImportJob.objects.count()) == counts


@pytest.mark.django_db
def test_same_key_transient_public_import_reuses_original_job_and_item(auth_client, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "retry-import-fixture-secret")
    headers = _headers(
        "tok-alice", HTTP_IDEMPOTENCY_KEY="idem-recover-public-01",
        HTTP_X_WORKER_SECRET="retry-import-fixture-secret",
    )
    base = {"url": "https://retry.example.org/essay", "saved_via": "manual"}

    def submit(extraction):
        return auth_client.post(
            "/v1/library/imports",
            data=json.dumps({**base, "preextracted_content": extraction}),
            content_type="application/json",
            **headers,
        )

    def timed_out(*args, **kwargs):
        raise TimeoutError("synthetic upstream timeout")

    with monkeypatch.context() as first_attempt:
        first_attempt.delenv("PYTEST_CURRENT_TEST", raising=False)
        first_attempt.setattr("apps.library.api.mark_import_job_extracted", timed_out)
        failed = auth_client.post(
            "/v1/library/imports", data=json.dumps(base), content_type="application/json", **headers,
        )
    assert failed.status_code == 201
    first = failed.json()
    item_id = first["library_item"]["id"]
    job_id = first["import_job_id"]
    assert first["library_item"]["import_status"] == "failed"
    failed_job = ImportJob.objects.get(id=job_id)
    assert failed_job.status == ImportJob.Status.FAILED
    assert failed_job.error_category == "TimeoutError"
    counts = (LibraryItem.objects.count(), ImportJob.objects.count())
    assert auth_client.get(f"/v1/library/items/{item_id}/content", **headers).status_code == 404

    success = submit({
        "title": "Synthetic transient article", "access_state": "public_full",
        "blocks": [{"block_type": "paragraph", "plain_text": "Original synthetic article prose after the timeout."}],
    })
    assert success.status_code == 200
    replay = success.json()
    assert replay["deduplicated"] is True
    assert replay["import_job_id"] == job_id
    assert replay["library_item"]["id"] == item_id
    assert replay["library_item"]["import_status"] == "ready"
    job = ImportJob.objects.get(id=job_id)
    assert job.status == ImportJob.Status.COMPLETED
    assert not job.error_category
    assert (LibraryItem.objects.count(), ImportJob.objects.count()) == counts

    verified = auth_client.post(
        "/v1/library/imports/existing-readable", data=json.dumps(base),
        content_type="application/json", HTTP_X_READERPOD_IMPORT_REPLAY="1", **headers,
    )
    assert verified.status_code == 200
    assert verified.json()["library_item"]["id"] == item_id
    content = auth_client.get(f"/v1/library/items/{item_id}/content", **headers)
    assert content.status_code == 200
    assert any("Original synthetic article prose" in b["plain_text"] for b in content.json()["blocks"])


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
def test_parsed_pdf_epub_keep_exact_library_types_reopen_download_and_owner_isolation(
    auth_client, users, monkeypatch
):
    import hashlib

    from apps.extended import service
    from apps.extended.models import ExtendedDocument

    pdf_bytes = _build_synthetic_pdf("Synthetic PDF chapter")
    epub_bytes = _build_synthetic_epub("Synthetic EPUB chapter")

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
    for kind, payload, expected_mime in (
        ("pdf", pdf_bytes, "application/pdf"),
        ("epub", epub_bytes, "application/epub+zip"),
    ):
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
        assert any(block["plain_text"] == f"Synthetic {kind.upper()} chapter" for block in blocks)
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


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("concurrent", [False, True], ids=["durable-replay", "postgresql-concurrency"])
def test_origin_attempt_is_single(auth_client, users, monkeypatch, concurrent):
    if concurrent and connection.vendor != "postgresql":
        pytest.skip("independent PostgreSQL connections are required")
    monkeypatch.setenv("WORKER_SHARED_SECRET", "synthetic-origin-attempt-secret")
    body = {"url": "https://example.org/synthetic/slow", "saved_via": "manual"}
    barrier = Barrier(2, timeout=5)

    def claim(key):
        try:
            if concurrent:
                barrier.wait()
            response = Client().post(
                "/v1/library/imports/origin-attempt", body, content_type="application/json",
                **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY=key, HTTP_X_WORKER_SECRET="synthetic-origin-attempt-secret"),
            )
            return key, response.status_code, response.json()
        finally:
            if concurrent:
                connections.close_all()

    keys = ["fixture-attempt-1", "fixture-attempt-2"]
    if concurrent:
        with ThreadPoolExecutor(max_workers=2) as executor:
            futures = [executor.submit(claim, key) for key in keys]
            attempts = [future.result(timeout=10) for future in futures]
    else:
        attempts = [claim(key) for key in keys]
    assert sorted(status for _, status, _ in attempts) == [201, 503]
    assert LibraryOriginAttempt.objects.filter(user=users["alice"]).count() == 1
    key, _, grant = next(x for x in attempts if x[1] == 201)
    attempt_id = grant["attempt_id"]
    secret_headers = {"HTTP_X_WORKER_SECRET": "synthetic-origin-attempt-secret", "HTTP_IDEMPOTENCY_KEY": key}
    attempt_headers = {**secret_headers, "HTTP_X_READERPOD_EDGE_ORIGIN_ATTEMPT": attempt_id}

    def forbid_origin(*args, **kwargs):
        pytest.fail("Django must not fetch a source after Edge owns the attempt")

    monkeypatch.setattr("apps.library.import_processing.ContentExtractionService.extract", forbid_origin)
    invalid = auth_client.post(
        "/v1/library/imports", body, content_type="application/json", **_headers("tok-bob", **attempt_headers),
    )
    assert invalid.status_code == 400
    assert not ImportJob.objects.exists()
    mismatch = auth_client.post(
        "/v1/library/imports", {**body, "url": "https://example.org/synthetic/wrong"},
        content_type="application/json", **_headers("tok-alice", **attempt_headers),
    )
    assert mismatch.status_code == 400
    failed = auth_client.post(
        "/v1/library/imports", body, content_type="application/json", **_headers("tok-alice", **attempt_headers),
    )
    assert failed.status_code == 201
    receipt = failed.json()
    assert receipt["library_item"]["import_status"] == "failed"
    prose = {
        "access_state": "public_full", "title": "Late synthetic article",
        "blocks": [{"block_type": "paragraph", "plain_text": "Synthetic late content from the original admitted attempt."}],
    }
    recovered = auth_client.post(
        "/v1/library/imports", {**body, "preextracted_content": prose}, content_type="application/json",
        **_headers("tok-alice", **attempt_headers),
    )
    assert recovered.status_code == 200
    assert recovered.json()["import_job_id"] == receipt["import_job_id"]
    assert recovered.json()["library_item"]["id"] == receipt["library_item"]["id"]
    assert recovered.json()["library_item"]["import_status"] == "ready"
    stale = {**prose, "blocks": [{"block_type": "paragraph", "plain_text": "Do not overwrite."}]}
    again = auth_client.post(
        "/v1/library/imports", {**body, "preextracted_content": stale}, content_type="application/json",
        **_headers("tok-alice", **attempt_headers),
    )
    assert again.status_code == 200
    content = auth_client.get(
        f'/v1/library/items/{receipt["library_item"]["id"]}/content', **_headers("tok-alice")
    )
    assert content.status_code == 200
    assert content.json()["blocks"][0]["plain_text"] == prose["blocks"][0]["plain_text"]
    assert ImportJob.objects.count() == LibraryItem.objects.count() == 1

    other_owner = auth_client.post(
        "/v1/library/imports/origin-attempt", body, content_type="application/json",
        **_headers("tok-bob", **secret_headers),
    )
    assert other_owner.status_code == 201
    assert other_owner.json()["attempt_id"] != attempt_id


@pytest.mark.django_db
@pytest.mark.parametrize("path", ["/v1/library/imports/origin-attempt", "/v1/library/imports"])
def test_legacy_key_conflict_does_not_reserve_other_url(auth_client, users, monkeypatch, path):
    secret = "synthetic-origin-attempt-secret"
    monkeypatch.setenv("WORKER_SHARED_SECRET", secret)
    old_url = "https://example.org/synthetic/legacy"
    new_url = "https://example.org/synthetic/unrelated"
    old_key = "synthetic-legacy-key"
    ImportJob.objects.create(user=users["alice"], submitted_url=old_url, idempotency_key=old_key)
    body = {"url": new_url, "saved_via": "manual"}
    rejected = auth_client.post(
        path, body, content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY=old_key, HTTP_X_WORKER_SECRET=secret),
    )
    assert rejected.status_code == 409
    assert not LibraryOriginAttempt.objects.filter(user=users["alice"]).exists()
    fresh = auth_client.post(
        "/v1/library/imports/origin-attempt", body, content_type="application/json",
        **_headers("tok-alice", HTTP_IDEMPOTENCY_KEY="synthetic-valid-new-key", HTTP_X_WORKER_SECRET=secret),
    )
    assert fresh.status_code == 201


@pytest.mark.django_db
@pytest.mark.parametrize("first_is_django", [False, True], ids=["edge-first", "django-first"])
def test_edge_and_direct_public_import_share_origin_grant(auth_client, users, monkeypatch, first_is_django):
    secret = "synthetic-origin-attempt-secret"
    monkeypatch.setenv("WORKER_SHARED_SECRET", secret)
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    body = {"url": "https://example.org/synthetic/single-source", "saved_via": "manual"}
    direct = "/v1/library/imports"
    edge = direct + "/origin-attempt"
    edge_headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="synthetic-edge-key", HTTP_X_WORKER_SECRET=secret)
    direct_headers = _headers("tok-alice", HTTP_IDEMPOTENCY_KEY="synthetic-direct-key")
    origin_calls = []

    def mock_source(*, article, item, job, allow_origin):
        assert allow_origin
        origin_calls.append(article.canonical_url)
        if first_is_django:
            competing = auth_client.post(edge, body, content_type="application/json", **edge_headers)
            assert competing.status_code == 503
            assert not competing.json().get("attempt_id")
        item.import_status = LibraryItem.ImportStatus.READY
        item.save(update_fields=["import_status"])
        job.status = ImportJob.Status.COMPLETED
        job.save(update_fields=["status"])

    monkeypatch.setattr("apps.library.api.mark_import_job_extracted", mock_source)
    if first_is_django:
        first = auth_client.post(direct, body, content_type="application/json", **direct_headers)
        assert first.status_code == 201
        initial_receipt = first.json()
        assert origin_calls == [body["url"]]
        edge_replay = auth_client.post(edge, body, content_type="application/json", **edge_headers)
        assert edge_replay.status_code == 200
        assert edge_replay.json()["import_job_id"] == initial_receipt["import_job_id"]
    else:
        claim = auth_client.post(edge, body, content_type="application/json", **edge_headers)
        assert claim.status_code == 201
        waiting = auth_client.post(direct, body, content_type="application/json", **direct_headers)
        assert waiting.status_code == 503
        assert waiting["Retry-After"] == "3"
        assert not origin_calls
        edge_body = {
            **body,
            "preextracted_content": {
                "access_state": "public_full",
                "blocks": [{"block_type": "paragraph", "plain_text": "Body acquired by Edge from a synthetic fixture."}],
            },
        }
        finished = auth_client.post(
            direct, edge_body, content_type="application/json",
            HTTP_X_READERPOD_EDGE_ORIGIN_ATTEMPT=claim.json()["attempt_id"], **edge_headers,
        )
        assert finished.status_code == 201
        initial_receipt = finished.json()

    replay = auth_client.post(direct, body, content_type="application/json", **direct_headers)
    assert replay.status_code == 200
    assert replay.json()["import_job_id"] == initial_receipt["import_job_id"]
    assert replay.json()["library_item"]["id"] == initial_receipt["library_item"]["id"]
    assert len(origin_calls) == (1 if first_is_django else 0)
    assert LibraryOriginAttempt.objects.filter(user=users["alice"]).count() == 1
    assert ImportJob.objects.filter(user=users["alice"]).count() == 1
    assert LibraryItem.objects.filter(user=users["alice"]).count() == 1


@pytest.mark.django_db
def test_trusted_body_without_grant_cannot_hijack_pending_origin(auth_client, users, monkeypatch):
    secret = "synthetic-trusted-body-secret"
    monkeypatch.setenv("WORKER_SHARED_SECRET", secret)
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    url = "https://example.org/synthetic/original-claim"
    other_url = "https://example.org/synthetic/wrong-claim"
    key = "synthetic-trusted-hijack-owner"
    headers = _headers("tok-alice", HTTP_X_WORKER_SECRET=secret, HTTP_IDEMPOTENCY_KEY=key)
    owner = auth_client.post(
        "/v1/library/imports/origin-attempt", {"url": url, "saved_via": "manual"},
        content_type="application/json", **headers,
    )
    assert owner.status_code == 201
    owner_attempt = owner.json()["attempt_id"]
    body = {"url": url, "saved_via": "manual", "preextracted_content": {
        "access_state": "public_full",
        "blocks": [{"block_type": "paragraph", "plain_text": "Successful result from the admitted synthetic request."}],
    }}
    conflicting = auth_client.post(
        "/v1/library/imports", {**body, "url": other_url}, content_type="application/json", **headers,
    )
    assert conflicting.status_code == 409
    for client_key in (key, "synthetic-trusted-different-key"):
        waiter_headers = {**headers, "HTTP_IDEMPOTENCY_KEY": client_key}
        waiting = auth_client.post("/v1/library/imports", body, content_type="application/json", **waiter_headers)
        assert waiting.status_code == 503
        assert waiting["Retry-After"] == "3"
    alias_waiting = auth_client.post(
        "/v1/library/imports", {**body, "original_url": other_url}, content_type="application/json",
        **{**headers, "HTTP_IDEMPOTENCY_KEY": "synthetic-do-not-bypass-canonical"},
    )
    assert alias_waiting.status_code == 503
    assert not ImportJob.objects.filter(user=users["alice"]).exists()
    assert not LibraryItem.objects.filter(user=users["alice"]).exists()
    assert list(LibraryOriginAttempt.objects.filter(user=users["alice"]).values_list("idempotency_key", flat=True)) == [key]

    completed = auth_client.post(
        "/v1/library/imports", body, content_type="application/json",
        HTTP_X_READERPOD_EDGE_ORIGIN_ATTEMPT=owner_attempt, **headers,
    )
    assert completed.status_code == 201
    correct = completed.json()
    assert correct["library_item"]["import_status"] == "ready"
    assert ImportJob.objects.filter(user=users["alice"]).count() == 1
    assert LibraryItem.objects.filter(user=users["alice"]).count() == 1
    content = auth_client.get(
        f'/v1/library/items/{correct["library_item"]["id"]}/content', **_headers("tok-alice"),
    )
    assert content.status_code == 200
    assert content.json()["blocks"][0]["plain_text"] == body["preextracted_content"]["blocks"][0]["plain_text"]


@pytest.mark.django_db
def test_trusted_body_first_binds_submitted_alias_and_replays_receipt(auth_client, users, monkeypatch):
    secret = "synthetic-trusted-cache-secret"
    monkeypatch.setenv("WORKER_SHARED_SECRET", secret)
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    raw = "https://example.org/synthetic/submitted-url"
    final = "https://example.org/synthetic/resolved-url"
    first = auth_client.post(
        "/v1/library/imports",
        {"url": final, "original_url": raw, "saved_via": "manual", "preextracted_content": {
            "access_state": "public_full",
            "blocks": [{"block_type": "paragraph", "plain_text": "Verified cached body for a synthetic resolved article."}],
        }},
        content_type="application/json",
        **_headers("tok-alice", HTTP_X_WORKER_SECRET=secret, HTTP_IDEMPOTENCY_KEY="synthetic-cache-first"),
    )
    assert first.status_code == 201
    competing = auth_client.post(
        "/v1/library/imports/origin-attempt", {"url": raw, "saved_via": "manual"}, content_type="application/json",
        **_headers("tok-alice", HTTP_X_WORKER_SECRET=secret, HTTP_IDEMPOTENCY_KEY="synthetic-cache-later"),
    )
    assert competing.status_code == 200
    assert competing.json()["import_job_id"] == first.json()["import_job_id"]
    assert competing.json()["library_item"]["id"] == first.json()["library_item"]["id"]
    assert LibraryOriginAttempt.objects.filter(user=users["alice"]).count() == 1
