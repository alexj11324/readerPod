from concurrent.futures import ThreadPoolExecutor
from threading import Event
from time import monotonic
from types import SimpleNamespace
from unittest.mock import Mock
from uuid import uuid4

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.db import close_old_connections, connection, transaction
from django.utils import timezone

from apps.accounts.erasure_boundary import FrozenOwner, freeze_admitted_erasure_owner
from apps.accounts.models import UserProfile
from apps.extended.models import ExtendedDocument
from apps.extended.service import (
    authenticate_browser_extension_token,
    create_document_upload,
    issue_browser_extension_token,
)
from apps.sync.models import ErasureAuditReceipt, ErasureRequest, SyncCursor
from apps.sync.service import lock_change_stream, pull_sync_deltas, push_sync_mutations

WORKER_KEY = "tests-erasure-fence-only"
LIBRARY = "/v1/library/items"


def _forwarded(subject):
    return {"X-Worker-Secret": WORKER_KEY, "X-ReaderPod-Api-User-Id": subject}


def _job(owner):
    return ErasureRequest.objects.create(user_id=owner.id)


def _freeze(job, owner):
    return freeze_admitted_erasure_owner(
        job_id=job.id, owner_id=owner.id, verified_subject=owner.clerk_user_id,
    )


def _upload(owner, digest="a" * 64):
    return create_document_upload(
        user=owner, asset_kind="pdf", filename="sample.pdf", file_size_bytes=77,
        sha256=digest, idempotency_key="synthetic-upload",
    )


def _session_signer(settings, monkeypatch):
    settings.CLERK_JWKS_URL = "https://synthetic.invalid/jwks"
    settings.CLERK_ISSUER = "https://synthetic.invalid"
    settings.CLERK_AUDIENCE = "readerpod-test"
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)

    def bearer(subject):
        token = jwt.encode(
            {"sub": subject, "iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE,
             "exp": int(timezone.now().timestamp()) + 300}, key, algorithm="RS256",
        )
        return {"Authorization": f"Bearer {token}"}
    return bearer


@pytest.mark.django_db
def test_fenced_subject_cannot_recreate_local_profile_from_either_verified_route(
    client, monkeypatch, settings,
):
    owner = UserProfile.objects.create(clerk_user_id="fixture_erasure_owner")
    peer = UserProfile.objects.create(clerk_user_id="fixture_erasure_peer")
    job = _job(owner)
    settings.WORKER_SHARED_SECRET = WORKER_KEY
    bearer = _session_signer(settings, monkeypatch)

    forwarded, signed = _forwarded(owner.clerk_user_id), bearer(owner.clerk_user_id)
    assert client.get(LIBRARY, headers=forwarded).status_code == 200
    assert client.get(LIBRARY, headers=signed).status_code == 200
    assert not freeze_admitted_erasure_owner(
        job_id=job.id, owner_id=owner.id, verified_subject=peer.clerk_user_id,
    )
    assert _freeze(job, owner)
    job.refresh_from_db()
    assert len(job.frozen_subject_sha256) == 64
    assert job.clerk_user_id == ""
    assert job.status == ErasureRequest.Status.PENDING
    assert ErasureAuditReceipt.objects.count() == 0
    assert client.get(LIBRARY, headers=forwarded).status_code == 401
    assert client.get(LIBRARY, headers=signed).status_code == 401
    assert client.get(LIBRARY, headers={**forwarded, **bearer(peer.clerk_user_id)}).status_code == 401
    assert client.get(LIBRARY, headers=_forwarded(peer.clerk_user_id)).status_code == 200

    # This row exists solely on the disposable test database; no deletion endpoint is used.
    UserProfile.objects.filter(pk=owner.id).delete()
    assert _freeze(job, owner)
    assert client.get(LIBRARY, headers=forwarded).status_code == 401
    assert client.get(LIBRARY, headers=signed).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=owner.clerk_user_id).exists()
    assert UserProfile.objects.filter(pk=peer.id).exists()


@pytest.mark.django_db
def test_held_django_erasure_never_provisions_a_verified_subject(client, settings, monkeypatch):
    settings.WORKER_SHARED_SECRET = WORKER_KEY
    bearer = _session_signer(settings, monkeypatch)
    active = UserProfile.objects.create(clerk_user_id="fixture_existing_for_erasure")
    frozen = UserProfile.objects.create(clerk_user_id="fixture_frozen_for_erasure")
    job = _job(frozen)
    assert _freeze(job, frozen)
    path = "/v1/sync/account/erasure-requests"
    payload = {"confirmation_phrase": "DELETE MY ACCOUNT"}

    def post(headers):
        return client.post(path, payload, content_type="application/json", headers=headers)

    for authorizer in (_forwarded, bearer):
        missing = "fixture_unknown_for_erasure"
        response = post(authorizer(missing))
        assert not UserProfile.objects.filter(clerk_user_id=missing).exists()
        assert response.status_code == 401
        hold = post(authorizer(active.clerk_user_id))
        assert hold.status_code == 503
        assert hold["Cache-Control"] == "private, no-store"
        assert hold.json()["error_code"] == "account_erasure_unavailable"
        assert post(authorizer(frozen.clerk_user_id)).status_code == 401
    assert set(UserProfile.objects.values_list("clerk_user_id", flat=True)) == {active.clerk_user_id, frozen.clerk_user_id}
    assert list(ErasureRequest.objects.values_list("id", flat=True)) == [job.id]
    assert not ErasureAuditReceipt.objects.exists()
    # Reads must not provision; the explicit Clerk initializer is the only route.
    ordinary_subject = "fixture_ordinary_library_access"
    assert client.get(LIBRARY, headers=bearer(ordinary_subject)).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=ordinary_subject).exists()
    assert client.post(
        "/v1/users/session/initialize", "{}", content_type="application/json", headers=bearer(ordinary_subject),
    ).status_code == 200
    assert client.get(LIBRARY, headers=bearer(ordinary_subject)).status_code == 200


@pytest.mark.django_db
def test_legacy_unverified_rows_do_not_freeze_or_claim_any_action(client, settings):
    settings.WORKER_SHARED_SECRET = WORKER_KEY
    existing = UserProfile.objects.create(clerk_user_id="fixture_legacy_erasure")
    ErasureRequest.objects.create(
        user_id=existing.id, status=ErasureRequest.Status.COMPLETED, clerk_user_id=existing.clerk_user_id,
    )
    assert client.get(LIBRARY, headers=_forwarded(existing.clerk_user_id)).status_code == 200
    pending = _job(UserProfile.objects.create(clerk_user_id="fixture_held_erasure"))
    response = client.post(
        "/v1/sync/account/erasure-requests",
        {"confirmation_phrase": "DELETE MY ACCOUNT"},
        content_type="application/json",
        headers=_forwarded("fixture_held_erasure"),
    )
    assert response.status_code == 503
    pending.refresh_from_db()
    assert pending.frozen_subject_sha256 is None
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_existing_extension_token_and_new_private_object_grants_stop_after_freeze(monkeypatch):
    owner = UserProfile.objects.create(clerk_user_id="fixture_frozen_upload")
    peer = UserProfile.objects.create(clerk_user_id="fixture_active_upload")
    job = _job(owner)
    signer = Mock(return_value="https://synthetic.invalid/never-requested")
    monkeypatch.setattr("apps.extended.service.document_binary_store.build_signed_url", signer)
    token, opaque = issue_browser_extension_token(user=owner, browser="safari", label="synthetic")
    assert authenticate_browser_extension_token(opaque) == owner
    token.refresh_from_db()
    prior_last_used = token.last_used_at
    assert _upload(owner)["upload_url"] == "https://synthetic.invalid/never-requested"
    assert _freeze(job, owner)
    assert authenticate_browser_extension_token(opaque) is None
    token.refresh_from_db()
    assert token.last_used_at == prior_last_used
    with pytest.raises(FrozenOwner):
        _upload(owner)  # Also refuse refreshing an existing upload grant.
    with pytest.raises(FrozenOwner):
        _upload(owner, "b" * 64)
    assert ExtendedDocument.objects.filter(user=owner).count() == 1
    assert signer.call_count == 1
    assert _upload(peer)["upload_url"] == "https://synthetic.invalid/never-requested"
    assert signer.call_count == 2


@pytest.mark.django_db(transaction=True)
def test_postgres_serializes_private_grant_minting_with_durable_freeze(monkeypatch):
    if connection.vendor != "postgresql":
        pytest.skip("The admission lock is proven on PostgreSQL.")
    owner = UserProfile.objects.create(clerk_user_id="fixture_erasure_upload_race")
    job = _job(owner)
    starts_minting, finish_minting, freeze_connects = Event(), Event(), Event()
    freezer_pids = []

    def sign_only_fixture(*args, **kwargs):
        starts_minting.set()
        if not finish_minting.wait(10):
            pytest.fail("The synthetic upload fixture was not unblocked.")
        return "https://synthetic.invalid/never-requested"

    monkeypatch.setattr(
        "apps.extended.service.document_binary_store.build_signed_url", sign_only_fixture,
    )

    def upload():
        close_old_connections()
        try:
            return _upload(owner)
        finally:
            connection.close()

    def freeze():
        close_old_connections()
        try:
            with connection.cursor() as cursor:
                cursor.execute("SELECT pg_backend_pid()")
                freezer_pids.append(cursor.fetchone()[0])
            freeze_connects.set()
            return _freeze(job, owner)
        finally:
            connection.close()

    with ThreadPoolExecutor(2) as pool:
        granting = pool.submit(upload)
        try:
            assert starts_minting.wait(5)
            freezing = pool.submit(freeze)
            assert freeze_connects.wait(5)
            deadline = monotonic() + 5
            while monotonic() < deadline:
                with connection.cursor() as cursor:
                    cursor.execute("SELECT pg_blocking_pids(%s)", [freezer_pids[0]])
                    if cursor.fetchone()[0]:
                        break
                assert not freezing.done(), "Freeze must not complete while a grant is being minted."
                finish_minting.wait(0.01)
            else:
                pytest.fail("PostgreSQL did not observe the freeze waiting for the grant lock.")
        finally:
            finish_minting.set()
        assert granting.result(timeout=10)["upload_url"].startswith("https://synthetic.invalid/")
        assert freezing.result(timeout=10)
    with pytest.raises(FrozenOwner):
        _upload(owner)



@pytest.mark.django_db(transaction=True)
def test_owner_fence_orders_real_existing_stream_transactions():
    if connection.vendor != "postgresql":
        pytest.skip("The existing stream row lock is proven on PostgreSQL.")
    owner = UserProfile.objects.create(clerk_user_id="fixture_erasure_sync_writer")
    peer = UserProfile.objects.create(clerk_user_id="fixture_erasure_sync_peer")
    job = _job(owner)
    has_stream_lock, release, freeze_connects = Event(), Event(), Event()
    freezer_pids = []

    def before_fence():
        close_old_connections()
        try:
            with transaction.atomic():
                lock_change_stream(owner)
                has_stream_lock.set()
                if not release.wait(10):
                    pytest.fail("The synthetic stream write was not unblocked.")
                SyncCursor.objects.create(user=owner, device_id="synthetic-prior", platform="ios")
        finally:
            connection.close()

    def freeze():
        close_old_connections()
        try:
            with connection.cursor() as cursor:
                cursor.execute("SELECT pg_backend_pid()")
                freezer_pids.append(cursor.fetchone()[0])
            freeze_connects.set()
            return _freeze(job, owner)
        finally:
            connection.close()

    with ThreadPoolExecutor(2) as pool:
        writing = pool.submit(before_fence)
        try:
            assert has_stream_lock.wait(5)
            freezing = pool.submit(freeze)
            assert freeze_connects.wait(5)
            deadline = monotonic() + 5
            while monotonic() < deadline:
                with connection.cursor() as cursor:
                    cursor.execute("SELECT pg_blocking_pids(%s)", [freezer_pids[0]])
                    if cursor.fetchone()[0]:
                        break
                assert not freezing.done(), "The owner fence must wait for this stream transaction."
                release.wait(0.01)
            else:
                pytest.fail("PostgreSQL did not observe the freeze waiting for the existing stream lock.")
            with transaction.atomic():
                lock_change_stream(peer)
        finally:
            release.set()
        writing.result(timeout=10)
        assert freezing.result(timeout=10)
    assert SyncCursor.objects.filter(user=owner, device_id="synthetic-prior").exists()
    with pytest.raises(FrozenOwner), transaction.atomic():
        lock_change_stream(owner)
    with pytest.raises(FrozenOwner):
        pull_sync_deltas(user=owner, cursor=0, device_id="synthetic-deferred")
    assert not SyncCursor.objects.filter(user=owner, device_id="synthetic-deferred").exists()
    with transaction.atomic():
        lock_change_stream(peer)
    assert not ErasureAuditReceipt.objects.exists()


@pytest.mark.django_db
def test_mounted_stream_rechecks_owner_after_authentication(client, monkeypatch, settings):
    settings.WORKER_SHARED_SECRET = WORKER_KEY
    owner = UserProfile.objects.create(clerk_user_id="fixture_erasure_authenticated_stream")
    peer = UserProfile.objects.create(clerk_user_id="fixture_erasure_authenticated_peer")
    job = _job(owner)

    def sync_after_identity_resolution(**kwargs):
        if kwargs["user"].id == owner.id:
            assert _freeze(job, owner)
        return push_sync_mutations(**kwargs)

    monkeypatch.setattr("apps.sync.api.push_sync_mutations", sync_after_identity_resolution)

    def post(subject):
        return client.post(
            "/v1/sync/push",
            {
                "device_id": "synthetic-deferred",
                "platform": "ios",
                "app_version": "1.0",
                "mutations": [{
                    "mutation_id": str(uuid4()), "entity_type": "library_item",
                    "entity_id": str(uuid4()), "operation": "upsert",
                    "client_ts": timezone.now().isoformat(), "payload": {},
                }],
            },
            content_type="application/json",
            headers=_forwarded(subject),
        )

    denied = post(owner.clerk_user_id)
    assert denied.status_code == 401
    assert denied["Cache-Control"] == "private, no-store"
    assert not SyncCursor.objects.filter(user=owner).exists()
    assert post(peer.clerk_user_id).status_code == 200
    assert SyncCursor.objects.filter(user=peer).exists()
    assert not ErasureAuditReceipt.objects.exists()
