import hashlib
import hmac
import json
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

import pytest
from django.db import connection, connections
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.api import router
from apps.discovery.models import CatalogItem, UserDiscoveryFeedback
from apps.discovery.preference_command_api import PATH, ZERO, PreferenceCommand, _apply, _Refused
from apps.discovery.preference_command_models import (
    DiscoverPreferenceCommand,
    DiscoverPreferenceEpoch,
)
from apps.discovery.service import reset_personalization, submit_feedback
from apps.discovery.tests.test_reading_candidates import make_articles
from apps.library.models import LibraryItem
from apps.sync.models import ReadingHistoryEvent

SECRET = "synthetic-loopback-only"


@pytest.fixture
def paired_discover_artifact(monkeypatch):
    from apps.discovery.paired_rpc import EXPECTED

    artifact = "9" * 64
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: artifact)
    return {EXPECTED: artifact}


@pytest.fixture
def context(monkeypatch, settings):
    users = [
        UserProfile.objects.create(clerk_user_id="user_alice", email="alice@fixture.invalid"),
        UserProfile.objects.create(clerk_user_id="user_bob", email="bob@fixture.invalid"),
    ]
    settings.WORKER_SHARED_SECRET = SECRET
    monkeypatch.setenv("READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED", "true")
    tokens = {"tok-alice": users[0], "tok-bob": users[1]}
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, tok: tokens.get(tok))
    api = NinjaAPI(urls_namespace="test_preference_commands")
    api.add_router("/v1/discover", router)
    return TestClient(api), users


def command(inner, *, revision=0, epoch=ZERO, operation=None):
    return {
        "command_id": str(operation or uuid4()), "expected_reset_epoch": str(epoch), "expected_revision": revision,
        "command": inner,
    }


def signed(client, user, data=None, *, changes=None, different_url=None, age=0, signed_data=None):
    method = "POST" if data is not None else "GET"
    raw = json.dumps(data, separators=(",", ":")).encode() if data is not None else b""
    signed_raw = json.dumps(signed_data, separators=(",", ":")).encode() if signed_data is not None else raw
    stamp = str(int(timezone.now().timestamp()) - age)
    msg = "\n".join([
        "readerpod-preference-command-v1", method, PATH, user.clerk_user_id, stamp,
        hashlib.sha256(signed_raw).hexdigest(),
    ]).encode()
    token = "tok-alice" if user.clerk_user_id == "user_alice" else "tok-bob"
    headers = {
        "Authorization": f"Bearer {token}", "X-Worker-Secret": SECRET, "X-ReaderPod-Api-User-Id": user.clerk_user_id,
        "X-ReaderPod-Preference-Proof-V1": stamp+"."+hmac.digest(SECRET.encode(), msg, "sha256").hex(),
        "Content-Type": "application/json",
    } | (changes or {})
    return (client.post(different_url or PATH, headers=headers, body=raw) if raw
            else client.get(different_url or PATH, headers=headers))


@pytest.mark.django_db
def test_mounted_typed_preference_replays_do_not_resurrect_reset_or_undo(context, monkeypatch, paired_discover_artifact):
    client, (alice, bob) = context

    def paired(client, user, data=None, *, changes=None, **kwargs):
        return signed(client, user, data, changes=paired_discover_artifact | (changes or {}), **kwargs)
    source = make_articles(2)
    item, other = list(CatalogItem.objects.filter(source=source).order_by("pk"))
    hide = {"action": "hide", "url_sha256": item.url_hash}
    assert paired(client, alice).json()["revision"] == 0
    assert DiscoverPreferenceEpoch.objects.count() == 0
    first = command(hide)
    assert paired(client, alice, first, changes={"X-ReaderPod-Preference-Proof-V1": ""}).status_code == 403
    assert paired(client, alice, first, changes={"X-ReaderPod-Api-User-Id": bob.clerk_user_id}).status_code == 403
    assert paired(client, alice, first, age=61).status_code == 403
    assert paired(client, alice, first, age=-6).status_code == 403
    assert paired(client, alice, first, signed_data=command(hide)).status_code == 403
    assert paired(client, alice, first, different_url=PATH+"?userid=other").status_code == 403
    assert paired(client, alice, command({"action": "less_source", "url_sha256": item.url_hash})).status_code == 422
    assert not DiscoverPreferenceEpoch.objects.exists()
    accepted = paired(client, alice, first)
    assert accepted.status_code == 200, accepted.content
    assert accepted["Cache-Control"] == "private, no-store" and "Authorization" in accepted["Vary"]
    assert accepted.json()["outcome"] == "applied" and accepted.json()["current_revision"] == 1
    assert paired(client, bob).json()["revision"] == 0
    assert not UserDiscoveryFeedback.objects.filter(user=bob).exists()
    assert paired(client, alice, command(hide)).json()["code"] == "preference_revision_changed"
    assert paired(client, alice, first | {"command": hide | {"url_sha256": other.url_hash}}).json()["code"] == "preference_command_conflict"
    undo = command({"action": "undo_hide", "url_sha256": item.url_hash, "hide_command_id": first["command_id"]}, revision=1)
    assert paired(client, alice, undo).json()["current_revision"] == 2
    new_hide = command(hide, revision=2)
    assert paired(client, alice, new_hide).json()["current_revision"] == 3
    assert paired(client, alice, undo).json()["current_revision"] == 3  # exact rollback-proof receipt; no change
    stale_undo = command(undo["command"], revision=3)
    assert paired(client, alice, stale_undo).json()["code"] == "preference_undo_changed"
    assert UserDiscoveryFeedback.objects.get(user=alice).feedback_kind == "not_interested"

    library = LibraryItem.objects.create(user=alice, article=item.article)
    ReadingHistoryEvent.objects.create(user=alice, verified_article=item.article, library_item=library,
                                       event_type="read_session", occurred_at=timezone.now(), duration_seconds=31)
    reset = command({"action": "reset", "scope": "all"}, revision=3)
    finished = paired(client, alice, reset).json()
    new_epoch = finished["current_reset_epoch"]
    assert finished["current_revision"] == 4 and new_epoch != str(ZERO)
    assert not UserDiscoveryFeedback.objects.filter(user=alice).exists()
    assert ReadingHistoryEvent.objects.filter(user=alice).count() == LibraryItem.objects.filter(user=alice).count() == 1
    assert paired(client, alice, new_hide).json() == {
        **accepted.json(), "command_id": new_hide["command_id"], "outcome": "replayed",
        "applied_revision": 3, "current_revision": 4, "current_reset_epoch": new_epoch,
    }
    assert paired(client, alice, command(hide, revision=4)).json()["code"] == "preference_epoch_changed"
    assert not submit_feedback(user=alice, action="not_interested", target_type="article", target_value=str(item.pk))
    assert reset_personalization(alice, "all") is None
    assert submit_feedback(user=bob, action="not_interested", target_type="article", target_value=str(other.pk))
    assert UserDiscoveryFeedback.objects.filter(user=bob).count() == 1
    assert not UserDiscoveryFeedback.objects.filter(user=alice).exists()
    # Same UUID cannot be used to fetch Alice's receipt. Bob has his own initial state.
    assert paired(client, bob, first).json()["current_revision"] == 1
    assert DiscoverPreferenceCommand.objects.filter(operation_id=first["command_id"]).count() == 2
    # Kill switch disables serving (including replay) without removing adoption/fences.
    monkeypatch.delenv("READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED")
    assert paired(client, alice).status_code == 503
    assert paired(client, alice, reset).status_code == 503
    assert not submit_feedback(user=alice, action="not_interested", target_type="article", target_value=str(item.pk))
    assert DiscoverPreferenceEpoch.objects.get(user=alice).reset_epoch.hex == new_epoch.replace("-", "")


@pytest.mark.django_db
def test_failed_ledger_append_rolls_back_epoch_and_effect(context, monkeypatch):
    _, (alice, _) = context
    source = make_articles(1)
    item = CatalogItem.objects.get(source=source)
    change = PreferenceCommand.model_validate(command({"action": "hide", "url_sha256": item.url_hash}))

    def fail(*args, **kwargs):
        raise RuntimeError("synthetic receipt failure")

    monkeypatch.setattr(DiscoverPreferenceCommand.objects, "create", fail)
    with pytest.raises(RuntimeError, match="synthetic receipt"):
        _apply(alice, change)
    assert not UserDiscoveryFeedback.objects.filter(user=alice).exists()
    assert not DiscoverPreferenceEpoch.objects.filter(user=alice).exists()


@pytest.mark.django_db(transaction=True)
def test_owner_reset_and_concurrent_same_epoch_command_serialize():
    assert connection.vendor == "postgresql"
    user = UserProfile.objects.create(clerk_user_id="user_race", email="race@fixture.invalid")
    target = CatalogItem.objects.get(source=make_articles(1))
    hide = PreferenceCommand.model_validate(command({"action": "hide", "url_sha256": target.url_hash}))
    reset = PreferenceCommand.model_validate(command({"action": "reset", "scope": "all"}))
    barrier = Barrier(2)

    def compete(op):
        connections.close_all()
        try:
            barrier.wait(timeout=8)
            return _apply(user, op)["outcome"]
        except _Refused as e:
            return e.code
        finally:
            connections.close_all()

    with ThreadPoolExecutor(2) as pool:
        first, second = [f.result(timeout=10) for f in (pool.submit(compete, hide), pool.submit(compete, reset))]
    assert (first, second) in {("applied", "preference_revision_changed"), ("preference_epoch_changed", "applied")}
    state = DiscoverPreferenceEpoch.objects.get(user=user)
    if second != "applied":
        _apply(user, PreferenceCommand.model_validate(command(
            {"action": "reset", "scope": "all"}, epoch=state.reset_epoch, revision=state.revision,
        )))
    assert not UserDiscoveryFeedback.objects.filter(user=user).exists()
    assert not submit_feedback(user=user, action="not_interested", target_type="article", target_value=str(target.pk))
