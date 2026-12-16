"""The real Clerk code runs against locally generated, short-lived synthetic RSA fixtures."""

import json
import time
from types import SimpleNamespace
from uuid import uuid4

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa

from apps.accounts.models import UserProfile
from apps.sync.models import ErasureRequest, UserEntitlement

ISSUER = "https://readerpod-signup-fixture.example"
ARTIFACT = "a" * 64
MOUNT = "/v1/internal/users/session/initialize-v1"


@pytest.fixture
def linked_actors(settings, monkeypatch):
    settings.CLERK_ISSUER = ISSUER
    settings.CLERK_JWKS_URL = ISSUER + "/.well-known/jwks.json"
    settings.READERPOD_CLERK_SOURCE_ISSUER = ISSUER
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    settings.WORKER_SHARED_SECRET = "synthetic-account-init"
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: ARTIFACT)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    jwk = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(key.public_key())) | {"kid": "test-fixture", "alg": "RS256"}
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: SimpleNamespace(
        get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()),
    ))
    for name in ("A", "B", "Pending"):
        UserProfile.objects.create(clerk_user_id=f"user_fixture{name}")
    pending = UserProfile.objects.get(clerk_user_id="user_fixturePending")
    ErasureRequest.objects.create(
        user_id=pending.pk, clerk_user_id=pending.clerk_user_id, status=ErasureRequest.Status.PENDING,
    )
    # The archived receipt no longer proves that a provider session is an
    # unambiguous fresh account. There is intentionally no historical mapping.
    ErasureRequest.objects.create(user_id=uuid4(), status=ErasureRequest.Status.COMPLETED)
    now = int(time.time())
    def token(name, **claims):
        payload = {
            "iss": ISSUER, "iat": now-5, "nbf": now-5, "exp": now+180, "aud": "readerpod-fixture",
            "sts": "active", "sub": "user_fixture"+name, "sid": "sess_fixture"+name,
        } | claims
        return jwt.encode(payload, key, algorithm="RS256", headers={"kid": "test-fixture"})

    def auth(name, **overrides):
        return {
            "Authorization": "Bearer "+token(name), "X-Worker-Secret": "synthetic-account-init",
            "X-ReaderPod-Expected-Django-Artifact": ARTIFACT, "X-ReaderPod-Api-User-Id": "user_fixture"+name,
        } | overrides

    return SimpleNamespace(
        auth=auth, token=token, jwk=jwk,
        receipt_before=list(ErasureRequest.objects.order_by("pk").values()),
    )


@pytest.mark.django_db
def test_same_owner_initialization_does_not_create_even_for_valid_unknown_clerk(client, linked_actors):
    fixture = linked_actors
    def post(headers, body="{}"):
        return client.post(MOUNT, body, content_type="application/json", headers=headers)

    for owner in ("A", "B", "A"):
        response = post(fixture.auth(owner))
        assert response.status_code == 200
        assert response.json() == {"policy": "readerpod-account-v1", "ready": True}
        assert response.headers["X-ReaderPod-Django-Artifact"] == ARTIFACT
        assert response.headers["Cache-Control"] == "private, no-store"
        assert response.headers["Vary"] == "Authorization"
    for owner in ("Fresh", "OpaqueErased", "Pending"):
        assert post(fixture.auth(owner)).status_code == 503
    assert post(fixture.auth("A", **{"X-ReaderPod-Api-User-Id": "user_fixtureB"})).status_code == 401
    assert post(fixture.auth("A", **{"Authorization": "Bearer "+fixture.token("A", aud="not-readerpod")})).status_code == 401
    assert post(fixture.auth("A", **{"X-ReaderPod-Expected-Django-Artifact": "b"*64})).status_code == 503
    assert post(fixture.auth("A"), '{"owner":"user_fixtureB"}').status_code == 400
    assert post({}).status_code == 401
    assert client.get(MOUNT, headers=fixture.auth("A")).status_code == 405
    assert UserProfile.objects.count() == 3
    assert not UserEntitlement.objects.exists()
    assert list(ErasureRequest.objects.order_by("pk").values()) == fixture.receipt_before


@pytest.mark.django_db
def test_ordinary_direct_and_stamped_signed_routes_use_existing_linked_profiles(client, linked_actors):
    fixture = linked_actors
    for name, status in (("A", 200), ("B", 200), ("Fresh", 401), ("OpaqueErased", 401), ("Pending", 401)):
        stamped = fixture.auth(name)
        direct = {"Authorization": stamped["Authorization"]}
        for headers in (stamped, direct):
            response = client.get("/v1/library/items", headers=headers)
            assert response.status_code == status, (name, status, response.status_code)
    assert UserProfile.objects.count() == 3
    assert not UserEntitlement.objects.exists()
    assert list(ErasureRequest.objects.order_by("pk").values()) == fixture.receipt_before
