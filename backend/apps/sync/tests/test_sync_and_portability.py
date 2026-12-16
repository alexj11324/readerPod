import hashlib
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
    ErasureAuditReceipt,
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
    if token in {"tok-alice", "tok-bob"}:
        headers.update({
            "X-Worker-Secret": "synthetic-sync-fixture",
            "X-ReaderPod-Expected-Django-Artifact": "d" * 64,
            "X-ReaderPod-Api-User-Id": "clerk_sync_" + token.removeprefix("tok-"),
        })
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


def _push_read(client, item, shape, at, fields, *, mutation_id=None, device="phone-one"):
    response = client.post(
        "/internal/push-v1",
        json={
            "device_id": device,
            "platform": "ios",
            "app_version": "test",
            "mutations": [{
                "mutation_id": str(mutation_id or uuid4()),
                "entity_type": shape,
                "operation": "upsert",
                "entity_id": str(item.id),
                "client_ts": at.isoformat(),
                "payload": fields,
            }],
        },
        headers=_auth("tok-alice"),
    )
    assert response.status_code == 200
    return response.json()["results"][0]


@pytest.mark.django_db
@pytest.mark.parametrize("bulk", [False, True])
def test_verified_recent_read_restart_on_changed_visible_prefix(sync_client, sync_users, bulk):
    """Removing a save can cascade history without allocating a new progress delta."""
    from urllib.parse import urlencode

    from ninja.testing import TestClient

    from readerpod.api import api

    client = TestClient(api)
    alice, bob = _auth("tok-alice"), _auth("tok-bob")
    owner = sync_users["alice"]
    now = timezone.now() - timedelta(hours=2)
    saved = []
    for n in range(3):
        article, item = _seed_library_item(
            owner, title=f"Public fixture {n}", url=f"https://example.com/story-{n}",
        )
        saved.append(item)
        ReadingHistoryEvent.objects.create(
            user=owner, library_item=item, verified_article=article, event_type="read_session",
            duration_seconds=35, occurred_at=now - timedelta(minutes=n),
        )

    def read(token=None, as_user=alice):
        query = {"entity_type": "recent_read", "limit": "1"}
        if token:
            query["page_token"] = token
        return client.get("/sync/internal/snapshot-v1?" + urlencode(query), headers=as_user)

    first = read().json()
    assert first["items"][0]["article_id"] == str(saved[0].article_id)
    token = first["next_page_token"]
    assert token and read(token).json()["items"][0]["article_id"] == str(saved[1].article_id)
    assert read(token, bob).status_code == 409
    assert read(as_user=bob).json()["items"] == []
    if bulk:
        response = client.post(
            "/library/items/bulk",
            json={"action": "delete", "item_ids": [str(saved[0].id)]}, headers=alice,
        )
        assert response.status_code == 200
    else:
        assert client.delete(f"/library/items/{saved[0].id}", headers=alice).status_code == 204

    stale = read(token)
    assert stale.status_code == 409, (stale.status_code, stale.json())
    assert stale.json() == {"detail": "refresh_recent_history"}
    assert "no-store" in stale.headers["Cache-Control"]
    assert "Authorization" in stale.headers["Vary"]
    restart = read().json()
    assert restart["items"][0]["article_id"] == str(saved[1].article_id)
    last = read(restart["next_page_token"]).json()
    assert last["items"][0]["article_id"] == str(saved[2].article_id)
    assert last["next_page_token"] is None
    # A genuine update to this owner's stream invalidates the same old
    # generation through either registered route, even with an intact boundary.
    result = _push_read(sync_client, saved[1], "reading_progress", now, {"progress_ratio": 0.4})
    assert result["status"] == "applied"
    old = restart["next_page_token"]
    query = urlencode({"entity_type": "recent_read", "page_token": old, "limit": "1"})
    invalid = client.get("/sync/internal/snapshot-v1?" + query, headers=alice)
    assert invalid.status_code == 409
    assert invalid.json() == {"detail": "refresh_recent_history"}


@pytest.mark.django_db
def test_verified_reading_session_saved_revisit_replay_and_legacy(sync_client, sync_users):
    user = sync_users["alice"]
    article, item = _seed_library_item(user)
    alice, bob = _auth("tok-alice"), _auth("tok-bob")
    base = timezone.now() - timedelta(hours=1)
    route = "/internal/snapshot-v1?entity_type=recent_read"

    def push(event_id, measured, owner=alice, **kwargs):
        payload = {
            "article_id": str(article.pk), "library_item_id": str(item.pk),
            "content_version": article.content_version, "event_type": "read_session",
            "reading_evidence": "foreground-v1", "duration_seconds": 60,
            "occurred_at": measured.isoformat(), **kwargs,
        }
        res = sync_client.post("/internal/push-v1", headers=owner, json={
            "device_id": "fixture-phone", "platform": "ios", "app_version": "test",
            "mutations": [{
                "entity_type": "history_event", "entity_id": str(event_id), "mutation_id": str(event_id),
                "operation": "upsert", "client_ts": measured.isoformat(), "payload": payload,
            }],
        })
        assert res.status_code == 200
        return res.json()["results"][0]

    for event_type in ("opened", "read_session", "completed"):
        ReadingHistoryEvent.objects.create(
            user=user, library_item=item, event_type=event_type, duration_seconds=999, occurred_at=base,
        )
    assert sync_client.get(route, headers=alice).json()["items"] == []
    for invalid in ({"article_id": str(uuid4())}, {"content_version": 77}, {"duration_seconds": 14},
                    {"event_type": "opened"}, {"occurred_at": "invalid"}, {"duration_seconds": True}):
        assert push(uuid4(), base, **invalid)["status"] == "rejected"
    assert push(uuid4(), base, bob)["status"] == "rejected"
    assert push(uuid4(), timezone.now() + timedelta(days=1))["status"] == "rejected"
    first, second = uuid4(), uuid4()
    assert push(first, base)["status"] == "applied"
    later = base + timedelta(minutes=10)
    receipt = push(second, later)
    assert receipt["merged_payload"]["reading_evidence"] == "foreground-v1"
    assert receipt["merged_payload"]["article_id"] == str(article.id)
    assert push(first, base)["status"] == "duplicate_ignored"
    rows = sync_client.get(route, headers=alice).json()
    assert rows["entity_type"] == "recent_read" and len(rows["items"]) == 1
    assert rows["items"][0]["id"] == str(second)
    assert rows["items"][0]["library_item_id"] == str(item.id)
    assert rows["items"][0]["canonical_url"] is None
    assert rows["items"][0]["occurred_at"] == later.isoformat()
    assert sync_client.get(route, headers=bob).json()["items"] == []
    assert sync_client.get("/internal/snapshot-v1?entity_type=recent_read", headers=alice).json() == rows
    delta = sync_client.get("/pull?device_id=fixture-tablet&cursor=0", headers=alice).json()
    assert [r["entity_id"] for r in delta["changes"]] == [str(first), str(second)]
    assert delta["next_cursor"] == rows["snapshot_cursor"]
    item.refresh_from_db()
    assert not item.is_completed
    # The cloud read timeline is not itself a completion command.
    article.access_state = "paywall_preview"
    article.save(update_fields=["access_state"])
    assert push(uuid4(), later)["status"] == "rejected"


@pytest.mark.django_db
@pytest.mark.parametrize("newer_shape", ["reading_progress", "library_item"])
@pytest.mark.parametrize("older_shape", ["reading_progress", "library_item"])
def test_delayed_seek_and_explicit_read_epoch(sync_client, sync_users, newer_shape, older_shape):
    from apps.discovery.service import completed_window_positions

    article, item = _seed_library_item(sync_users["alice"])
    other = LibraryItem.objects.create(user=sync_users["bob"], article=article, progress_ratio=0.97)
    early = timezone.now() - timedelta(minutes=60)
    token = uuid4()

    def mutate(step, fields, shape=newer_shape, **kwargs):
        return _push_read(
            sync_client, item, shape, early + timedelta(minutes=step), fields, **kwargs,
        )

    complete = {"progress_ratio": 1.0, "is_explicit_seek": True}
    seek = {"progress_ratio": 0.35, "is_explicit_seek": True}
    assert mutate(20, complete, mutation_id=token)["status"] == "applied"
    assert mutate(20, complete, mutation_id=token)["status"] == "duplicate_ignored"
    assert mutate(10, seek, older_shape, device="tablet-two")["error_code"] == "stale_progress"
    assert mutate(20, seek, older_shape)["error_code"] == "stale_progress"
    assert mutate(600, seek, older_shape)["error_code"] == "future_progress_time"
    item.refresh_from_db()
    assert item.progress_ratio == 1.0 and item.is_completed
    assert mutate(21, {"progress_ratio": 0.3}, older_shape)["status"] == "applied"
    item.refresh_from_db()
    assert item.progress_ratio == 1.0
    assert mutate(22, seek, older_shape)["status"] == "applied"
    item.refresh_from_db()
    assert item.progress_ratio == 0.35 and item.is_completed
    assert completed_window_positions(sync_users["alice"], article.url_hash) == "0"
    assert completed_window_positions(sync_users["bob"], article.url_hash) == ""
    prior_revision = item.read_revision
    for action in ("mark_read", "mark_unread"):
        stale_outbox_id = uuid4()
        unbound = mutate(23, {"read_action": action, "read_revision": 0},
                         mutation_id=stale_outbox_id, device="retired-outbox")
        assert unbound["error_code"] == "read_edition_binding_required"
        assert unbound["merged_payload"] is None and unbound["server_seq"] is None
        assert not SyncCursor.objects.filter(device_id="retired-outbox").exists()
        assert not SyncChangeLog.objects.filter(mutation_id=stale_outbox_id).exists()
    item.refresh_from_db()
    assert item.read_revision == prior_revision and item.is_completed
    assert mutate(23, {"read_action": "mark_unread_edition_v1", "read_content_version": article.content_version})[
        "error_code"
    ] == "invalid_read_edition"
    mark = {"read_action": "mark_unread_edition_v1", "read_revision": 0,
            "read_content_version": article.content_version}
    ack = mutate(24, mark)
    assert ack["status"] == "applied"
    assert ack["merged_payload"]["read_revision"] == 1
    assert ack["merged_payload"]["is_completed"] is False
    assert mutate(25, complete, older_shape)["error_code"] == "read_revision_conflict"
    assert mutate(26, {**complete, "read_revision": 0})["error_code"] == "read_revision_conflict"
    assert mutate(23, {**complete, "read_revision": 1})["error_code"] == "stale_progress"
    assert mutate(27, {**mark, "read_action": "mark_read_edition_v1"})["error_code"] == "read_revision_conflict"
    item.refresh_from_db()
    assert item.progress_ratio == 0.0 and item.progress_locator_id is None and not item.is_completed
    assert completed_window_positions(sync_users["alice"], article.url_hash) == ""
    assert mutate(28, {**complete, "read_revision": 1})["status"] == "applied"
    assert completed_window_positions(sync_users["alice"], article.url_hash) == "0"
    other.refresh_from_db()
    assert other.progress_ratio == 0.97 and not other.is_completed


@pytest.mark.django_db
def test_direct_and_audio_seek_do_not_turn_completed_back_into_unread(sync_client, sync_users):
    from ninja.testing import TestClient

    from apps.discovery.service import completed_window_positions
    from readerpod.api import api

    client = TestClient(api)
    user = sync_users["alice"]
    article, item = _seed_library_item(user)
    path = f"/library/items/{item.id}"
    headers = _auth("tok-alice")

    def patch(values, status=200):
        response = client.patch(path, json=values, headers=headers)
        assert response.status_code == status
        return response.json()

    def listed(key):
        return client.get(f"/library/items?read_status={key}", headers=headers).json()["items"]

    assert patch({"progress_ratio": 0.97})["is_completed"] is False
    assert listed("in_progress") and not listed("read")
    assert patch({"progress_ratio": 1.0})["is_completed"] is True
    assert patch({"progress_ratio": 0.35})["is_completed"] is True
    assert patch({"progress_ratio": 0.0})["is_completed"] is True
    assert listed("read")[0]["read_revision"] == 0 and not listed("unread")
    assert patch({"state": "archive"})["is_completed"] is True
    assert patch({"state": "queue"})["is_completed"] is True
    audio_path = f"/reader-audio{path}/progress"
    progress = {"progress_ratio": 0.65, "progress_locator_id": "blk_v1_0000_a1b2c3d4"}
    response = client.patch(audio_path, json=progress, headers=headers)
    assert response.status_code == 200 and response.json()["is_completed"] is True
    assert completed_window_positions(user, article.url_hash) == "0"
    mark = {"read_action": "mark_unread", "read_revision": 0}
    patch({**mark, "progress_ratio": 0}, 409)
    ack = patch(mark)
    assert not ack["is_completed"] and ack["read_revision"] == 1
    assert listed("unread")[0]["progress_locator_id"] is None
    assert client.patch(audio_path, json=progress, headers=headers).status_code == 409
    patch({"progress_ratio": 1.0, "state": "archive"}, 409)
    assert listed("unread")[0]["state"] == "queue"
    assert patch({"tags": ["new"]})["read_revision"] == 1
    assert completed_window_positions(user, article.url_hash) == ""
    ack = patch({"read_action": "mark_read", "read_revision": 1})
    assert ack["is_completed"] and ack["progress_ratio"] == 0.0 and ack["read_revision"] == 2
    assert listed("read") and not listed("unread")
    assert completed_window_positions(user, article.url_hash) == "0"
    patch(mark, 409)
    assert client.patch(path, json=mark, headers=_auth("tok-bob")).status_code == 404


@pytest.mark.django_db
@pytest.mark.parametrize("bad", [True, "1", -1, 1.01])
def test_bad_sync_ratio_cannot_create_proof(sync_client, sync_users, bad):
    _, item = _seed_library_item(sync_users["alice"])
    result = _push_read(
        sync_client, item, "reading_progress", timezone.now(), {"progress_ratio": bad},
    )
    assert result["error_code"] == "invalid_progress_ratio"
    item.refresh_from_db()
    assert not item.is_completed and item.progress_observed_at is None


@pytest.mark.django_db
def test_direct_progress_matches_tablet_delta_snapshot_and_owner(sync_client, sync_users, monkeypatch):
    from django.db import IntegrityError
    from ninja.testing import TestClient

    from readerpod.api import api

    alice = sync_users["alice"]
    _, item = _seed_library_item(alice)
    client = TestClient(api)
    path = f"/library/items/{item.pk}"
    headers = _auth("tok-alice")

    def pull(cursor, owner="tok-alice"):
        result = sync_client.get(
            f"/sync/pull?cursor={cursor}&device_id=tablet-two", headers=_auth(owner),
        )
        assert result.status_code == 200 and not result.json()["resync_required"]
        return result.json()

    def snapshot():
        response = sync_client.get("/internal/snapshot-v1?entity_type=library_item", headers=headers)
        assert response.status_code == 200
        return response.json()

    def verify(cursor, completed, revision):
        body = pull(cursor)
        assert len(body["changes"]) == 1 and body["next_cursor"] > cursor and not body["has_more"]
        change = body["changes"][0]
        assert change["entity_type"] == "reading_progress" and change["entity_id"] == str(item.pk)
        assert change["payload"]["library_item_id"] == str(item.pk)
        assert change["payload"]["is_completed"] is completed
        assert change["payload"]["read_revision"] == revision
        full = snapshot()
        assert full["snapshot_cursor"] == body["next_cursor"]
        for field in ("is_completed", "read_revision", "progress_ratio", "progress_locator_id"):
            assert full["items"][0][field] == change["payload"][field]
        assert not pull(0, "tok-bob")["changes"]
        return body["next_cursor"]

    _push_read(sync_client, item, "reading_progress", timezone.now(), {"progress_ratio": 0.45})
    cursor = verify(0, False, 0)
    for _ in range(2):
        assert client.patch(path, json={"progress_ratio": 1}, headers=headers).status_code == 200
    cursor = verify(cursor, True, 0)
    reset = {"read_action": "mark_unread", "read_revision": 0}
    assert client.patch(path, json=reset, headers=headers).status_code == 200
    assert client.patch(path, json=reset, headers=headers).status_code == 409
    cursor = verify(cursor, False, 1)
    assert not pull(cursor)["changes"]
    audio = {"read_revision": 1, "progress_ratio": 0.5, "progress_locator_id": "blk_v1_0000_a1b2c3d4"}
    assert client.patch(f"/reader-audio{path}/progress", json=audio, headers=headers).status_code == 200
    cursor = verify(cursor, False, 1)

    def fail_delta(**kwargs):
        raise IntegrityError("isolated test: no delta receipt")

    monkeypatch.setattr(SyncChangeLog.objects, "create", fail_delta)
    with pytest.raises(IntegrityError):
        client.patch(path, json={"read_action": "mark_read", "read_revision": 1}, headers=headers)
    item.refresh_from_db()
    assert item.progress_ratio == 0.5 and not item.is_completed and item.read_revision == 1
    assert not pull(cursor)["changes"]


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
        "/internal/push-v1",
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
        "/internal/push-v1",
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
        "/internal/push-v1",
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
        "/internal/push-v1",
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
        "/internal/snapshot-v1",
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
        "/internal/push-v1",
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
def test_uncommissioned_erasure_refuses_before_any_account_pg_or_storage_changes(
    sync_client, sync_users
):
    alice = sync_users["alice"]
    bob = sync_users["bob"]

    # Zone A public article; disabling erasure must not alter it.
    pub_article, _ = _seed_library_item(
        alice,
        title="Public Shared Article",
        url="https://public.example.com/shared",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    # Zone C private article and transcript; incomplete authority must not alter them.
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

    native = sync_client.post(
        "/account/erasure-requests",
        json={"policy": "readerpod-erasure-v1", "confirmation_phrase": "DELETE MY ACCOUNT"},
        headers=_auth("tok-alice"),
    )
    assert native.status_code == 503
    assert native.json()["error_code"] == "account_erasure_unavailable"
    assert native.headers["Cache-Control"] == "private, no-store"
    assert native.headers["Vary"] == "Authorization"

    resp = sync_client.post(
        "/account/erasure-requests",
        json={
            "confirmation_phrase": "DELETE MY ACCOUNT",
            "recent_auth_token": "fresh-step-up-token-123",
        },
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 503
    assert resp.json()["error_code"] == "account_erasure_unavailable"
    assert "receipt" not in resp.json()
    assert not ErasureRequest.objects.exists()
    assert not ErasureAuditReceipt.objects.exists()
    assert UserProfile.objects.filter(id=alice.id).exists()
    assert UserProfile.objects.filter(id=bob.id).exists()
    assert LibraryItem.objects.filter(id=priv_item.id, user=alice).exists()
    assert Highlight.objects.filter(user_id=alice.id).exists()
    assert CanonicalArticle.objects.filter(id=priv_article.id).exists()
    assert CanonicalArticle.objects.filter(id=pub_article.id).exists()
    assert TranscriptDocument.objects.filter(owner_user_id=alice.id).exists()
    assert content_store.get_json(priv_article.r2_content_key) is not None
    assert content_store.get_json(priv_transcript_key) is not None
    assert content_store.get_json(pub_article.r2_content_key) is not None
    assert export_archive_store.get_bytes(f"exports/{alice.id}/old-export.zip") == b"PK\x03\x04dummy"



@pytest.mark.django_db
def test_saved_read_replay_is_bound_to_observation_instant(sync_client, sync_users):
    owner = sync_users["alice"]
    article, item = _seed_library_item(owner)
    session = str(uuid4())
    auth = _auth("tok-alice")
    base = (timezone.now() - timedelta(days=1)).replace(microsecond=123000)
    original = base.isoformat()
    fields = {
        "article_id": str(article.pk), "library_item_id": str(item.pk),
        "content_version": article.content_version, "event_type": "read_session",
        "reading_evidence": "foreground-v1", "duration_seconds": 35, "occurred_at": original,
    }

    def push(payload, *, entity=session, operation="upsert"):
        response = sync_client.post("/internal/push-v1", headers=auth, json={
            "device_id": "fixture-handset", "platform": "ios", "app_version": "test",
            "mutations": [{
                "entity_type": "history_event", "entity_id": entity, "mutation_id": session,
                "operation": operation, "client_ts": timezone.now().isoformat(), "payload": payload,
            }],
        })
        assert response.status_code == 200
        return response.json()["results"][0]

    initial = push(fields)
    assert initial["status"] == "applied"
    assert initial["merged_payload"]["occurred_at"] == original
    # A formatting change, a retry sent later, or a UTC offset is not a new observation.
    for same in (
        original.replace("+00:00", "Z"),
        original.replace(".123000+00:00", ".123Z"),
        (base + timedelta(hours=5, minutes=30)).replace(tzinfo=None).isoformat() + "+05:30",
    ):
        assert push({**fields, "occurred_at": same}) == {
            **initial, "status": "duplicate_ignored",
        }
    conflict = {
        "mutation_id": session, "status": "rejected", "error_code": "read_session_intent_conflict",
        "merged_payload": None, "server_seq": None, "entity_version": None,
    }
    for wrong in (
        (base + timedelta(seconds=1)).isoformat(), (base + timedelta(microseconds=1)).isoformat(),
        original.replace(".123000", ".1230001"), base.replace(tzinfo=None).isoformat(),
        "invalid", 123, None,
    ):
        assert push({**fields, "occurred_at": wrong}) == conflict
    for changes in (
        {"library_item_id": str(uuid4())}, {"article_id": str(uuid4())},
        {"duration_seconds": 36}, {"duration_seconds": 35.0},
        {"event_type": "opened"}, {"reading_evidence": "legacy"},
    ):
        assert push({**fields, **changes}) == conflict
    assert push(fields, entity=str(uuid4())) == conflict
    assert push(fields, operation="delete") == conflict
    assert push({}) == conflict
    assert push(fields) == {**initial, "status": "duplicate_ignored"}
    assert ReadingHistoryEvent.objects.filter(user=owner).count() == 1
    assert SyncChangeLog.objects.filter(user=owner).count() == 1
    snapshot = sync_client.get("/internal/snapshot-v1?entity_type=recent_read", headers=auth).json()
    assert snapshot["snapshot_cursor"] == initial["server_seq"]
    assert len(snapshot["items"]) == 1
    assert snapshot["items"][0]["occurred_at"] == original


@pytest.fixture
def recovery_pair_settings(settings, monkeypatch):
    settings.WORKER_SHARED_SECRET = "synthetic-sync-fixture"
    settings.CLERK_ISSUER = "https://fixture-issuer.invalid"
    settings.READERPOD_CLERK_SOURCE_ISSUER = settings.CLERK_ISSUER
    settings.CLERK_JWKS_URL = settings.CLERK_ISSUER + "/.well-known/jwks.json"
    # Emulate the already mounted artifact-ID file without writing /app.
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: "d" * 64)
    return settings


@pytest.mark.django_db
def test_erasure_recovery_has_no_existence_or_owner_leak(client, recovery_pair_settings, sync_users, monkeypatch, caplog):
    # Use the actual Django mounted route and source-pinning predicate, not a bare Ninja router or mocked Clerk session.
    a_token, b_token = "Z" * 43, "Y" * 43
    a = ErasureRequest.objects.create(
        user_id=sync_users["alice"].id, clerk_user_id="synthetic-a",
        status=ErasureRequest.Status.PENDING,
        receipt_token_hash=hashlib.sha256(a_token.encode()).hexdigest(),
    )
    b = ErasureRequest.objects.create(
        user_id=sync_users["bob"].id, clerk_user_id="synthetic-b",
        status=ErasureRequest.Status.COMPLETED,
        receipt_token_hash=hashlib.sha256(b_token.encode()).hexdigest(),
    )
    proof = ErasureAuditReceipt.objects.create(
        erasure_request_id=b.id, user_id_sha256="a" * 64,
        r2_deleted_prefixes_json=["synthetic/owner/private"],
        pg_rows_deleted_json={"synthetic_table": 1},
        r2_verified_empty=True, clerk_deleted=True,
    )
    a_path = f"/v1/sync/account/erasure-requests/{a.id}"
    b_path = f"/v1/sync/account/erasure-requests/{b.id}"
    unknown = f"/v1/sync/account/erasure-requests/{uuid4()}"
    pair = {"X-Worker-Secret": "synthetic-sync-fixture",
            "X-ReaderPod-Expected-Django-Artifact": "d" * 64}

    from apps.sync import api as sync_api
    verify = sync_api.get_erasure_status_by_token
    visited = []

    def count_verification(**values):
        visited.append(values["job_id"])
        return verify(**values)

    monkeypatch.setattr(sync_api, "get_erasure_status_by_token", count_verification)
    response = client.get(a_path, headers={"X-ReaderPod-Erasure-Receipt": a_token})
    assert response.status_code == 404 and not visited
    response = client.get(a_path, headers={**pair,
        "X-ReaderPod-Expected-Django-Artifact": "c" * 64,
        "X-ReaderPod-Erasure-Receipt": a_token})
    assert response.status_code == 503 and not visited
    recovery_pair_settings.READERPOD_CLERK_SOURCE_ISSUER = "https://other-issuer.invalid"
    response = client.get(a_path, headers={**pair, "X-ReaderPod-Erasure-Receipt": a_token})
    assert response.status_code == 503 and not visited
    recovery_pair_settings.READERPOD_CLERK_SOURCE_ISSUER = recovery_pair_settings.CLERK_ISSUER
    response = client.get(a_path, {"unused": "fixture"}, headers={**pair,
        "X-ReaderPod-Erasure-Receipt": a_token})
    assert response.status_code == 404 and not visited
    problems = []
    for path, token in [(a_path, ""), (a_path, "malformed"), (b_path, a_token),
                        (a_path, b_token), (unknown, a_token)]:
        response = client.get(path, headers={**pair, "X-ReaderPod-Erasure-Receipt": token})
        assert response.status_code == 404
        assert response.headers["Cache-Control"] == "private, no-store"
        assert response.headers["X-ReaderPod-Django-Artifact"] == "d" * 64
        problems.append(response.json())
    assert len({json.dumps(value, sort_keys=True) for value in problems}) == 1
    for _ in range(2):
        response = client.get(a_path, headers={**pair, "X-ReaderPod-Erasure-Receipt": a_token})
        assert response.status_code == 200
        assert response.json() == {"policy": "readerpod-erasure-v1", "job_id": str(a.id),
                                   "status": "pending", "apple_revocation": "pending"}
    response = client.get(b_path, headers={**pair, "X-ReaderPod-Erasure-Receipt": b_token})
    assert response.status_code == 503
    assert response.headers["Cache-Control"] == "private, no-store"
    assert response.headers["X-ReaderPod-Django-Artifact"] == "d" * 64
    assert response.json()["error_code"] == "account_erasure_unavailable"
    assert set(response.json()) <= {"error_code", "message", "request_id"}
    a.refresh_from_db()
    b.refresh_from_db()
    proof.refresh_from_db()
    assert a.status == "pending" and b.status == "completed"
    assert proof.pg_rows_deleted_json == {"synthetic_table": 1}
    assert ErasureRequest.objects.count() == 2 and ErasureAuditReceipt.objects.count() == 1
    if any(token in caplog.text for token in (a_token, b_token)):
        pytest.fail("synthetic recovery capability reached Django logs", pytrace=False)


@pytest.mark.django_db(transaction=True)
def test_existing_recovery_mounted_worker_django(live_server, recovery_pair_settings, sync_users, caplog):
    import os
    import subprocess
    from pathlib import Path

    guard = os.environ.get("READERPOD_MANUAL_LOOPBACK_GUARD")
    if not guard:
        pytest.skip("existing explicit no-egress Node guard required")
    a_token, b_token = "Z" * 43, "Y" * 43
    a = ErasureRequest.objects.create(
        user_id=sync_users["alice"].id, status=ErasureRequest.Status.PENDING,
        receipt_token_hash=hashlib.sha256(a_token.encode()).hexdigest(),
    )
    b = ErasureRequest.objects.create(
        user_id=sync_users["bob"].id, status=ErasureRequest.Status.COMPLETED,
        receipt_token_hash=hashlib.sha256(b_token.encode()).hexdigest(),
    )
    proof = ErasureAuditReceipt.objects.create(erasure_request_id=b.id, user_id_sha256="a" * 64,
        r2_verified_empty=True, clerk_deleted=True)
    url = live_server.url.replace("localhost", "127.0.0.1")
    assert url.startswith("http://127.0.0.1:")
    run = subprocess.run(
        ["node", "--import", guard, "--import", "./workers/__tests__/ts-loader.mjs",
         "./workers/__tests__/account-erasure-recovery-paired-fixture.mjs"],
        cwd=Path(__file__).resolve().parents[4] / "infra",
        input=json.dumps({"origin": url, "a": str(a.id), "b": str(b.id),
                          "a_cap": a_token, "b_cap": b_token}),
        capture_output=True, text=True, check=False, timeout=25,
    )
    assert run.returncode == 0 and run.stderr == "" and run.stdout.splitlines() == [
        "ok active pending replay, owner-isolated misses and historical terminal hold; 5 mounts",
        "ok echoed receipt and paired 401/403 refused; zero extra mounts",
    ], f"paired synthetic fixture unsuccessful (exit={run.returncode})"
    if any(token in stream for token in (a_token, b_token)
           for stream in (run.stdout, run.stderr, caplog.text)):
        pytest.fail("synthetic recovery capability reached fixture logs", pytrace=False)
    a.refresh_from_db()
    b.refresh_from_db()
    proof.refresh_from_db()
    assert a.status == "pending" and b.status == "completed"
    assert proof.clerk_deleted is True and proof.r2_verified_empty is True
    assert ErasureRequest.objects.count() == 2 and ErasureAuditReceipt.objects.count() == 1


@pytest.mark.django_db
def test_active_saved_intents_use_owner_current_work_and_replay_private_receipt(sync_client, sync_users):
    from apps.sync.reading_evidence import discover_recent_visits

    alice, bob = sync_users["alice"], sync_users["bob"]
    article, item = _seed_library_item(alice)
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.save(update_fields=["access_state"])
    snapshot = sync_client.get(
        "/internal/snapshot-v1", query_params={"entity_type": "library_item", "limit": 1}, headers=_auth("tok-alice"),
    )
    assert snapshot.status_code == 200
    wire = snapshot.json()
    assert set(wire["capabilities"]) >= {"library_read_edition_v1", "library_read_action_edition_v1"}
    assert wire["items"][0]["read_content_version"] == article.content_version
    base = timezone.now() - timedelta(seconds=120)

    def command(action, revision, observed, *, edition=article.content_version):
        return {
            "mutation_id": str(uuid4()), "entity_type": "library_item", "operation": "upsert",
            "entity_id": str(item.id), "client_ts": observed.isoformat(), "payload": {
                "read_action": f"mark_{action}_edition_v1",
                "read_revision": revision, "read_content_version": edition,
            },
        }

    def visit(observed, *, edition=article.content_version):
        token = str(uuid4())
        return {
            "mutation_id": token, "entity_type": "history_event", "operation": "upsert",
            "entity_id": token, "client_ts": observed.isoformat(), "payload": {
                "library_item_id": str(item.id), "article_id": str(article.id),
                "content_version": edition, "reading_evidence": "foreground-v1",
                "event_type": "read_session", "duration_seconds": 31, "occurred_at": observed.isoformat(),
            },
        }

    def send(value, device, token="tok-alice"):
        resp = sync_client.post("/internal/push-v1", json={
            "device_id": device, "app_version": "reader-v1", "platform": "ios", "mutations": [value],
        }, headers=_auth(token))
        assert resp.status_code == 200
        return resp.json()["results"][0]

    empty = sync_client.post("/internal/push-v1", json={
        "device_id": "empty-test", "platform": "ios", "app_version": "test", "mutations": [],
    }, headers=_auth("tok-alice"))
    assert empty.status_code == 422  # Client legitimately performs an empty delta pull, not an empty push.
    assert not SyncCursor.objects.filter(device_id="empty-test").exists()
    empty_pull = sync_client.get("/pull", query_params={"cursor": 0, "device_id": "before-reads"},
                                 headers=_auth("tok-alice"))
    assert empty_pull.status_code == 200 and empty_pull.json()["changes"] == []

    observation=visit(base)
    original=send(observation, "phone-one")
    assert original["status"] == "applied" and original["merged_payload"]["reading_evidence"] == "foreground-v1"
    assert ReadingHistoryEvent.objects.filter(user=alice).count() == 1
    assert discover_recent_visits(alice).count() == 1
    # A retry on another device is the same intent, not a new history entry.
    retry=send(observation, "tablet-two")
    assert retry == original | {"status":"duplicate_ignored"}
    foreign=send(observation, "other-device", "tok-bob")
    assert foreign["status"] == "rejected" and foreign["merged_payload"] is None
    assert not ReadingHistoryEvent.objects.filter(user=bob).exists()
    assert not SyncCursor.objects.filter(user=bob).exists()

    mark=command("read",0,base+timedelta(seconds=35))
    applied=send(mark,"phone-one")
    assert applied["status"]=="applied"
    assert applied["merged_payload"]["is_completed"] is True
    assert applied["merged_payload"]["read_content_version"] == article.content_version
    unread=command("unread",1,base+timedelta(seconds=45))
    result=send(unread,"tablet-two")
    assert result["status"]=="applied" and result["merged_payload"]["read_revision"]==2
    assert not discover_recent_visits(alice).exists()
    assert send(mark,"phone-one") == applied | {"status":"duplicate_ignored"}  # recorded past fact only
    changed=mark | {"payload":mark["payload"] | {"read_action":"mark_unread_edition_v1"}}
    assert send(changed,"tablet-two")["error_code"]=="mutation_identity_conflict"
    assert send(command("read",1,base+timedelta(seconds=50)),"phone-one")["error_code"]=="read_revision_conflict"
    assert send(command("read",2,base+timedelta(seconds=30)),"phone-one")["error_code"]=="stale_progress"
    item.refresh_from_db()
    assert not item.is_completed and item.read_revision==2

    old_edition=article.content_version
    CanonicalArticle.objects.filter(pk=article.pk).update(content_version=old_edition+1)
    assert send(command("read",2,base+timedelta(seconds=53),edition=old_edition),"stale-only")["error_code"]=="stale_edition"
    assert send(visit(base+timedelta(seconds=55),edition=old_edition),"tablet-two")["status"]=="rejected"
    changed_visit=observation | {"payload":observation["payload"] | {"content_version":old_edition+1}}
    assert send(changed_visit,"tablet-two")["error_code"]=="read_session_intent_conflict"
    item.refresh_from_db()
    assert item.read_revision==2 and not item.is_completed
    assert ReadingHistoryEvent.objects.count()==1
    assert not SyncCursor.objects.filter(device_id="stale-only").exists()
    pull=sync_client.get("/pull",query_params={"cursor":0,"device_id":"third-device"},headers=_auth("tok-alice"))
    assert pull.status_code==200
    assert "_read_intent_sha256" not in pull.content.decode()
