from types import SimpleNamespace
from uuid import uuid4

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.sync.models import ErasureAuditReceipt, ErasureRequest, UserEntitlement

ROUTE = "/v1/users/session/initialize"
ARTIFACT = "a" * 64
EXPECTED = "X-ReaderPod-Expected-Django-Artifact"
OBSERVED = "X-ReaderPod-Django-Artifact"
CAPABILITY = "X-ReaderPod-Native-Setup"


@pytest.fixture
def bearer(settings, monkeypatch):
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    monkeypatch.setattr("readerpod.api.mounted_artifact_id", lambda: ARTIFACT)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)

    def sign(subject, offset=300, *, include_exp=True, session="sess_synthetic", status=None, actor=None):
        claims = {"iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE, "sub": subject}
        if include_exp:
            claims["exp"] = int(timezone.now().timestamp()) + offset
        if session is not None:
            claims["sid"] = session
        if status is not None:
            claims["sts"] = status
        if actor is not None:
            claims["act"] = actor
        token = jwt.encode(claims, key, algorithm="RS256")
        return {"Authorization": f"Bearer {token}", EXPECTED: ARTIFACT}

    return sign


def initialize(client, headers, body="{}"):
    return client.post(ROUTE, body, content_type="application/json", headers=headers)


@pytest.mark.django_db
def test_setup_accepts_only_same_artifact_exact_session_and_is_idempotent(client, bearer):
    subject = "fixture-native-new-owner"
    valid = bearer(subject, status="active")
    unauthorized = (
        {}, bearer(subject, -60), bearer(subject, include_exp=False),
        bearer(subject, session=None), bearer(subject, session=""),
        bearer(subject, status="pending"), bearer(subject, actor={"sub": "fixture-operator"}),
        valid | {"X-Worker-Secret": "fixture-worker"},
    )
    for denied in unauthorized:
        assert initialize(client, denied).status_code == 401
    for mismatch in ({}, {EXPECTED: "b" * 64}):
        invalid_pair = initialize(client, {"Authorization": valid["Authorization"]} | mismatch)
        assert invalid_pair.status_code == 503 and OBSERVED not in invalid_pair.headers
    assert initialize(client, valid, '{"subject":"fixture-other-owner"}').status_code == 400
    assert not UserProfile.objects.exists()
    for created in (True, False):
        response = initialize(client, valid)
        assert response.status_code == 200 and response[OBSERVED] == ARTIFACT
        assert response.headers.get("X-ReaderPod-Account-Created") == ("true" if created else None)
        assert response[CAPABILITY] == "readerpod-native-setup-v1"
        assert response.json() == {"policy": "readerpod-account-v1", "ready": True}
        assert response["Vary"] == "Authorization"
        assert response["Cache-Control"] == "private, no-store"
    assert list(UserProfile.objects.values_list("clerk_user_id", flat=True)) == [subject]
    assert not UserEntitlement.objects.exists()


@pytest.mark.django_db
def test_setup_never_recreates_known_or_ambiguous_erasure_and_keeps_known_owners(client, bearer):
    known = UserProfile.objects.create(clerk_user_id="fixture-native-returning-owner", email="keep@fixture.invalid")
    removed = "fixture-known-erased-owner"
    ErasureRequest.objects.create(user_id=uuid4(),clerk_user_id=removed)
    blocked = initialize(client, bearer(removed))
    assert blocked.status_code == 401 and OBSERVED not in blocked.headers
    ambiguous = ErasureRequest.objects.create(user_id=uuid4(),status=ErasureRequest.Status.COMPLETED)
    ErasureAuditReceipt.objects.create(
        erasure_request_id=ambiguous.id, user_id_sha256="e" * 64,
        clerk_deleted=True, r2_verified_empty=True)
    held = initialize(client, bearer("fixture-unknown-on-erased-history"))
    assert held.status_code == 503 and OBSERVED not in held.headers
    returning = initialize(client, bearer(known.clerk_user_id))
    assert returning.status_code == 200 and returning[OBSERVED] == ARTIFACT
    assert "X-ReaderPod-Account-Created" not in returning.headers
    assert UserProfile.objects.count() == 1
    known.refresh_from_db()
    assert known.email == "keep@fixture.invalid"
    assert not UserEntitlement.objects.exists()


@pytest.mark.django_db
def test_ordinary_setup_confirms_django_capability_without_echoing_the_client(client, bearer, monkeypatch):
    monkeypatch.setattr("readerpod.api.mounted_artifact_id", lambda: None)
    subject = "fixture-ordinary-native-owner"
    auth = bearer(subject)
    refused = initialize(client, auth | {CAPABILITY: "readerpod-native-setup-v1"})
    assert refused.status_code == 503 and CAPABILITY not in refused.headers
    assert not UserProfile.objects.exists()

    del auth[EXPECTED]
    denied = initialize(client, {CAPABILITY: "readerpod-native-setup-v1"})
    assert denied.status_code == 401 and CAPABILITY not in denied.headers
    for _ in range(2):
        accepted = initialize(client, auth)
        assert accepted.status_code == 200 and accepted.json() == {"policy": "readerpod-account-v1", "ready": True}
        assert accepted[CAPABILITY] == "readerpod-native-setup-v1" and OBSERVED not in accepted.headers
    assert UserProfile.objects.filter(clerk_user_id=subject).count() == 1


@pytest.mark.django_db
def test_onboarding_follows_cloud_profile_not_device_or_auth_flow(client, bearer):
    path = "/v1/users/me/onboarding"
    legacy = bearer("fixture-existing-native")
    alice = bearer("fixture-cloud-new-account") | {"X-ReaderPod-Onboarding": "account-v1"}
    bob = bearer("fixture-other-new-account") | {"X-ReaderPod-Onboarding": "account-v1"}
    assert initialize(client, legacy).status_code == 200
    assert initialize(client, legacy | {"X-ReaderPod-Onboarding": "account-v1"}).status_code == 200
    assert client.get(path, headers=legacy).json() == {"required": False}
    for auth in (alice, alice, bob):  # enrollment retry and a different owner
        assert initialize(client, auth).status_code == 200
        response = client.get(path, headers=auth)
        assert response.json() == {"required": True}
        assert response["Cache-Control"] == "private, no-store"
        assert response["Vary"] == "Authorization"
    for _ in range(2):  # completion can safely be retried after a lost response
        assert client.post(path, headers=alice).json() == {"required": False}
    assert initialize(client, alice).status_code == 200
    assert client.get(path, headers=alice).json() == {"required": False}
    assert client.get(path, headers=bob).json() == {"required": True}
    assert client.get(path).status_code == client.post(path).status_code == 401
