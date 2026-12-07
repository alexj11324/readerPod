import io
import json
import xml.etree.ElementTree as ET
import zipfile
from datetime import timedelta
from uuid import uuid4

import pytest
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.extraction.models import TranscriptDocument
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import build_r2_content_key, content_store
from apps.sync.models import (
    EntitlementEvent,
    ErasureRequest,
    ExportJob,
    Highlight,
    ListeningProgress,
    Note,
    ReadingHistoryEvent,
    SyncChangeLog,
    SyncCursor,
)
from apps.sync.service import export_archive_store


def _auth(token: str, **extra: str) -> dict[str, str]:
    headers = {"Authorization": f"Bearer {token}"}
    headers.update(extra)
    return headers


def _seed_library_item(
    user: UserProfile,
    *,
    title: str = "Deep Work Essay",
    url: str = "https://example.com/deep-work",
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    tags: list[str] | None = None,
) -> tuple[CanonicalArticle, LibraryItem]:
    owner = user if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else None
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=url,
        url_hash=uuid4().hex + uuid4().hex,
        visibility_zone=visibility_zone,
        owner_user=owner,
        source_domain="example.com",
        title=title,
        authors=["Cal Newport"],
        detected_language="en",
    )
    key = build_r2_content_key(
        article_id=article.id,
        content_version=1,
        visibility_zone=visibility_zone,
        owner_user_id=user.id if owner else None,
    )
    article.r2_content_key = key
    article.save(update_fields=["r2_content_key"])
    content_store.put_json(
        key,
        {
            "schema_version": 1,
            "content_version": 1,
            "detected_language": "en",
            "blocks": [
                {
                    "locator_id": "blk_v1_0000_a1b2c3d4",
                    "position": 0,
                    "block_type": "paragraph",
                    "plain_text": "Focused attention compounds over time in knowledge work.",
                }
            ],
        },
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.QUEUE,
        tags=tags or ["reading"],
    )
    return article, item


@pytest.mark.django_db
def test_sync_push_pull_idempotency_and_offline_conflict_preserves_highlights_and_notes(
    sync_client, sync_users
):
    alice = sync_users["alice"]
    _, item = _seed_library_item(alice)

    hl_id = uuid4()
    note_id = uuid4()
    mut_hl = uuid4()
    mut_note_v1 = uuid4()
    now_iso = timezone.now().isoformat()

    # iPhone pushes a highlight and a note
    push1 = sync_client.post(
        "/sync/push",
        json={
            "device_id": "iphone-device-0001",
            "platform": "ios",
            "device_name": "Alice iPhone",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(mut_hl),
                    "entity_type": "highlight",
                    "entity_id": str(hl_id),
                    "operation": "upsert",
                    "base_version": None,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "locator_id": "blk_v1_0000_a1b2c3d4",
                        "start_offset": 0,
                        "end_offset": 17,
                        "quoted_text": "Focused attention",
                        "color": "yellow",
                    },
                },
                {
                    "mutation_id": str(mut_note_v1),
                    "entity_type": "note",
                    "entity_id": str(note_id),
                    "operation": "upsert",
                    "base_version": None,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "highlight_id": str(hl_id),
                        "body": "Initial thought from iPhone.",
                    },
                },
            ],
        },
        headers=_auth("tok-alice"),
    )
    assert push1.status_code == 200
    body1 = push1.json()
    assert body1["server_cursor"] >= 2
    assert [r["status"] for r in body1["results"]] == ["applied", "applied"]

    # Replay same mutation_id -> duplicate_ignored, idempotent
    replay = sync_client.post(
        "/sync/push",
        json={
            "device_id": "iphone-device-0001",
            "platform": "ios",
            "device_name": "Alice iPhone",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(mut_hl),
                    "entity_type": "highlight",
                    "entity_id": str(hl_id),
                    "operation": "upsert",
                    "base_version": None,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "locator_id": "blk_v1_0000_a1b2c3d4",
                        "start_offset": 0,
                        "end_offset": 17,
                        "quoted_text": "Focused attention",
                    },
                }
            ],
        },
        headers=_auth("tok-alice"),
    )
    assert replay.status_code == 200
    assert replay.json()["results"][0]["status"] == "duplicate_ignored"

    # iPhone edits note to v2
    sync_client.post(
        "/sync/push",
        json={
            "device_id": "iphone-device-0001",
            "platform": "ios",
            "device_name": "Alice iPhone",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "note",
                    "entity_id": str(note_id),
                    "operation": "upsert",
                    "base_version": 1,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "body": "iPhone offline revision of note.",
                    },
                }
            ],
        },
        headers=_auth("tok-alice"),
    )

    # iPad concurrently edits same note from stale base_version=1 AND creates overlapping highlight
    hl2_id = uuid4()
    ipad_push = sync_client.post(
        "/sync/push",
        json={
            "device_id": "ipad-device-0002",
            "platform": "ipados",
            "device_name": "Alice iPad",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "note",
                    "entity_id": str(note_id),
                    "operation": "upsert",
                    "base_version": 1,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "body": "iPad offline revision of note.",
                    },
                },
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "highlight",
                    "entity_id": str(hl2_id),
                    "operation": "upsert",
                    "base_version": None,
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "locator_id": "blk_v1_0000_a1b2c3d4",
                        "start_offset": 8,
                        "end_offset": 27,
                        "quoted_text": "attention compounds",
                        "color": "blue",
                    },
                },
            ],
        },
        headers=_auth("tok-alice"),
    )
    assert ipad_push.status_code == 200
    ipad_res = ipad_push.json()["results"]
    assert ipad_res[0]["status"] == "conflict_merged"
    merged_body = ipad_res[0]["merged_payload"]["body"]
    # Non-destructive merge: BOTH iPhone and iPad text preserved!
    assert "iPhone offline revision of note." in merged_body
    assert "iPad offline revision of note." in merged_body
    assert ipad_res[0]["merged_payload"]["has_conflict"] is True
    assert ipad_res[1]["status"] == "applied"

    # Both overlapping highlights coexist
    assert Highlight.objects.filter(user=alice, deleted_at__isnull=True).count() == 2
    assert SyncCursor.objects.filter(user=alice).count() == 2

    # iPad pulls full monotonic delta from cursor=0
    pull = sync_client.get(
        "/sync/pull",
        query_params={"cursor": 0, "device_id": "ipad-device-0002", "limit": 100},
        headers=_auth("tok-alice"),
    )
    assert pull.status_code == 200
    pull_body = pull.json()
    assert pull_body["resync_required"] is False
    seqs = [c["seq"] for c in pull_body["changes"]]
    assert seqs == sorted(seqs)
    assert len(seqs) == 5

    # Snapshot hydration works
    snap = sync_client.get(
        "/sync/snapshot",
        query_params={"entity_type": "highlight"},
        headers=_auth("tok-alice"),
    )
    assert snap.status_code == 200
    assert len(snap.json()["items"]) == 2


@pytest.mark.django_db
def test_sync_stale_cursor_triggers_resync_and_progress_tag_union(sync_client, sync_users):
    alice = sync_users["alice"]
    _, item = _seed_library_item(alice, tags=["ai"])
    now_iso = timezone.now().isoformat()

    # Push tag union + listening progress + reading history
    push = sync_client.post(
        "/sync/push",
        json={
            "device_id": "iphone-device-0001",
            "platform": "ios",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "library_item",
                    "entity_id": str(item.id),
                    "operation": "upsert",
                    "client_ts": now_iso,
                    "payload": {
                        "added_tags": ["deep-reading"],
                        "removed_tags": ["nonexistent"],
                        "is_favorite": True,
                    },
                },
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "listening_progress",
                    "entity_id": str(uuid4()),
                    "operation": "upsert",
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "locator_id": "blk_v1_0000_a1b2c3d4",
                        "audio_language": "zh-Hans",
                        "audio_position_ms": 45000,
                        "playback_rate": 1.25,
                    },
                },
                {
                    "mutation_id": str(uuid4()),
                    "entity_type": "history_event",
                    "entity_id": str(uuid4()),
                    "operation": "upsert",
                    "client_ts": now_iso,
                    "payload": {
                        "library_item_id": str(item.id),
                        "event_type": "read_session",
                        "duration_seconds": 300,
                        "occurred_at": now_iso,
                    },
                },
            ],
        },
        headers=_auth("tok-alice"),
    )
    assert push.status_code == 200
    item.refresh_from_db()
    assert set(item.tags) == {"ai", "deep-reading"}
    assert item.is_favorite is True
    assert ListeningProgress.objects.get(user=alice, library_item=item).audio_position_ms == 45000
    assert ReadingHistoryEvent.objects.filter(user=alice).count() == 1

    # Simulate an expired change log row older than 30 days to test stale cursor detection
    first_log = SyncChangeLog.objects.filter(user=alice).order_by("seq").first()
    assert first_log is not None
    SyncChangeLog.objects.filter(pk=first_log.pk).update(
        created_at=timezone.now() - timedelta(days=45)
    )
    second_log = SyncChangeLog.objects.filter(user=alice).order_by("seq")[1]
    SyncChangeLog.objects.filter(pk=second_log.pk).update(
        created_at=timezone.now() - timedelta(days=35)
    )

    stale_pull = sync_client.get(
        "/sync/pull",
        query_params={"cursor": first_log.seq, "device_id": "ipad-old-0001"},
        headers=_auth("tok-alice"),
    )
    assert stale_pull.status_code == 200
    assert stale_pull.json()["resync_required"] is True
    assert stale_pull.json()["min_valid_cursor"] == second_log.seq


@pytest.mark.django_db
def test_search_enforces_strict_tenant_isolation(sync_client, sync_users):
    alice = sync_users["alice"]
    bob = sync_users["bob"]
    _seed_library_item(
        alice,
        title="Alice Secret Private Memo",
        url="https://private.example.com/alice",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    _seed_library_item(
        bob,
        title="Bob Public Essay",
        url="https://public.example.com/bob",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )

    alice_hits = sync_client.get(
        "/search",
        query_params={"q": "Secret"},
        headers=_auth("tok-alice"),
    )
    assert alice_hits.status_code == 200
    assert alice_hits.json()["total"] == 1

    bob_hits = sync_client.get(
        "/search",
        query_params={"q": "Secret"},
        headers=_auth("tok-bob"),
    )
    assert bob_hits.status_code == 200
    assert bob_hits.json()["total"] == 0


@pytest.mark.django_db
def test_revenuecat_webhook_idempotency_and_zero_data_loss_on_expiration(sync_client, sync_users):
    alice = sync_users["alice"]
    _, item = _seed_library_item(alice)
    hl = Highlight.objects.create(
        user=alice,
        library_item=item,
        article=item.article,
        locator_id="blk_v1_0000_a1b2c3d4",
        start_offset=0,
        end_offset=7,
        quoted_text="Focused",
    )

    # Missing/wrong webhook secret -> 401
    bad = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "id": "rc-evt-001",
                "type": "INITIAL_PURCHASE",
                "app_user_id": str(alice.id),
                "product_id": "readerpod_pro_annual",
                "event_timestamp_ms": 1700000001000,
                "expiration_at_ms": 1900000000000,
            },
        },
        headers={"Authorization": "Bearer wrong-secret"},
    )
    assert bad.status_code == 401

    # Valid INITIAL_PURCHASE -> Pro active
    ok = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "id": "rc-evt-001",
                "type": "INITIAL_PURCHASE",
                "app_user_id": str(alice.id),
                "product_id": "readerpod_pro_annual",
                "event_timestamp_ms": 1700000001000,
                "expiration_at_ms": 1900000000000,
            },
        },
        headers={"Authorization": "Bearer dev-revenuecat-webhook-secret"},
    )
    assert ok.status_code == 200
    assert ok.json() == {"status": "applied", "event_id": "rc-evt-001"}
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True

    # Duplicate event_id -> ignored_duplicate
    dup = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "id": "rc-evt-001",
                "type": "INITIAL_PURCHASE",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1700000001000,
            },
        },
        headers={"Authorization": "Bearer dev-revenuecat-webhook-secret"},
    )
    assert dup.status_code == 200
    assert dup.json()["status"] == "ignored_duplicate"

    # Out-of-order older timestamp -> ignored_stale
    stale = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "id": "rc-evt-000-stale",
                "type": "EXPIRATION",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1600000000000,
            },
        },
        headers={"Authorization": "Bearer dev-revenuecat-webhook-secret"},
    )
    assert stale.status_code == 200
    assert stale.json()["status"] == "ignored_stale"
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True

    # Newer EXPIRATION -> downgrades entitlement with ZERO data loss
    exp = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "id": "rc-evt-002-expire",
                "type": "EXPIRATION",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1700000009000,
            },
        },
        headers={"Authorization": "Bearer dev-revenuecat-webhook-secret"},
    )
    assert exp.status_code == 200
    assert exp.json()["status"] == "applied"
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is False
    assert LibraryItem.objects.filter(id=item.id).exists()
    assert Highlight.objects.filter(id=hl.id).exists()

    # GET /entitlements/me reflects expired free tier
    me = sync_client.get("/entitlements/me", headers=_auth("tok-alice"))
    assert me.status_code == 200
    assert me.json()["tier"] == "free"
    assert me.json()["pro_entitlement_active"] is False
    assert EntitlementEvent.objects.count() == 3


@pytest.mark.django_db
def test_personal_data_export_builds_valid_json_markdown_opml_zip(sync_client, sync_users):
    alice = sync_users["alice"]
    _, item = _seed_library_item(alice, title="Designing Data-Intensive Apps", tags=["systems"])
    Highlight.objects.create(
        user=alice,
        library_item=item,
        article=item.article,
        locator_id="blk_v1_0000_a1b2c3d4",
        start_offset=0,
        end_offset=17,
        quoted_text="Focused attention",
    )
    Note.objects.create(
        user=alice,
        library_item=item,
        locator_id="blk_v1_0000_a1b2c3d4",
        body="Key takeaway for distributed sync.",
    )
    feed = FeedSource.objects.create(
        canonical_feed_url="https://blog.example.com/rss.xml",
        title="Example Engineering Blog",
        site_url="https://blog.example.com",
    )
    FeedSubscription.objects.create(user=alice, feed=feed)

    resp = sync_client.post(
        "/portability/exports",
        json={"include_markdown": True, "notify_by_email": False},
        headers=_auth("tok-alice", **{"Idempotency-Key": "export-idem-0001"}),
    )
    assert resp.status_code == 202
    job_data = resp.json()
    assert job_data["status"] == "ready"
    assert job_data["download_url"] is not None
    assert len(job_data["sha256_checksum"]) == 64

    # Idempotent retry returns 200 with same job ID
    retry = sync_client.post(
        "/portability/exports",
        json={"include_markdown": True},
        headers=_auth("tok-alice", **{"Idempotency-Key": "export-idem-0001"}),
    )
    assert retry.status_code == 200
    assert retry.json()["id"] == job_data["id"]

    # Fetch job status
    get_resp = sync_client.get(
        f"/portability/exports/{job_data['id']}", headers=_auth("tok-alice")
    )
    assert get_resp.status_code == 200

    # Inspect actual ZIP contents in R2 archive store
    job = ExportJob.objects.get(id=job_data["id"])
    raw_zip = export_archive_store.get_bytes(job.r2_object_key)
    assert raw_zip is not None
    with zipfile.ZipFile(io.BytesIO(raw_zip)) as zf:
        names = set(zf.namelist())
        assert "manifest.json" in names
        assert "library.json" in names
        assert "highlights.json" in names
        assert "notes.json" in names
        assert "subscriptions.opml" in names
        assert "markdown/designing-data-intensive-apps.md" in names

        manifest = json.loads(zf.read("manifest.json"))
        assert manifest["counts"]["library_items"] == 1
        assert manifest["counts"]["highlights"] == 1
        assert manifest["counts"]["notes"] == 1

        # Valid OPML 2.0 XML
        opml_root = ET.fromstring(zf.read("subscriptions.opml"))
        assert opml_root.tag == "opml"
        outlines = opml_root.findall(".//outline")
        assert len(outlines) == 1
        assert outlines[0].attrib["xmlUrl"] == "https://blog.example.com/rss.xml"

        md = zf.read("markdown/designing-data-intensive-apps.md").decode("utf-8")
        assert "> Focused attention" in md
        assert "Key takeaway for distributed sync." in md


@pytest.mark.django_db
def test_verifiable_permanent_account_erasure_purges_zone_bc_and_preserves_zone_a(
    sync_client, sync_users
):
    alice = sync_users["alice"]
    bob = sync_users["bob"]

    # Zone A public article (must survive Alice's erasure!)
    pub_article, _ = _seed_library_item(
        alice,
        title="Public Shared Article",
        url="https://public.example.com/shared",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    # Zone C private article + private transcript (must be 100% purged!)
    priv_article, priv_item = _seed_library_item(
        alice,
        title="Alice Private Capture",
        url="https://private.example.com/capture",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    priv_transcript_key = f"private/{alice.id}/{priv_article.id}/transcript.json"
    content_store.put_json(priv_transcript_key, {"segments": []})
    TranscriptDocument.objects.create(
        article=priv_article,
        source_kind=TranscriptDocument.SourceKind.STT,
        r2_transcript_key=priv_transcript_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
    )
    Highlight.objects.create(
        user=alice,
        library_item=priv_item,
        article=priv_article,
        locator_id="blk_v1_0000_a1b2c3d4",
        start_offset=0,
        end_offset=5,
        quoted_text="Focus",
    )
    # Also create an export archive under exports/<alice.id>/
    export_archive_store.put_bytes(f"exports/{alice.id}/old-export.zip", b"PK\x03\x04dummy")

    # Wrong confirmation phrase -> 400
    bad = sync_client.post(
        "/account/erasure-requests",
        json={"confirmation_phrase": "delete", "recent_auth_token": "fresh-step-up-token-123"},
        headers=_auth("tok-alice"),
    )
    assert bad.status_code == 400

    # Valid erasure request -> 202 with receipt & exact deleted R2 prefixes
    alice_id = alice.id
    resp = sync_client.post(
        "/account/erasure-requests",
        json={
            "confirmation_phrase": "DELETE MY ACCOUNT",
            "recent_auth_token": "fresh-step-up-token-123",
        },
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 202
    data = resp.json()
    assert data["status"] == "completed"
    receipt_token = data["receipt_token"]
    assert receipt_token
    receipt = data["receipt"]
    assert receipt["r2_verified_empty"] is True
    assert receipt["clerk_deleted"] is True
    assert receipt["deleted_r2_prefixes"] == [f"private/{alice_id}/", f"exports/{alice_id}/"]
    assert receipt["r2_objects_deleted"] == 3  # private article json + transcript json + export zip

    # Verify Postgres Zone B & Zone C rows are gone
    assert not UserProfile.objects.filter(id=alice_id).exists()
    assert not LibraryItem.objects.filter(user_id=alice_id).exists()
    assert not Highlight.objects.filter(user_id=alice_id).exists()
    assert not CanonicalArticle.objects.filter(id=priv_article.id).exists()
    assert not TranscriptDocument.objects.filter(owner_user_id=alice_id).exists()

    # Verify Zone A public article & R2 content and Bob's account are untouched!
    assert CanonicalArticle.objects.filter(id=pub_article.id).exists()
    assert content_store.get_json(pub_article.r2_content_key) is not None
    assert UserProfile.objects.filter(id=bob.id).exists()

    # Verify post-deletion receipt polling works without Clerk JWT via receipt_token
    poll = sync_client.get(
        f"/account/erasure-requests/{data['job_id']}",
        query_params={"receipt_token": receipt_token},
    )
    assert poll.status_code == 200
    assert poll.json()["receipt"]["receipt_id"] == receipt["receipt_id"]
    assert ErasureRequest.objects.get(id=data["job_id"]).clerk_user_id == ""

    # Wrong receipt token -> 404
    bad_poll = sync_client.get(
        f"/account/erasure-requests/{data['job_id']}",
        query_params={"receipt_token": "invalid-token"},
    )
    assert bad_poll.status_code == 404
