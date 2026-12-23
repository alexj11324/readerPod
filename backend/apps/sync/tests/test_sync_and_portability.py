import hashlib
import io
import json
import xml.etree.ElementTree as ET
import zipfile
from datetime import timedelta
from types import SimpleNamespace
from uuid import uuid4

import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.test import Client
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.audio.service import audio_store
from apps.extended.service import document_binary_store
from apps.extraction.models import TranscriptDocument
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, build_r2_content_key, content_store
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
from apps.sync.service import _purge_owner_application_storage, export_archive_store
from apps.translation.models import (
    TranslationArtifact,
    TranslationJob,
    TranslationQuotaLedger,
    TranslationSegment,
    UserLanguagePreference,
)
from apps.translation.service import build_r2_translation_key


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


def _push_read(client, item, shape, at, fields, *, mutation_id=None, device="phone-one"):
    response = client.post(
        "/push",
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
        return client.get("/sync/snapshot?" + urlencode(query), headers=as_user)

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
    # A genuine update to this owner's stream invalidates the old generation.
    result = _push_read(sync_client, saved[1], "reading_progress", now, {"progress_ratio": 0.4})
    assert result["status"] == "applied"
    invalid = read(restart["next_page_token"])
    assert invalid.status_code == 409
    assert invalid.json() == {"detail": "refresh_recent_history"}
    assert "no-store" in invalid.headers["Cache-Control"]


@pytest.mark.django_db
def test_unpublished_double_prefixed_sync_paths_are_not_registered(client, sync_client, sync_users):
    headers = _auth("tok-alice")
    owner = sync_users["alice"]
    _, item = _seed_library_item(owner)
    device = "offline-device-test"
    before = (
        SyncCursor.objects.filter(user=owner).count(),
        SyncChangeLog.objects.filter(user=owner).count(),
    )
    payload = {
        "device_id": device,
        "platform": "ios",
        "app_version": "test",
        "mutations": [{
            "mutation_id": str(uuid4()),
            "entity_type": "reading_progress",
            "operation": "upsert",
            "entity_id": str(item.id),
            "client_ts": timezone.now().isoformat(),
            "payload": {"progress_ratio": 0.4},
        }],
    }
    pull_query = {"cursor": 0, "device_id": device}
    snapshot_query = {"entity_type": "library_item"}

    def push(path):
        return client.post(path, payload, content_type="application/json", headers=headers)

    legacy = {
        "push": push("/v1/sync/sync/push").status_code,
        "pull": client.get("/v1/sync/sync/pull", pull_query, headers=headers).status_code,
        "snapshot": client.get("/v1/sync/sync/snapshot", snapshot_query, headers=headers).status_code,
    }
    assert legacy == {"push": 404, "pull": 404, "snapshot": 404}
    assert (
        SyncCursor.objects.filter(user=owner).count(),
        SyncChangeLog.objects.filter(user=owner).count(),
    ) == before

    pushed = push("/v1/sync/push")
    assert pushed.status_code == 200
    assert pushed.json()["results"][0]["status"] == "applied"
    assert client.get("/v1/sync/pull", pull_query, headers=headers).status_code == 200
    assert client.get("/v1/sync/snapshot", snapshot_query, headers=headers).status_code == 200
    assert client.get("/v1/sync/snapshot", snapshot_query).status_code == 401


@pytest.mark.django_db
def test_verified_reading_session_saved_revisit_replay_and_legacy(sync_client, sync_users):
    user = sync_users["alice"]
    article, item = _seed_library_item(user)
    alice, bob = _auth("tok-alice"), _auth("tok-bob")
    base = timezone.now() - timedelta(hours=1)
    route = "/snapshot?entity_type=recent_read"

    def push(event_id, measured, owner=alice, **kwargs):
        payload = {
            "article_id": str(article.pk), "library_item_id": str(item.pk),
            "content_version": article.content_version, "event_type": "read_session",
            "reading_evidence": "foreground-v1", "duration_seconds": 60,
            "occurred_at": measured.isoformat(), **kwargs,
        }
        res = sync_client.post("/push", headers=owner, json={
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
    assert mutate(23, {"read_action": "mark_unread"})["error_code"] == "read_revision_conflict"
    mark = {"read_action": "mark_unread", "read_revision": 0}
    ack = mutate(24, mark)
    assert ack["status"] == "applied"
    assert ack["merged_payload"]["read_revision"] == 1
    assert ack["merged_payload"]["is_completed"] is False
    assert mutate(25, complete, older_shape)["error_code"] == "read_revision_conflict"
    assert mutate(26, {**complete, "read_revision": 0})["error_code"] == "read_revision_conflict"
    assert mutate(23, {**complete, "read_revision": 1})["error_code"] == "stale_progress"
    assert mutate(27, {**mark, "read_action": "mark_read"})["error_code"] == "read_revision_conflict"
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
            f"/pull?cursor={cursor}&device_id=tablet-two", headers=_auth(owner),
        )
        assert result.status_code == 200 and not result.json()["resync_required"]
        return result.json()

    def snapshot():
        response = sync_client.get("/snapshot?entity_type=library_item", headers=headers)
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
        "/push",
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
        "/push",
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
        "/push",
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
        "/push",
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
        "/pull",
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
        "/snapshot",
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
        "/push",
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
        "/pull",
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
@pytest.mark.usefixtures("revenuecat_test_settings")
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
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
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
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "id": "rc-evt-001",
                "type": "INITIAL_PURCHASE",
                "app_user_id": str(alice.id),
                "product_id": "readerpod_pro_annual",
                "event_timestamp_ms": 1700000001000,
                "expiration_at_ms": 1900000000000,
            },
        },
        headers={"Authorization": "Bearer readerpod-test-fixture"},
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
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "id": "rc-evt-001",
                "type": "INITIAL_PURCHASE",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1700000001000,
            },
        },
        headers={"Authorization": "Bearer readerpod-test-fixture"},
    )
    assert dup.status_code == 200
    assert dup.json()["status"] == "ignored_duplicate"

    # Out-of-order older timestamp -> ignored_stale
    stale = sync_client.post(
        "/billing/webhooks/revenuecat",
        json={
            "api_version": "1.0",
            "event": {
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "id": "rc-evt-000-stale",
                "type": "EXPIRATION",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1600000000000,
            },
        },
        headers={"Authorization": "Bearer readerpod-test-fixture"},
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
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "id": "rc-evt-002-expire",
                "type": "EXPIRATION",
                "app_user_id": str(alice.id),
                "event_timestamp_ms": 1700000009000,
            },
        },
        headers={"Authorization": "Bearer readerpod-test-fixture"},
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


def _seed_translation_bundle(
    *,
    article: CanonicalArticle,
    visibility_zone: str,
    owner: UserProfile | None,
    translated_text: str,
) -> tuple[TranslationArtifact, list[str]]:
    raw_key = build_r2_translation_key(
        article_id=article.id,
        content_version=article.content_version,
        target_lang="zh-Hans",
        visibility_zone=visibility_zone,
        owner_user_id=owner.id if owner else None,
    )
    artifact = TranslationArtifact.objects.create(
        article=article,
        content_version=article.content_version,
        source_lang="en",
        target_lang="zh-Hans",
        visibility_zone=visibility_zone,
        owner_user=owner,
        prompt_version="v1",
        status=TranslationArtifact.Status.COMPLETED,
        r2_translation_key=raw_key,
    )
    blocks = [
        {
            "locator_id": "blk_v1_0000_a1b2c3d4",
            "segment_index": 0,
            "status": "completed",
            "is_passthrough": False,
            "translated_text": translated_text,
            "translated_rich_spans": [],
        }
    ]
    TranslationSegment.objects.create(
        artifact=artifact,
        segment_index=0,
        locator_ids=["blk_v1_0000_a1b2c3d4"],
        translated_blocks=blocks,
        status=TranslationSegment.Status.COMPLETED,
    )
    article_content_repo.write_translation_content(artifact, translated_blocks=blocks, save_artifact=True)
    if owner is not None:
        TranslationJob.objects.create(
            idempotency_key=f"idem-tr-{uuid4().hex[:12]}",
            user=owner,
            article=article,
            artifact=artifact,
            target_lang="zh-Hans",
            status=TranslationArtifact.Status.COMPLETED,
        )
    return artifact, [raw_key, artifact.r2_markdown_key, artifact.r2_sidecar_key]


@pytest.mark.django_db
def test_owner_storage_purge_clears_only_target_account_translations_and_files(sync_users):
    alice = sync_users["alice"]
    bob = sync_users["bob"]

    # 1. Zone A public article + public shared translation (MUST survive Alice's purge!)
    pub_article, _ = _seed_library_item(
        alice,
        title="Public Shared Article",
        url="https://public.example.com/shared",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    pub_translation, pub_tr_keys = _seed_translation_bundle(
        article=pub_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner=None,
        translated_text="公共目录共享译文",
    )

    # 2. Alice Zone C private article, private translations (on BOTH private AND public articles),
    #    quota/preference rows, transcript, highlights, export ZIP, PDF/EPUB originals, private audio.
    priv_article, priv_item = _seed_library_item(
        alice,
        title="Alice Private Capture",
        url="https://private.example.com/alice-capture",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    alice_priv_tr, alice_priv_tr_keys = _seed_translation_bundle(
        article=priv_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="爱丽丝私有文章译文",
    )
    alice_pub_override_tr, alice_pub_override_keys = _seed_translation_bundle(
        article=pub_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="爱丽丝针对公开文章的个人译文",
    )
    TranslationQuotaLedger.objects.create(user=alice, period_key="2026-12", input_tokens=100, output_tokens=80)
    UserLanguagePreference.objects.create(user=alice, default_reader_mode="bilingual")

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
    export_archive_store.put_bytes(f"exports/{alice.id}/old-export.zip", b"PK\x03\x04alice")
    alice_pdf = f"private/{alice.id}/pdfs/{uuid4()}.pdf"
    alice_epub = f"private/{alice.id}/epubs/{uuid4()}.epub"
    alice_audio = f"private/{alice.id}/audio/{uuid4()}/0.m4a"
    document_binary_store.put_bytes(alice_pdf, b"synthetic-alice-pdf")
    document_binary_store.put_bytes(alice_epub, b"synthetic-alice-epub")
    audio_store.put_bytes(alice_audio, b"synthetic-alice-audio")

    # 3. Bob Zone C private article, private translation, quota, preference, files (MUST remain untouched!)
    bob_article, bob_item = _seed_library_item(
        bob,
        title="Bob Private Capture",
        url="https://private.example.com/bob-capture",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    bob_tr, bob_tr_keys = _seed_translation_bundle(
        article=bob_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=bob,
        translated_text="鲍勃私有文章译文",
    )
    TranslationQuotaLedger.objects.create(user=bob, period_key="2026-12", input_tokens=50, output_tokens=40)
    UserLanguagePreference.objects.create(user=bob, default_reader_mode="full_translation")
    export_archive_store.put_bytes(f"exports/{bob.id}/bob-export.zip", b"PK\x03\x04bob")
    bob_pdf = f"private/{bob.id}/pdfs/{uuid4()}.pdf"
    bob_audio = f"private/{bob.id}/audio/{uuid4()}/0.m4a"
    document_binary_store.put_bytes(bob_pdf, b"synthetic-bob-pdf")
    audio_store.put_bytes(bob_audio, b"synthetic-bob-audio")

    # 4. Unattributable historical shared cache entry (MUST NOT be touched by per-owner purge!)
    historical_cache_key = "cache/translations/v2/zh-Hans/unattributed-legacy-entry.json"
    content_store.put_json(historical_cache_key, {"translated_text": "历史共享缓存"})

    alice_id = alice.id
    report = _purge_owner_application_storage(user=alice)

    assert report.r2_verified_empty is True
    assert report.deleted_r2_prefixes == [f"private/{alice_id}/", f"exports/{alice_id}/"]
    assert report.pg_rows_deleted["user_profile"] == 1
    assert report.pg_rows_deleted["private_translations"] == 2
    assert report.pg_rows_deleted["private_translation_segments"] == 2
    assert report.pg_rows_deleted["translation_jobs"] == 2
    assert report.pg_rows_deleted["translation_quota_ledgers"] == 1
    assert report.pg_rows_deleted["user_language_preferences"] == 1
    assert report.r2_objects_deleted == 12  # article + 6 translation objs + transcript + export + pdf + epub + audio

    # Alice's PG rows & R2/local objects are 100% gone
    assert not UserProfile.objects.filter(id=alice_id).exists()
    assert not LibraryItem.objects.filter(user_id=alice_id).exists()
    assert not Highlight.objects.filter(user_id=alice_id).exists()
    assert not CanonicalArticle.objects.filter(id=priv_article.id).exists()
    assert not TranscriptDocument.objects.filter(owner_user_id=alice_id).exists()
    assert not TranslationArtifact.objects.filter(id__in=[alice_priv_tr.id, alice_pub_override_tr.id]).exists()
    assert not TranslationSegment.objects.filter(artifact_id__in=[alice_priv_tr.id, alice_pub_override_tr.id]).exists()
    assert not TranslationJob.objects.filter(user_id=alice_id).exists()
    assert not TranslationQuotaLedger.objects.filter(user_id=alice_id).exists()
    assert not UserLanguagePreference.objects.filter(user_id=alice_id).exists()
    assert all(content_store.get_text(k) is None for k in alice_priv_tr_keys + alice_pub_override_keys)
    assert document_binary_store.get_bytes(alice_pdf) is None
    assert document_binary_store.get_bytes(alice_epub) is None
    assert audio_store.get_bytes(alice_audio) is None
    assert export_archive_store.list_prefix(f"exports/{alice_id}/") == []

    # Bob's account, translations, files, and exports are 100% untouched
    assert UserProfile.objects.filter(id=bob.id).exists()
    assert LibraryItem.objects.filter(id=bob_item.id, user=bob).exists()
    assert CanonicalArticle.objects.filter(id=bob_article.id, owner_user=bob).exists()
    assert content_store.get_json(bob_article.r2_content_key) is not None
    assert TranslationArtifact.objects.filter(id=bob_tr.id, owner_user=bob).exists()
    assert TranslationSegment.objects.filter(artifact_id=bob_tr.id).exists()
    assert TranslationJob.objects.filter(user=bob).count() == 1
    assert TranslationQuotaLedger.objects.filter(user=bob).count() == 1
    assert UserLanguagePreference.objects.filter(user=bob).exists()
    assert all(content_store.get_text(k) is not None for k in bob_tr_keys)
    assert document_binary_store.get_bytes(bob_pdf) == b"synthetic-bob-pdf"
    assert audio_store.get_bytes(bob_audio) == b"synthetic-bob-audio"
    assert export_archive_store.get_bytes(f"exports/{bob.id}/bob-export.zip") == b"PK\x03\x04bob"

    # Public Zone A article, public translation, and historical shared cache are 100% untouched
    assert CanonicalArticle.objects.filter(id=pub_article.id).exists()
    assert content_store.get_json(pub_article.r2_content_key) is not None
    assert TranslationArtifact.objects.filter(id=pub_translation.id, owner_user__isnull=True).exists()
    assert TranslationSegment.objects.filter(artifact_id=pub_translation.id).exists()
    assert all(content_store.get_text(k) is not None for k in pub_tr_keys)
    assert content_store.get_json(historical_cache_key) == {"translated_text": "历史共享缓存"}

    # Storage purge helper NEVER fabricates ErasureRequest or ErasureAuditReceipt rows
    assert not ErasureRequest.objects.exists()
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
@pytest.mark.parametrize("remaining_store", ["content", "original", "export", "audio"])
def test_owner_storage_purge_fails_closed_when_owner_keys_remain(sync_users, monkeypatch, remaining_store):
    owner = sync_users["alice"]
    article, item = _seed_library_item(owner, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    tr, _ = _seed_translation_bundle(
        article=article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=owner,
        translated_text="残留校验译文",
    )
    original_key = f"private/{owner.id}/epubs/{uuid4()}.epub"
    export_key = f"exports/{owner.id}/residual.zip"
    audio_key = f"private/{owner.id}/audio/{uuid4()}/0.m4a"

    if remaining_store == "content":
        monkeypatch.setattr(content_store, "delete_prefix", lambda prefix: 0)
    elif remaining_store == "original":
        document_binary_store.put_bytes(original_key, b"synthetic-undrained-original")
        monkeypatch.setattr(document_binary_store, "delete_local_prefix", lambda prefix: 0)
    elif remaining_store == "export":
        export_archive_store.put_bytes(export_key, b"PK\x03\x04residual")
        monkeypatch.setattr(export_archive_store, "delete_prefix", lambda prefix: 0)
    else:
        audio_store.put_bytes(audio_key, b"synthetic-undrained-audio")
        monkeypatch.setattr(audio_store, "delete_local_prefix", lambda prefix: 0)

    with pytest.raises(RuntimeError, match="could not be verified empty"):
        _purge_owner_application_storage(user=owner)

    # PostgreSQL transaction MUST have rolled back cleanly (zero partial deletion, zero false receipt)
    assert UserProfile.objects.filter(id=owner.id).exists()
    assert LibraryItem.objects.filter(id=item.id, user=owner).exists()
    assert TranslationArtifact.objects.filter(id=tr.id, owner_user=owner).exists()
    assert TranslationSegment.objects.filter(artifact_id=tr.id).exists()
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_erasure_fails_closed_when_clerk_secret_key_missing_and_enforces_status_ownership(
    sync_client, sync_users, monkeypatch
):
    monkeypatch.delenv("CLERK_SECRET_KEY", raising=False)

    def forbidden_clerk_delete(*args, **kwargs):
        pytest.fail("Clerk API must never be called when CLERK_SECRET_KEY is missing")

    monkeypatch.setattr(httpx, "delete", forbidden_clerk_delete)

    owner = sync_users["alice"]
    article, item = _seed_library_item(owner, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    tr, tr_keys = _seed_translation_bundle(
        article=article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=owner,
        translated_text="保留中的译文",
    )
    existing_job = ErasureRequest.objects.create(
        user_id=owner.id,
        clerk_user_id=owner.clerk_user_id,
        status=ErasureRequest.Status.COMPLETED,
        receipt_token_hash=hashlib.sha256(b"fixture-prior-receipt").hexdigest(),
    )
    ErasureAuditReceipt.objects.create(
        erasure_request_id=existing_job.id,
        user_id_sha256="0" * 64,
        r2_verified_empty=True,
        clerk_deleted=True,
    )

    route = "/account/erasure-requests"
    payload = {"confirmation_phrase": "DELETE MY ACCOUNT"}
    headers = _auth("tok-alice")

    # Unauthenticated requests rejected (including legacy query-token lookups)
    assert sync_client.post(route, json=payload).status_code == 401
    assert sync_client.get(f"{route}/{existing_job.id}").status_code == 401
    assert (
        sync_client.get(f"{route}/{existing_job.id}?receipt_token=fixture-prior-receipt").status_code
        == 401
    )

    # Wrong confirmation phrase -> 400
    bad = sync_client.post(route, json={"confirmation_phrase": "delete"}, headers=headers)
    assert bad.status_code == 400
    assert bad["Cache-Control"] == "private, no-store"
    assert bad["Vary"] == "Authorization"
    assert bad.json()["error_code"] == "invalid_erasure_request"

    # Missing CLERK_SECRET_KEY -> fail closed with non-cacheable 503, zero deletion & zero receipt
    held = sync_client.post(route, json=payload, headers=headers)
    assert held.status_code == 503
    assert held["Cache-Control"] == "private, no-store"
    assert held["Vary"] == "Authorization"
    assert held.json()["error_code"] == "account_erasure_unavailable"
    assert "CLERK_SECRET_KEY" in held.json()["message"]
    assert "receipt" not in held.json()

    # GET returns real status for owning authenticated user, 404 for other user / unknown UUID
    owner_status = sync_client.get(f"{route}/{existing_job.id}", headers=headers)
    assert owner_status.status_code == 200
    assert owner_status["Cache-Control"] == "private, no-store"
    assert owner_status["Vary"] == "Authorization"
    assert owner_status.json()["job_id"] == str(existing_job.id)
    assert owner_status.json()["status"] == "completed"
    assert owner_status.json()["receipt"]["clerk_deleted"] is True

    other_user_resp = sync_client.get(f"{route}/{existing_job.id}", headers=_auth("tok-bob"))
    assert other_user_resp.status_code == 404
    assert other_user_resp["Cache-Control"] == "private, no-store"
    assert other_user_resp["Vary"] == "Authorization"

    other_with_token = sync_client.get(
        f"{route}/{existing_job.id}?receipt_token=fixture-prior-receipt",
        headers=_auth("tok-bob"),
    )
    assert other_with_token.status_code == 404

    unknown_resp = sync_client.get(f"{route}/{uuid4()}", headers=headers)
    assert unknown_resp.status_code == 404

    # Owner's account, library, and translations remain 100% untouched after 503 fail-closed
    assert UserProfile.objects.filter(id=owner.id).exists()
    assert LibraryItem.objects.filter(id=item.id, user=owner).exists()
    assert TranslationArtifact.objects.filter(id=tr.id, owner_user=owner).exists()
    assert all(content_store.get_text(k) is not None for k in tr_keys)
    assert ErasureAuditReceipt.objects.count() == 1


@pytest.mark.django_db
def test_verified_account_erasure_deletes_clerk_purges_zone_bc_and_preserves_zone_a_and_peers(
    sync_client, sync_users, monkeypatch
):
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_verified_erasure_secret")

    alice = sync_users["alice"]
    bob = sync_users["bob"]
    alice_id = alice.id

    # 1. Zone A public article + public shared translation + historical cache (MUST survive!)
    pub_article, _ = _seed_library_item(
        alice,
        title="Public Shared Article",
        url="https://public.example.com/shared-erasure",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    pub_translation, pub_tr_keys = _seed_translation_bundle(
        article=pub_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner=None,
        translated_text="公共目录共享译文",
    )
    historical_cache_key = "cache/translations/v2/zh-Hans/unattributed-erasure-legacy.json"
    content_store.put_json(historical_cache_key, {"translated_text": "历史共享缓存"})

    # 2. Alice Zone B/C rows + R2/local blobs (MUST be 100% purged!)
    priv_article, priv_item = _seed_library_item(
        alice,
        title="Alice Private Capture",
        url="https://private.example.com/alice-erasure",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    alice_priv_tr, alice_priv_tr_keys = _seed_translation_bundle(
        article=priv_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="爱丽丝私有文章译文",
    )
    alice_pub_override_tr, alice_pub_override_keys = _seed_translation_bundle(
        article=pub_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="爱丽丝针对公开文章的个人译文",
    )
    TranslationQuotaLedger.objects.create(
        user=alice, period_key="2026-12", input_tokens=100, output_tokens=80
    )
    UserLanguagePreference.objects.create(user=alice, default_reader_mode="bilingual")
    priv_transcript_key = f"private/{alice_id}/{priv_article.id}/transcript.json"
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
    Note.objects.create(
        user=alice,
        library_item=priv_item,
        locator_id="blk_v1_0000_a1b2c3d4",
        body="Private note to erase",
    )
    export_archive_store.put_bytes(f"exports/{alice_id}/old-export.zip", b"PK\x03\x04alice")
    alice_pdf = f"private/{alice_id}/pdfs/{uuid4()}.pdf"
    alice_audio = f"private/{alice_id}/audio/{uuid4()}/0.m4a"
    document_binary_store.put_bytes(alice_pdf, b"synthetic-alice-pdf")
    audio_store.put_bytes(alice_audio, b"synthetic-alice-audio")

    # 3. Bob peer account & Zone C private data (MUST remain 100% untouched!)
    bob_article, bob_item = _seed_library_item(
        bob,
        title="Bob Private Capture",
        url="https://private.example.com/bob-erasure",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
    )
    bob_tr, bob_tr_keys = _seed_translation_bundle(
        article=bob_article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=bob,
        translated_text="鲍勃私有文章译文",
    )
    export_archive_store.put_bytes(f"exports/{bob.id}/bob-export.zip", b"PK\x03\x04bob")

    clerk_calls: list[dict[str, object]] = []

    def fake_clerk_delete(url: str, *, headers: dict[str, str], timeout: object):
        clerk_calls.append({"url": url, "headers": headers, "timeout": timeout})
        return httpx.Response(
            200,
            json={"id": alice.clerk_user_id, "object": "user", "deleted": True},
        )

    monkeypatch.setattr(httpx, "delete", fake_clerk_delete)

    resp = sync_client.post(
        "/account/erasure-requests",
        json={"confirmation_phrase": "DELETE MY ACCOUNT"},
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 202
    assert resp["Cache-Control"] == "private, no-store"
    assert resp["Vary"] == "Authorization"

    # Verified Clerk DELETE call was issued with secret key and exact subject
    assert len(clerk_calls) == 1
    assert clerk_calls[0]["url"] == f"https://api.clerk.com/v1/users/{alice.clerk_user_id}"
    assert clerk_calls[0]["headers"]["Authorization"] == "Bearer sk_test_verified_erasure_secret"
    assert isinstance(clerk_calls[0]["timeout"], httpx.Timeout)

    body = resp.json()
    job_id = body["job_id"]
    assert body["status"] == "completed"
    assert body["receipt_token"] is None
    receipt = body["receipt"]
    assert receipt is not None
    assert receipt["clerk_deleted"] is True
    assert receipt["r2_verified_empty"] is True
    assert receipt["deleted_r2_prefixes"] == [f"private/{alice_id}/", f"exports/{alice_id}/"]
    assert receipt["r2_objects_deleted"] >= 11
    assert receipt["pg_rows_deleted"]["user_profile"] == 1
    assert receipt["pg_rows_deleted"]["private_translations"] == 2
    assert len(receipt["user_id_sha256"]) == 64

    # Alice's Postgres rows and Zone C/export R2 objects are 100% gone
    assert not UserProfile.objects.filter(id=alice_id).exists()
    assert not LibraryItem.objects.filter(user_id=alice_id).exists()
    assert not Highlight.objects.filter(user_id=alice_id).exists()
    assert not Note.objects.filter(user_id=alice_id).exists()
    assert not CanonicalArticle.objects.filter(id=priv_article.id).exists()
    assert not TranscriptDocument.objects.filter(owner_user_id=alice_id).exists()
    assert not TranslationArtifact.objects.filter(
        id__in=[alice_priv_tr.id, alice_pub_override_tr.id]
    ).exists()
    assert not TranslationQuotaLedger.objects.filter(user_id=alice_id).exists()
    assert not UserLanguagePreference.objects.filter(user_id=alice_id).exists()
    assert all(
        content_store.get_text(k) is None for k in alice_priv_tr_keys + alice_pub_override_keys
    )
    assert document_binary_store.get_bytes(alice_pdf) is None
    assert audio_store.get_bytes(alice_audio) is None
    assert export_archive_store.list_prefix(f"exports/{alice_id}/") == []

    # Persisted ErasureRequest retains clerk_user_id for anti-resurrection fencing (#307)
    stored_req = ErasureRequest.objects.get(id=job_id)
    assert stored_req.status == ErasureRequest.Status.COMPLETED
    assert stored_req.clerk_user_id == alice.clerk_user_id
    stored_receipt = ErasureAuditReceipt.objects.get(erasure_request_id=stored_req.id)
    assert stored_receipt.clerk_deleted is True
    assert stored_receipt.r2_verified_empty is True

    # Zone A public content & historical cache survive 100% intact
    assert CanonicalArticle.objects.filter(id=pub_article.id).exists()
    assert content_store.get_json(pub_article.r2_content_key) is not None
    assert TranslationArtifact.objects.filter(
        id=pub_translation.id, owner_user__isnull=True
    ).exists()
    assert all(content_store.get_text(k) is not None for k in pub_tr_keys)
    assert content_store.get_json(historical_cache_key) == {"translated_text": "历史共享缓存"}

    # Bob's peer account & data survive 100% intact
    assert UserProfile.objects.filter(id=bob.id).exists()
    assert LibraryItem.objects.filter(id=bob_item.id, user=bob).exists()
    assert CanonicalArticle.objects.filter(id=bob_article.id, owner_user=bob).exists()
    assert TranslationArtifact.objects.filter(id=bob_tr.id, owner_user=bob).exists()
    assert all(content_store.get_text(k) is not None for k in bob_tr_keys)
    assert export_archive_store.get_bytes(f"exports/{bob.id}/bob-export.zip") == b"PK\x03\x04bob"

    # GET status returns real receipt for Alice, 404 for Bob or unknown job_id
    poll_owner = sync_client.get(f"/account/erasure-requests/{job_id}", headers=_auth("tok-alice"))
    assert poll_owner.status_code == 200
    assert poll_owner.json()["job_id"] == job_id
    assert poll_owner.json()["status"] == "completed"
    assert poll_owner.json()["receipt"]["receipt_id"] == receipt["receipt_id"]
    assert sync_client.get(f"/account/erasure-requests/{job_id}", headers=_auth("tok-bob")).status_code == 404
    assert sync_client.get(f"/account/erasure-requests/{uuid4()}", headers=_auth("tok-alice")).status_code == 404


@pytest.mark.django_db
@pytest.mark.parametrize("clerk_status", [204, 404])
def test_verified_account_erasure_treats_clerk_204_and_404_as_deleted(
    sync_client, sync_users, monkeypatch, clerk_status
):
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_status_codes")
    alice = sync_users["alice"]
    alice_id = alice.id
    _seed_library_item(alice, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)

    monkeypatch.setattr(httpx, "delete", lambda *args, **kwargs: httpx.Response(clerk_status))

    resp = sync_client.post(
        "/account/erasure-requests",
        json={"confirmation_phrase": "DELETE MY ACCOUNT"},
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 202
    assert resp.json()["status"] == "completed"
    assert resp.json()["receipt"]["clerk_deleted"] is True
    assert resp.json()["receipt"]["r2_verified_empty"] is True
    assert not UserProfile.objects.filter(id=alice_id).exists()
    assert ErasureAuditReceipt.objects.count() == 1


@pytest.mark.django_db
@pytest.mark.parametrize(
    "clerk_outcome",
    [
        httpx.Response(401, json={"errors": [{"message": "invalid secret"}]}),
        httpx.Response(403, json={"errors": [{"message": "forbidden"}]}),
        httpx.Response(500, json={"errors": [{"message": "clerk internal error"}]}),
        httpx.Response(503, json={"errors": [{"message": "clerk unavailable"}]}),
        httpx.Response(200, json={"id": "clerk_sync_alice", "deleted": False}),
        httpx.TimeoutException("clerk timed out"),
    ],
)
def test_verified_account_erasure_fails_closed_on_clerk_errors_without_deleting_or_fabricating_receipt(
    sync_client, sync_users, monkeypatch, clerk_outcome
):
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_clerk_failure")
    alice = sync_users["alice"]
    article, item = _seed_library_item(alice, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    tr, tr_keys = _seed_translation_bundle(
        article=article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="失败时不应该删除的译文",
    )

    def fake_delete(*args, **kwargs):
        if isinstance(clerk_outcome, Exception):
            raise clerk_outcome
        return clerk_outcome

    monkeypatch.setattr(httpx, "delete", fake_delete)

    resp = sync_client.post(
        "/account/erasure-requests",
        json={"confirmation_phrase": "DELETE MY ACCOUNT"},
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 502
    assert resp["Cache-Control"] == "private, no-store"
    assert resp["Vary"] == "Authorization"
    assert resp.json()["error_code"] == "clerk_deletion_failed"
    assert "receipt" not in resp.json()

    # Zero Postgres deletion, zero R2 deletion, zero ErasureRequest lockout, zero fabricated receipt
    assert UserProfile.objects.filter(id=alice.id).exists()
    assert LibraryItem.objects.filter(id=item.id, user=alice).exists()
    assert TranslationArtifact.objects.filter(id=tr.id, owner_user=alice).exists()
    assert all(content_store.get_text(k) is not None for k in tr_keys)
    assert not ErasureRequest.objects.exists()
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_verified_account_erasure_wrong_confirmation_phrase_returns_400_without_calling_clerk(
    sync_client, sync_users, monkeypatch
):
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_phrase_check")

    def forbidden_clerk_delete(*args, **kwargs):
        pytest.fail("Clerk API must not be called when confirmation phrase is invalid")

    monkeypatch.setattr(httpx, "delete", forbidden_clerk_delete)

    alice = sync_users["alice"]
    for bad_phrase in ("", "delete", "delete my account", "DELETE MY ACCOUNT "):
        resp = sync_client.post(
            "/account/erasure-requests",
            json={"confirmation_phrase": bad_phrase},
            headers=_auth("tok-alice"),
        )
        assert resp.status_code == 400
        assert resp["Cache-Control"] == "private, no-store"
        assert resp["Vary"] == "Authorization"
        assert resp.json()["error_code"] == "invalid_erasure_request"

    assert UserProfile.objects.filter(id=alice.id).exists()
    assert not ErasureRequest.objects.exists()
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_verified_account_erasure_rolls_back_and_omits_receipt_when_r2_purge_incomplete(
    sync_client, sync_users, monkeypatch
):
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_r2_rollback")
    alice = sync_users["alice"]
    article, item = _seed_library_item(alice, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    tr, _ = _seed_translation_bundle(
        article=article,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner=alice,
        translated_text="残留存储校验",
    )

    monkeypatch.setattr(httpx, "delete", lambda *args, **kwargs: httpx.Response(200))
    monkeypatch.setattr(content_store, "delete_prefix", lambda prefix: 0)

    resp = sync_client.post(
        "/account/erasure-requests",
        json={"confirmation_phrase": "DELETE MY ACCOUNT"},
        headers=_auth("tok-alice"),
    )
    assert resp.status_code == 503
    assert resp["Cache-Control"] == "private, no-store"
    assert resp["Vary"] == "Authorization"
    assert resp.json()["error_code"] == "account_erasure_failed"
    assert "receipt" not in resp.json()

    assert UserProfile.objects.filter(id=alice.id).exists()
    assert LibraryItem.objects.filter(id=item.id, user=alice).exists()
    assert TranslationArtifact.objects.filter(id=tr.id, owner_user=alice).exists()
    assert not ErasureRequest.objects.exists()
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_public_erasure_endpoints_never_auto_provision_missing_profile(sync_users, settings, monkeypatch):
    monkeypatch.delenv("CLERK_SECRET_KEY", raising=False)
    owner = sync_users["alice"]
    settings.WORKER_SHARED_SECRET = "synthetic-erasure-worker-secret"
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)

    def sign(subject: str) -> str:
        return jwt.encode(
            {
                "iss": settings.CLERK_ISSUER,
                "aud": settings.CLERK_AUDIENCE,
                "sub": subject,
                "sid": f"session-{subject}",
                "exp": int(timezone.now().timestamp()) + 300,
            },
            key,
            algorithm="RS256",
        )

    app = Client()
    unprovisioned_sub = "clerk_unprovisioned_erasure_fixture"
    body = json.dumps({"confirmation_phrase": "DELETE MY ACCOUNT"})

    # 1. Valid Worker-forwarded headers for an unprovisioned subject -> 401, ZERO profile created
    worker_resp = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={
            "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
            "X-ReaderPod-Api-User-Id": unprovisioned_sub,
        },
    )
    assert worker_resp.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=unprovisioned_sub).exists()

    # 2. Valid Worker header for unprovisioned subject MUST NOT fall through to another Bearer token
    mixed_resp = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={
            "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
            "X-ReaderPod-Api-User-Id": unprovisioned_sub,
            "Authorization": f"Bearer {sign(owner.clerk_user_id)}",
        },
    )
    assert mixed_resp.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=unprovisioned_sub).exists()

    # 3. Valid Clerk RS256 Bearer JWT for an unprovisioned subject -> 401, ZERO profile created
    jwt_resp = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={"Authorization": f"Bearer {sign(unprovisioned_sub)}"},
    )
    assert jwt_resp.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=unprovisioned_sub).exists()

    # 4. Unprovisioned GET status lookup also returns 401 and NEVER auto-provisions a profile
    unprov_get = app.get(
        f"/v1/sync/account/erasure-requests/{uuid4()}",
        headers={"Authorization": f"Bearer {sign(unprovisioned_sub)}"},
    )
    assert unprov_get.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=unprovisioned_sub).exists()

    # 5. Active existing owner MUST still be rejected (401) when X-Worker-Secret or X-ReaderPod-Api-User-Id is present (Spec 009 FR-004)
    active_worker_only = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={
            "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
            "X-ReaderPod-Api-User-Id": owner.clerk_user_id,
        },
    )
    assert active_worker_only.status_code == 401

    active_worker_plus_jwt = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={
            "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
            "X-ReaderPod-Api-User-Id": owner.clerk_user_id,
            "Authorization": f"Bearer {sign(owner.clerk_user_id)}",
        },
    )
    assert active_worker_plus_jwt.status_code == 401

    active_pat_attempt = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={
            "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
            "X-ReaderPod-Api-User-Id": owner.clerk_user_id,
            "Authorization": "Bearer rp_live_0123456789abcdef0123456789abcdef",
        },
    )
    assert active_pat_attempt.status_code == 401
    assert UserProfile.objects.filter(id=owner.id).exists()

    # 6. Existing owner with direct valid Clerk RS256 Bearer JWT (no worker headers, no CLERK_SECRET_KEY) -> truthful 503
    existing_resp = app.post(
        "/v1/sync/account/erasure-requests",
        data=body,
        content_type="application/json",
        headers={"Authorization": f"Bearer {sign(owner.clerk_user_id)}"},
    )
    assert existing_resp.status_code == 503
    assert existing_resp["Cache-Control"] == "private, no-store"
    assert existing_resp["Vary"] == "Authorization"
    assert existing_resp.json()["error_code"] == "account_erasure_unavailable"


@pytest.mark.django_db
def test_verified_account_erasure_real_jwt_fences_erased_owner_and_allows_post_erasure_status_poll(
    sync_users, settings, monkeypatch
):
    owner = sync_users["alice"]
    peer = sync_users["bob"]
    settings.CLERK_SECRET_KEY = "sk_test_real_jwt_erasure"
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    monkeypatch.setattr("readerpod.api.mounted_artifact_id", lambda: None)

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(
        get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key())
    )
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)
    monkeypatch.setattr(
        httpx,
        "delete",
        lambda url, headers, timeout: httpx.Response(
            200, json={"id": owner.clerk_user_id, "deleted": True}
        ),
    )

    def sign(subject: str) -> str:
        return jwt.encode(
            {
                "iss": settings.CLERK_ISSUER,
                "aud": settings.CLERK_AUDIENCE,
                "sub": subject,
                "sid": f"session-{subject}",
                "exp": int(timezone.now().timestamp()) + 300,
            },
            key,
            algorithm="RS256",
        )

    app = Client()
    owner_headers = {"Authorization": f"Bearer {sign(owner.clerk_user_id)}"}
    peer_headers = {"Authorization": f"Bearer {sign(peer.clerk_user_id)}"}

    # 1. Verified erasure completes with 202 and deletes Alice's profile
    post_resp = app.post(
        "/v1/sync/account/erasure-requests",
        data=json.dumps({"confirmation_phrase": "DELETE MY ACCOUNT"}),
        content_type="application/json",
        headers=owner_headers,
    )
    assert post_resp.status_code == 202
    job_id = post_resp.json()["job_id"]
    assert post_resp.json()["status"] == "completed"
    assert post_resp.json()["receipt"]["clerk_deleted"] is True
    assert not UserProfile.objects.filter(id=owner.id).exists()

    # 2. Stale JWT for erased owner is locked out of product APIs & cannot resurrect profile
    assert app.get("/v1/library/items", headers=owner_headers).status_code == 401
    init_erased = app.post(
        "/v1/users/session/initialize",
        data="{}",
        content_type="application/json",
        headers=owner_headers,
    )
    assert init_erased.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=owner.clerk_user_id).exists()

    # 3. Brand-new user CAN still initialize cleanly (completed ErasureRequest retains clerk_user_id)
    new_sub = "clerk_brand_new_after_erasure"
    init_new = app.post(
        "/v1/users/session/initialize",
        data="{}",
        content_type="application/json",
        headers={"Authorization": f"Bearer {sign(new_sub)}"},
    )
    assert init_new.status_code == 200
    assert UserProfile.objects.filter(clerk_user_id=new_sub).exists()

    # 4. Erased owner CAN still poll their own GET status endpoint (200); peer & unknown get 404
    poll_owner = app.get(f"/v1/sync/account/erasure-requests/{job_id}", headers=owner_headers)
    assert poll_owner.status_code == 200
    assert poll_owner["Cache-Control"] == "private, no-store"
    assert poll_owner["Vary"] == "Authorization"
    assert poll_owner.json()["job_id"] == job_id
    assert poll_owner.json()["status"] == "completed"
    assert poll_owner.json()["receipt"]["clerk_deleted"] is True

    assert app.get(f"/v1/sync/account/erasure-requests/{job_id}", headers=peer_headers).status_code == 404
    assert app.get(f"/v1/sync/account/erasure-requests/{uuid4()}", headers=owner_headers).status_code == 404
    assert app.get(f"/v1/sync/account/erasure-requests/{job_id}").status_code == 401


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
        response = sync_client.post("/push", headers=auth, json={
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
    snapshot = sync_client.get("/snapshot?entity_type=recent_read", headers=auth).json()
    assert snapshot["snapshot_cursor"] == initial["server_seq"]
    assert len(snapshot["items"]) == 1
    assert snapshot["items"][0]["occurred_at"] == original


@pytest.mark.django_db
@pytest.mark.parametrize("target", ["alice", "bob"])
@pytest.mark.parametrize("count", [1, 2, 7])
def test_erasing_either_reader_preserves_peer_and_public_versions(sync_users, target, count):
    """Personal translations on the same public work have separate lifetimes."""
    zone = CanonicalArticle.VisibilityZone
    copies = []
    for i in range(count):
        article, _ = _seed_library_item(
            sync_users["alice"], url=f"https://example.com/essay/{i}", visibility_zone=zone.PUBLIC
        )
        for name in [None, "bob", "alice"] if i % 2 else ["alice", "bob", None]:
            artifact, keys = _seed_translation_bundle(
                article=article,
                visibility_zone=zone.PRIVATE if name else zone.PUBLIC,
                owner=sync_users[name] if name else None,
                translated_text=f"译稿 {name} {i}",
            )
            contents = {k: content_store.get_text(k) for k in keys}
            assert all(contents.values())
            copies.append((name, artifact.pk, contents))

    report = _purge_owner_application_storage(user=sync_users[target])
    assert report.r2_verified_empty
    assert report.pg_rows_deleted["private_translations"] == count
    for name, artifact_id, contents in copies:
        retained = name != target
        assert TranslationArtifact.objects.filter(pk=artifact_id).exists() == retained
        assert TranslationSegment.objects.filter(artifact_id=artifact_id).exists() == retained
        for key, before in contents.items():
            assert content_store.get_text(key) == (before if retained else None)


@pytest.mark.django_db(transaction=True)
def test_account_erasure_runs_r2_purge_outside_transaction_and_batches_without_double_sweep(
    sync_users, settings, monkeypatch
):
    import boto3
    from django.db import connection

    from apps.sync import service as sync_service

    # 1. Verify ExportArchiveStore caches boto3 client with Config and batches delete_objects in 1,000s.
    settings.CLOUDFLARE_R2_ENDPOINT = "https://r2-sync-test.invalid"
    settings.CLOUDFLARE_R2_ACCESS_KEY_ID = "sync-ak"
    settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY = "sync-sk"
    settings.CLOUDFLARE_R2_BUCKET = "readerpod-sync-bucket"

    alice = sync_users["alice"]
    alice_keys = [f"private/{alice.id}/obj-{i}.md" for i in range(2350)] + [
        f"exports/{alice.id}/exp-0.zip"
    ]
    bucket_objects: set[str] = set(alice_keys)
    list_calls: list[str] = []
    delete_batches: list[int] = []
    single_deletes: list[str] = []
    created_clients: list[dict] = []

    class FakePaginator:
        def paginate(self, *, Bucket: str, Prefix: str):
            list_calls.append(Prefix)
            matched = sorted(k for k in bucket_objects if k.startswith(Prefix))
            return [{"Contents": [{"Key": k} for k in matched]}] if matched else [{}]

    class FakeS3Client:
        def get_paginator(self, name: str):
            assert name == "list_objects_v2"
            return FakePaginator()

        def delete_objects(self, *, Bucket: str, Delete: dict):
            objs = Delete["Objects"]
            delete_batches.append(len(objs))
            for item in objs:
                bucket_objects.discard(item["Key"])
            return {"Deleted": objs}

        def delete_object(self, *, Bucket: str, Key: str):
            single_deletes.append(Key)
            bucket_objects.discard(Key)

    shared_s3 = FakeS3Client()

    def fake_boto3_client(service_name: str, **kwargs):
        assert service_name == "s3"
        created_clients.append(kwargs)
        return shared_s3

    monkeypatch.setattr(boto3, "client", fake_boto3_client)
    monkeypatch.setattr(sync_service.export_archive_store, "_cached_client", None)
    monkeypatch.setattr(sync_service.export_archive_store, "_cached_client_key", None)
    monkeypatch.setattr(content_store, "_cached_client", None)
    monkeypatch.setattr(content_store, "_cached_client_key", None)

    # Cached client check with botocore.config.Config
    c1 = export_archive_store._client()
    c2 = export_archive_store._client()
    assert c1 is c2
    assert len(created_clients) == 1
    assert created_clients[0]["config"].connect_timeout == 5
    assert created_clients[0]["config"].read_timeout == 60
    assert created_clients[0]["config"].max_pool_connections == 16

    # Spy on _purge_r2_prefixes_for_user to verify it runs OUTSIDE transaction.atomic().
    in_atomic_during_r2_purge: list[bool] = []
    orig_purge_r2 = sync_service._purge_r2_prefixes_for_user

    def traced_purge_r2(uid):
        in_atomic_during_r2_purge.append(connection.in_atomic_block)
        return orig_purge_r2(uid)

    monkeypatch.setattr(sync_service, "_purge_r2_prefixes_for_user", traced_purge_r2)
    monkeypatch.setenv("CLERK_SECRET_KEY", "sk_test_erasure_tx_decouple")
    monkeypatch.setattr(
        httpx,
        "delete",
        lambda *args, **kwargs: httpx.Response(200, json={"deleted": True}),
    )

    erasure_req, receipt = sync_service.execute_verified_account_erasure(
        user=alice,
        confirmation_phrase="DELETE MY ACCOUNT",
    )
    assert erasure_req.status == ErasureRequest.Status.COMPLETED
    assert receipt.r2_verified_empty is True
    assert receipt.r2_objects_deleted == 2351
    assert in_atomic_during_r2_purge == [False]
    # Batched in chunks of 1,000: 1000 + 1000 + 350 for private/, plus 1 for exports/
    assert delete_batches == [1000, 1000, 350, 1]
    assert single_deletes == []
    # Single-bucket sweep: 2 prefixes × (1 list for delete + 1 list for verify) = 4 list calls, NOT 8!
    assert len(list_calls) == 4
    assert bucket_objects == set()

    # Also verify _purge_owner_application_storage runs R2 purge outside transaction.atomic().
    bob = sync_users["bob"]
    in_atomic_during_r2_purge.clear()
    report = _purge_owner_application_storage(user=bob)
    assert report.r2_verified_empty is True
    assert in_atomic_during_r2_purge == [False]

    # Verify ExportArchiveStore.delete_prefix raises RuntimeError (mapped to 503 by sync/api.py)
    # when S3 delete_objects reports partial Errors.
    class FailingDeleteS3(FakeS3Client):
        def delete_objects(self, *, Bucket: str, Delete: dict):
            return {"Errors": [{"Key": Delete["Objects"][0]["Key"], "Code": "InternalError"}]}

    bucket_objects.add(f"exports/{bob.id}/stuck.zip")
    monkeypatch.setattr(sync_service.export_archive_store, "_cached_client", FailingDeleteS3())
    with pytest.raises(RuntimeError, match="could not delete all export archive objects"):
        export_archive_store.delete_prefix(f"exports/{bob.id}/")


@pytest.mark.django_db
def test_search_user_library_filters_sql_skips_ast_parse_and_early_exits(sync_users, monkeypatch):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.extraction import markdown_content
    from apps.sync.service import search_user_library

    alice = sync_users["alice"]

    # Seed 30 markdown_v1 articles whose bodies all match "quantum" (titles do NOT match).
    articles: list[CanonicalArticle] = []
    items: list[LibraryItem] = []
    for idx in range(30):
        article = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://example.com/md-search-{idx}",
            url_hash=uuid4().hex + uuid4().hex,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            source_domain="example.com",
            title=f"Systems Paper {idx}",
            authors=["Author"],
            detected_language="en",
            content_format="markdown_v1",
            r2_markdown_key=f"public-catalog/search-{idx}/v1.md",
            content_json={"blocks": [{"plain_text": "toast-should-be-deferred"}]},
        )
        content_store.put_text(
            article.r2_markdown_key,
            f"# Heading {idx}\n\nDeep exploration of quantum error correction #{idx}.",
        )
        item = LibraryItem.objects.create(user=alice, article=article, state=LibraryItem.State.QUEUE)
        articles.append(article)
        items.append(item)

    # Seed 10 non-matching highlights + 1 matching highlight, and 10 non-matching notes + 1 matching note.
    for idx in range(10):
        Highlight.objects.create(
            user=alice,
            library_item=items[0],
            article=articles[0],
            locator_id=f"blk_v1_{idx:04d}_11111111",
            start_offset=0,
            end_offset=5,
            quoted_text=f"Unrelated quote {idx}",
        )
        Note.objects.create(
            user=alice,
            library_item=items[0],
            locator_id=f"blk_v1_{idx:04d}_11111111",
            body=f"Unrelated note {idx}",
        )
    Highlight.objects.create(
        user=alice,
        library_item=items[0],
        article=articles[0],
        locator_id="blk_v1_9999_22222222",
        start_offset=0,
        end_offset=12,
        quoted_text="Quantum highlight snippet",
    )
    Note.objects.create(
        user=alice,
        library_item=items[0],
        locator_id="blk_v1_9999_22222222",
        body="Quantum note reflection",
    )

    # AST parser MUST NEVER be called during search!
    def forbidden_ast_parse(*args, **kwargs):
        pytest.fail("search_user_library must not invoke markdown-it-py AST parser")

    monkeypatch.setattr(markdown_content, "parse_markdown_to_canonical_document", forbidden_ast_parse)
    monkeypatch.setattr(
        "apps.library.storage.parse_markdown_to_canonical_document", forbidden_ast_parse
    )

    r2_fetches: list[str] = []
    orig_get_text = content_store.get_text

    def counted_get_text(key: str):
        r2_fetches.append(key)
        return orig_get_text(key)

    monkeypatch.setattr(content_store, "get_text", counted_get_text)

    with CaptureQueriesContext(connection) as ctx:
        res = search_user_library(user=alice, q="quantum", scope="all", limit=5, offset=0)

    assert len(res["hits"]) == 5
    # Top 2 hits must be highlight (8.0) and note (7.5), followed by 3 article body hits (6.0).
    assert [h["hit_type"] for h in res["hits"][:2]] == ["highlight", "note"]
    assert all(h["hit_type"] == "article" for h in res["hits"][2:])
    # Early exit: fetched only first chunk (<= 8 articles), NOT all 30!
    assert len(r2_fetches) <= 8, f"Expected early exit without reading all 30 articles, fetched {len(r2_fetches)}"
    # Highlight & Note filtering pushed into SQL (LIKE), and content_json deferred.
    sql_joined = "\n".join(q["sql"] for q in ctx)
    assert "quoted_text" in sql_joined
    assert "sync_note" in sql_joined
    assert "content_json" not in sql_joined


@pytest.mark.django_db
def test_push_sync_mutations_batches_queries_and_idle_pull_performs_zero_writes(sync_users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.sync.service import pull_sync_deltas, push_sync_mutations

    alice = sync_users["alice"]
    items = [
        _seed_library_item(alice, title=f"Batch Item {i}", url=f"https://example.com/batch-{i}")[1]
        for i in range(10)
    ]
    now = timezone.now()

    mutations: list[dict] = []
    hl_ids: list = []
    # 25 highlights + 15 notes referencing those highlights + 10 reading_progress = 50 mutations
    for idx in range(25):
        hl_id = uuid4()
        hl_ids.append(hl_id)
        mutations.append(
            {
                "mutation_id": str(uuid4()),
                "entity_type": "highlight",
                "entity_id": str(hl_id),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {
                    "library_item_id": str(items[idx % 10].id),
                    "locator_id": "blk_v1_0000_a1b2c3d4",
                    "start_offset": idx,
                    "end_offset": idx + 5,
                    "quoted_text": f"Quote {idx}",
                    "color": "yellow",
                },
            }
        )
    for idx in range(15):
        mutations.append(
            {
                "mutation_id": str(uuid4()),
                "entity_type": "note",
                "entity_id": str(uuid4()),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {
                    "library_item_id": str(items[idx % 10].id),
                    "highlight_id": str(hl_ids[idx]),
                    "body": f"Batch note {idx}",
                },
            }
        )
    for idx in range(10):
        mutations.append(
            {
                "mutation_id": str(uuid4()),
                "entity_type": "reading_progress",
                "entity_id": str(items[idx].id),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {"progress_ratio": 0.5},
            }
        )

    with CaptureQueriesContext(connection) as push_ctx:
        push_res = push_sync_mutations(
            user=alice,
            device_id="iphone-batch-device",
            platform="ios",
            app_version="1.0.0",
            mutations=mutations,
        )

    assert len(push_res["results"]) == 50
    assert all(r["status"] == "applied" for r in push_res["results"])
    seqs = [r["server_seq"] for r in push_res["results"]]
    assert all(s is not None for s in seqs)
    assert seqs == sorted(seqs)
    assert push_res["server_cursor"] == seqs[-1]
    assert Highlight.objects.filter(user=alice).count() == 25
    assert Note.objects.filter(user=alice).count() == 15
    assert SyncChangeLog.objects.filter(user=alice).count() == 50
    # 50 mutations should take ~15 queries via bulk pre-fetch & bulk_create/bulk_update (not 250+).
    assert len(push_ctx) <= 25, f"Expected batched push queries (<=25), got {len(push_ctx)}"

    # Pull once to advance cursor for tablet device, then verify idle poll performs 0 DB writes.
    first_pull = pull_sync_deltas(
        user=alice, cursor=0, device_id="ipad-idle-poll-device", limit=100
    )
    assert len(first_pull["changes"]) == 50
    latest_cursor = first_pull["next_cursor"]

    with CaptureQueriesContext(connection) as idle_ctx:
        idle_pull = pull_sync_deltas(
            user=alice, cursor=latest_cursor, device_id="ipad-idle-poll-device", limit=100
        )

    assert idle_pull["changes"] == []
    assert idle_pull["next_cursor"] == latest_cursor
    write_queries = [
        q["sql"]
        for q in idle_ctx
        if q["sql"].lstrip().upper().startswith(("INSERT", "UPDATE", "DELETE"))
    ]
    assert write_queries == [], f"Idle pull_sync_deltas must perform 0 DB writes, got: {write_queries}"


@pytest.mark.django_db
def test_search_user_library_deterministic_pagination_across_mixed_r2_and_pg_only(sync_users):
    from apps.sync.service import search_user_library

    alice = sync_users["alice"]
    base_time = timezone.now() - timedelta(hours=2)

    # Seed 12 body-only matching articles "Article 01" .. "Article 12" saved oldest-to-newest
    # (so -saved_at is the exact reverse of alphabetical order), mixing markdown_v1 (R2) and
    # legacy pg_only (PG content_json without R2 keys) to prove unified deterministic ordering.
    for idx in range(1, 13):
        is_pg_only = idx in {2, 7}
        title = f"Article {idx:02d}"
        if is_pg_only:
            article = CanonicalArticle.objects.create(
                source_type=CanonicalArticle.SourceType.WEB,
                canonical_url=f"https://example.com/paginated-{idx:02d}",
                url_hash=uuid4().hex + uuid4().hex,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                source_domain="example.com",
                title=title,
                authors=["Author"],
                detected_language="en",
                content_format="json_v1",
                r2_markdown_key="",
                r2_content_key="",
                content_json={
                    "schema_version": 1,
                    "blocks": [
                        {
                            "locator_id": f"blk_v1_{idx:04d}_pgonly00",
                            "position": 0,
                            "block_type": "paragraph",
                            "plain_text": f"Deterministic pagination needle in PG-only {title}.",
                        }
                    ],
                },
            )
        else:
            md_key = f"public-catalog/paginated-{idx:02d}/v1.md"
            article = CanonicalArticle.objects.create(
                source_type=CanonicalArticle.SourceType.WEB,
                canonical_url=f"https://example.com/paginated-{idx:02d}",
                url_hash=uuid4().hex + uuid4().hex,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                source_domain="example.com",
                title=title,
                authors=["Author"],
                detected_language="en",
                content_format="markdown_v1",
                r2_markdown_key=md_key,
            )
            content_store.put_text(
                md_key,
                f"# {title}\n\nDeterministic pagination needle in R2 markdown {title}.",
            )
        item = LibraryItem.objects.create(user=alice, article=article, state=LibraryItem.State.QUEUE)
        LibraryItem.objects.filter(pk=item.pk).update(saved_at=base_time + timedelta(minutes=idx))

    page1 = search_user_library(user=alice, q="needle", scope="articles", limit=5, offset=0)
    page2 = search_user_library(user=alice, q="needle", scope="articles", limit=5, offset=5)
    page3 = search_user_library(user=alice, q="needle", scope="articles", limit=5, offset=10)

    p1_titles = [h["title"] for h in page1["hits"]]
    p2_titles = [h["title"] for h in page2["hits"]]
    p3_titles = [h["title"] for h in page3["hits"]]

    assert p1_titles == ["Article 01", "Article 02", "Article 03", "Article 04", "Article 05"]
    assert p2_titles == ["Article 06", "Article 07", "Article 08", "Article 09", "Article 10"]
    assert p3_titles == ["Article 11", "Article 12"]
    assert set(p1_titles).isdisjoint(p2_titles)
    assert set(p2_titles).isdisjoint(p3_titles)
    # total > offset + len(hits) signals more pages on Page 1 & Page 2; exact on final Page 3.
    assert page1["total"] > 5
    assert page2["total"] > 10
    assert page3["total"] == 12


@pytest.mark.django_db
def test_rejected_library_item_mutation_does_not_poison_shared_batch_context(sync_users):
    from apps.sync.service import push_sync_mutations

    alice = sync_users["alice"]
    _, it1 = _seed_library_item(
        alice, title="Item One", url="https://example.com/rollback-1", tags=["original"]
    )
    _, it2 = _seed_library_item(
        alice, title="Item Two", url="https://example.com/rollback-2", tags=["keep"]
    )
    # Advance it1 read_revision to 1 so read_revision=0 raises ProgressConflict.
    LibraryItem.objects.filter(pk=it1.pk).update(read_revision=1, is_favorite=False, is_pinned=False)
    it1.refresh_from_db()

    now = timezone.now()
    mut1_id = uuid4()
    mut2_id = uuid4()
    mut3_id = uuid4()

    res = push_sync_mutations(
        user=alice,
        device_id="iphone-rollback-check",
        platform="ios",
        app_version="1.0.0",
        mutations=[
            {
                "mutation_id": str(mut1_id),
                "entity_type": "library_item",
                "entity_id": str(it1.id),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {
                    "state": "archive",
                    "tags": ["poison"],
                    "is_favorite": True,
                    "read_action": "mark_read",
                    "read_revision": 0,
                },
            },
            {
                "mutation_id": str(mut2_id),
                "entity_type": "library_item",
                "entity_id": str(it1.id),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {"is_pinned": True},
            },
            {
                "mutation_id": str(mut3_id),
                "entity_type": "library_item",
                "entity_id": str(it2.id),
                "operation": "upsert",
                "base_version": None,
                "client_ts": now,
                "payload": {"state": "inbox"},
            },
        ],
    )

    assert [r["status"] for r in res["results"]] == ["rejected", "applied", "applied"]
    assert res["results"][0]["error_code"] == "read_revision_conflict"

    # Postgres row for it1 MUST retain original state/tags/is_favorite (zero poison leak!).
    it1.refresh_from_db()
    assert it1.state == LibraryItem.State.QUEUE
    assert it1.archived_at is None
    assert it1.tags == ["original"]
    assert it1.is_favorite is False
    assert it1.is_pinned is True

    it2.refresh_from_db()
    assert it2.state == LibraryItem.State.INBOX

    # SyncChangeLog for mut2 MUST also reflect clean unpoisoned fields for it1.
    log2 = SyncChangeLog.objects.get(user=alice, mutation_id=mut2_id)
    assert log2.payload_json["state"] == LibraryItem.State.QUEUE
    assert log2.payload_json["tags"] == ["original"]
    assert log2.payload_json["is_favorite"] is False
    assert log2.payload_json["is_pinned"] is True
    assert not SyncChangeLog.objects.filter(user=alice, mutation_id=mut1_id).exists()
