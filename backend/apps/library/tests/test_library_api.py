import json
from datetime import UTC, datetime, timedelta

import pytest
from django.test import Client

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.models import ImportJob, TranscriptDocument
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
@pytest.mark.parametrize(
    ("push", "pull"),
    [("/v1/sync", "/v1/sync/sync"), ("/v1/sync/sync", "/v1/sync")],
)
def test_root_sync_queue_retry_and_second_device(auth_client, users, push, pull):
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
    for prefix in (push, pull):
        assert phone.post(f"{prefix}/push", data={}, content_type="application/json").status_code == 401
        assert phone.get(f"{prefix}/pull", second_query).status_code == 401
        assert phone.get(f"{prefix}/snapshot", {"entity_type": "library_item"}).status_code == 401

    def write(prefix, token, mutation_id, state):
        response = phone.post(
            f"{prefix}/push",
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
    assert write(push, "tok-bob", mutation, "archive")["status"] == "rejected"
    original = write(push, "tok-alice", mutation, "archive")
    assert original["status"] == "applied"
    item.refresh_from_db()
    first_archive = item.archived_at
    assert first_archive is not None
    # Simulate a dropped acknowledgement: retry the *same* command via the other route.
    retry = write(pull, "tok-alice", mutation, "archive")
    assert retry["status"] == "duplicate_ignored"
    assert retry["server_seq"] == original["server_seq"]
    item.refresh_from_db()
    assert item.archived_at == first_archive
    refreshed = phone.get("/v1/library/items", {"state": "archive"}, **alice)
    assert [row["id"] for row in refreshed.json()["items"]] == [str(item.id)]
    first_page = tablet.get(f"{pull}/pull", second_query, **alice).json()
    assert [(row["entity_id"], row["payload"]["state"]) for row in first_page["changes"]] == [
        (str(item.id), "archive")
    ]
    snap = tablet.get(f"{pull}/snapshot", {"entity_type": "library_item"}, **alice)
    assert [row["state"] for row in snap.json()["items"]] == ["archive"]
    assert tablet.get(f"{pull}/pull", second_query, **_headers("tok-bob")).json()["changes"] == []
    second_query["cursor"] = first_page["next_cursor"]
    assert tablet.get(f"{pull}/pull", second_query, **alice).json()["changes"] == []
    requeue = write(push, "tok-alice", "a1a1a1a1-abcd-41aa-addd-000000000002", "queue")
    assert requeue["status"] == "applied"
    assert write(push, "tok-alice", mutation, "archive")["status"] == "duplicate_ignored"
    final = tablet.get(f"{pull}/pull", second_query, **alice).json()["changes"]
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
    content_store.clear_memory()
    CanonicalArticle.objects.filter(pk=article.pk).update(
        content_json=None,
    )
    assert lookup().status_code == 404
    assert (LibraryItem.objects.count(), ImportJob.objects.count()) == counts


@pytest.mark.parametrize(
    ("url", "state", "reason", "expected_state", "expected_reason"),
    [
        ("https://www.scmp.com/news/example", "paywall_preview", "paywall_allowlist_handoff",
         "fetch_failed", "article_public_access_unverified"),
        ("https://www.wsj.com/articles/example", "paywall_preview", None,
         "fetch_failed", "article_public_access_unverified"),
        ("https://www.scmp.com/news/example", "paywall_preview", "publisher_restricted",
         "fetch_failed", "publisher_restricted"),
        ("https://www.ft.com/content/example", "paywall_preview", None,
         "paywall_preview", "owner_paywall_policy"),
        ("https://www.scmp.com/news/example", "public_full", None, "public_full", None),
    ],
)
def test_saved_article_projects_policy_without_inventing_origin_restriction(
    url, state, reason, expected_state, expected_reason,
):
    from apps.library.api import _serialize_article

    article = CanonicalArticle(
        canonical_url=url,
        source_domain=url.split("/")[2],
        title="Synthetic saved article",
        access_state=state,
        fallback_reason=reason,
        content_json={"blocks": [{"plain_text": "Previously stored bytes."}]},
    )

    result = _serialize_article(article)

    assert (result.access_state, result.fallback_reason) == (expected_state, expected_reason)
    assert (article.access_state, article.fallback_reason) == (state, reason)
    assert article.content_json == {"blocks": [{"plain_text": "Previously stored bytes."}]}
