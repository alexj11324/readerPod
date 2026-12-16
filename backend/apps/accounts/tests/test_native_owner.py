"""Offline Django + PostgreSQL contract for ReaderPod's native session-owner read."""

import hashlib
import time
from unittest.mock import Mock

import jwt
import pytest

from apps.accounts.models import UserProfile
from apps.sync.models import ErasureRequest, UserEntitlement

pytestmark = pytest.mark.django_db
ROUTE = "/v1/users/session/owner"
SOURCE = "https://issuer.example.invalid"
ARTIFACT = "a" * 64
AUTH = {"HTTP_AUTHORIZATION": "Bearer offline.fixture.only", "HTTP_X_READERPOD_EXPECTED_DJANGO_ARTIFACT": ARTIFACT}


@pytest.fixture
def identity(settings, monkeypatch):
    settings.CLERK_ISSUER = SOURCE
    settings.CLERK_JWKS_URL = f"{SOURCE}/.well-known/jwks.json"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: ARTIFACT)
    settings.CLERK_AUTHORIZED_PARTIES = ("https://app.example.invalid",)
    settings.READERPOD_CLERK_SOURCE_ISSUER = SOURCE
    now = int(time.time())
    claims = {
        "iss": SOURCE,
        "sub": "user_local1",
        "sid": "sess_fixture1",
        "sts": "active",
        "nbf": now - 10,
        "iat": now - 5,
        "exp": now + 55,
        "aud": settings.CLERK_AUDIENCE,
    }
    jwks = Mock()
    decode = Mock(return_value=claims)
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", jwks)
    monkeypatch.setattr("apps.accounts.auth.jwt.decode", decode)
    user = UserProfile.objects.create(clerk_user_id=claims["sub"], email="fixture@example.invalid")
    return claims, user, jwks, decode


def private(result, status):
    assert result.status_code == status
    assert result["Cache-Control"] == "private, no-store"
    assert "authorization" in {part.lower().strip() for part in result["Vary"].split(",")}
    assert result["Referrer-Policy"] == "no-referrer"
    assert len(result.content) < 1024
    if status != 200:
        assert result.json() == {
            "code": "unauthorized" if status == 401 else "clerk_owner_unavailable"
        }


@pytest.mark.parametrize("preserved", ["direct", "opaque"])
def test_return_only_existing_owner_under_native_contract(
    client, identity, preserved, django_assert_num_queries
):
    claims, user, jwks, decode = identity
    handle = (
        "rp_owner_" + hashlib.sha256(f"readerpod-native-owner-v1:{user.id}".encode()).hexdigest()
    )
    billing = user.clerk_user_id if preserved == "direct" else handle
    UserEntitlement.objects.create(user=user, revenuecat_app_user_id=billing)
    before = UserProfile.objects.values().get(pk=user.pk)
    with django_assert_num_queries(1) as queries:
        result = client.get(ROUTE, **AUTH)
    assert queries.captured_queries[0]["sql"].lstrip().startswith("SELECT ")
    private(result, 200)
    assert result.json() == {
        "policy": "readerpod-identity-v1",
        "owner_handle": handle,
        "billing_identity": billing,
    }
    assert user.email.encode() not in result.content and str(user.pk).encode() not in result.content
    assert claims["sid"].encode() not in result.content
    assert UserProfile.objects.values().get(pk=user.pk) == before
    assert not UserProfile.objects.get(pk=user.pk).pro_entitlement_active
    jwks.assert_called_once_with(f"{SOURCE}/.well-known/jwks.json")
    assert decode.call_args.kwargs == {
        "algorithms": ["RS256"],
        "issuer": SOURCE,
        "audience": "readerpod-fixture",
        "options": {"require": ["iss", "sub", "sid", "iat", "nbf", "exp"]},
    }
    claims["azp"] = "https://app.example.invalid"
    private(client.get(ROUTE, **AUTH), 200)


@pytest.mark.parametrize("condition", ["unknown", "unbound", "different", "uuid", "erasing"])
def test_no_registration_or_new_alias_even_with_same_email(client, identity, condition):
    claims, user, _, _ = identity
    claims["email"] = user.email
    if condition == "unknown":
        UserEntitlement.objects.create(user=user, revenuecat_app_user_id=user.clerk_user_id)
        claims["sub"] = "user_other"
    elif condition == "different":
        UserEntitlement.objects.create(user=user, revenuecat_app_user_id="user_unrelated")
    elif condition == "uuid":
        UserEntitlement.objects.create(user=user, revenuecat_app_user_id=str(user.pk))
    elif condition == "erasing":
        UserEntitlement.objects.create(user=user, revenuecat_app_user_id=user.clerk_user_id)
        ErasureRequest.objects.create(user_id=user.pk)
    before = list(UserEntitlement.objects.values())
    private(client.get(ROUTE, **AUTH), 503)
    assert list(UserEntitlement.objects.values()) == before
    assert list(UserProfile.objects.values_list("clerk_user_id", flat=True)) == [user.clerk_user_id]


@pytest.mark.parametrize(
    "changes",
    [
        {"iss": "https://other.example.invalid"},
        {"sid": None},
        {"sub": None},
        {"exp": 0},
        {"iat": True},
        {"nbf": 2**45},
        {"act": {"sub": "impersonator"}},
        {"sts": "pending"},
        {"azp": "https://unapproved.example.invalid"},
    ],
)
def test_only_the_live_first_party_session_contract(
    client, identity, changes, django_assert_num_queries
):
    claims, _, _, _ = identity
    claims.update(changes)
    with django_assert_num_queries(0):
        private(client.get(ROUTE, **AUTH), 401)


@pytest.mark.parametrize("condition", ["no-source", "other-source", "mixed-jwks", "missing-issuer"])
def test_unknown_source_fails_closed_before_jwks(client, identity, settings, condition):
    _, _, jwks, _ = identity
    if condition == "no-source":
        settings.READERPOD_CLERK_SOURCE_ISSUER = ""
    elif condition == "other-source":
        settings.READERPOD_CLERK_SOURCE_ISSUER = "https://another.example.invalid"
    elif condition == "mixed-jwks":
        settings.CLERK_JWKS_URL = "https://another.example.invalid/.well-known/jwks.json"
    else:
        settings.CLERK_ISSUER = ""
    private(client.get(ROUTE, **AUTH), 503)
    jwks.assert_not_called()


def test_delegation_and_issuer_errors_return_private_responses(client, identity):
    _, _, jwks, decode = identity
    private(client.get(ROUTE), 401)
    private(client.get(ROUTE, HTTP_AUTHORIZATION="Bearer personal-token"), 401)
    private(client.get(ROUTE, HTTP_X_READERPOD_API_USER_ID="fixture", **AUTH), 401)
    private(client.get(ROUTE, HTTP_X_WORKER_SECRET="fixture", **AUTH), 401)
    private(client.get(ROUTE, {"user": "fixture"}, **AUTH), 401)
    jwks.assert_not_called()
    decode.side_effect = jwt.ExpiredSignatureError("fixture-only")
    private(client.get(ROUTE, **AUTH), 401)
    decode.side_effect = jwt.exceptions.PyJWKClientConnectionError("fixture-only")
    private(client.get(ROUTE, **AUTH), 503)


def test_existing_owner_read_compares_mounted_runtime_before_any_owner_query(client, identity, django_assert_num_queries):
    _, user, _, _ = identity
    UserEntitlement.objects.create(user=user,revenuecat_app_user_id=user.clerk_user_id)
    with django_assert_num_queries(0):
        wrong=client.get(ROUTE, **(AUTH | {"HTTP_X_READERPOD_EXPECTED_DJANGO_ARTIFACT":"b"*64}))
    private(wrong,503)
    accepted=client.get(ROUTE,**AUTH)
    private(accepted,200)
    assert accepted["X-ReaderPod-Django-Artifact"] == ARTIFACT
