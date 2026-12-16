import time
from types import SimpleNamespace

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa

from apps.accounts import auth


@pytest.fixture
def signer(monkeypatch, settings):
    issuer = "https://clerk-fixture.example"
    settings.CLERK_ISSUER = issuer
    settings.CLERK_JWKS_URL = issuer + "/.well-known/jwks.json"
    settings.CLERK_AUTHORIZED_PARTIES = ("https://browser-fixture.example",)
    settings.READERPOD_CLERK_SOURCE_ISSUER = issuer
    settings.WORKER_SHARED_SECRET = "synthetic-session-fixture"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)

    def jwks(url):
        assert url == issuer + "/.well-known/jwks.json"
        return SimpleNamespace(get_signing_key_from_jwt=lambda _:SimpleNamespace(key=key.public_key()))

    monkeypatch.setattr(auth, "_get_jwks_client", jwks)
    monkeypatch.setattr(auth.UserProfile.objects, "get_or_create", lambda **query: (query["clerk_user_id"],False))
    now = int(time.time())
    base = {"iss":issuer,"sub":"user_fixtureA","sid":"sess_fixtureA","iat":now-1,"nbf":now-1,"exp":now+120,
            "aud":"readerpod-fixture","sts":"active"}
    return lambda patch=None: jwt.encode(base | (patch or {}),key,algorithm="RS256")


def test_existing_verified_owner_receipt_is_not_produced_by_service_or_unreviewed_issuer(signer, settings):
    native = SimpleNamespace(headers={})
    assert auth.ClerkBearerAuth().authenticate(native,signer()) == "user_fixtureA"
    assert native.readerpod_verified_session["sid"] == "sess_fixtureA"
    service = SimpleNamespace(headers={"X-Worker-Secret":"synthetic-session-fixture",
                                       "X-ReaderPod-Api-User-Id":"user_fixtureA"})
    assert auth.ClerkBearerAuth().authenticate(service,signer()) == "user_fixtureA"
    assert not hasattr(service,"readerpod_verified_session")
    settings.READERPOD_CLERK_SOURCE_ISSUER=""
    unpinned=SimpleNamespace(headers={})
    auth.ClerkBearerAuth().authenticate(unpinned,signer())
    assert not hasattr(unpinned,"readerpod_verified_session")
    assert not auth._source_pinned()


def test_strict_session_claims_and_browser_party_are_bound_to_jwt(signer):
    verifier=auth.ClerkBearerAuth()
    assert auth._valid_clerk_session(verifier.verified_clerk_payload(signer()))
    for changes in ({"sts":"revoked"},{"act":{"sub":"user_other"}},{"sid":"wrong"},{"azp":"https://other.example"}):
        request=SimpleNamespace(headers={})
        verifier.authenticate(request,signer(changes))
        assert not hasattr(request,"readerpod_verified_session")
    browser=SimpleNamespace(headers={"Origin":"https://browser-fixture.example"})
    verifier.authenticate(browser,signer())
    assert not hasattr(browser,"readerpod_verified_session")
    assert verifier.authenticate(browser,signer({"azp":"https://browser-fixture.example"})) == "user_fixtureA"
    assert browser.readerpod_verified_session["azp"]=="https://browser-fixture.example"
    assert verifier.verified_clerk_payload("rp_ext_not_a_jwt") is None


def test_two_direct_owners_remain_distinct_and_bad_expiry_or_audience_cannot_mint_receipt(signer, settings):
    verifier=auth.ClerkBearerAuth()
    alice=SimpleNamespace(headers={"X-ReaderPod-Api-User-Id":"user_fixtureB"})
    bob=SimpleNamespace(headers={})
    assert verifier.authenticate(alice,signer())=="user_fixtureA"
    assert verifier.authenticate(bob,signer({"sub":"user_fixtureB","sid":"sess_fixtureB"}))=="user_fixtureB"
    assert alice.readerpod_verified_session["sub"]=="user_fixtureA"
    assert bob.readerpod_verified_session["sub"]=="user_fixtureB"
    for changes in ({"exp": int(time.time())-3}, {"aud": "another-app"}):
        attempt=SimpleNamespace(headers={})
        assert verifier.authenticate(attempt,signer(changes)) is None
        assert not hasattr(attempt,"readerpod_verified_session")
    settings.CLERK_AUDIENCE=""
    foreign_audience=SimpleNamespace(headers={})
    verifier.authenticate(foreign_audience,signer({"aud":"another-app"}))
    assert not hasattr(foreign_audience,"readerpod_verified_session")
