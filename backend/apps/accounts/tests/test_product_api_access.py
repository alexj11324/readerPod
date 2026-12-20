from types import SimpleNamespace
from uuid import uuid4

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.test import Client
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.extended.models import BrowserExtensionToken
from apps.extended.service import (
    authenticate_browser_extension_token,
    issue_browser_extension_token,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.sync.models import ErasureRequest

PROOF = "/v1/internal/accounts/product-session"
ISSUER = "https://readerpod-test.invalid"


@pytest.fixture
def signed_product(settings, monkeypatch):
    settings.CLERK_ISSUER = ISSUER
    settings.CLERK_JWKS_URL = f"{ISSUER}/.well-known/jwks.json"
    settings.CLERK_AUDIENCE = ""
    settings.WORKER_SHARED_SECRET = "fixture-private-worker"
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda token: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda issuer: verifier)
    monkeypatch.setattr("readerpod.api.mounted_artifact_id", lambda: None)

    def sign(subject, **overrides):
        now = int(timezone.now().timestamp())
        claims = {"sub": subject, "iss": ISSUER, "sid": "fixture-session", "exp": now + 120, **overrides}
        return jwt.encode(claims, key, algorithm="RS256")

    return sign


@pytest.mark.django_db
def test_direct_product_auth_precedes_work_and_never_provisions(signed_product, monkeypatch):
    client = Client()

    def forbidden(*args, **kwargs):
        pytest.fail("Guest reached product or provider operation")

    monkeypatch.setattr("apps.audio.tts_providers.UnifiedTTSService", forbidden)
    monkeypatch.setattr("apps.discovery.api.build_discover_feed", forbidden)
    for route in (
        "/v1/discover/feed", "/v1/discover/sections/top_picks", "/v1/discover/related", "/v1/library/items",
        "/v1/authors/resolve", "/v1/publishers/brand", "/v1/reader-audio/audio/voices",
        "/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview", PROOF,
    ):
        assert client.get(route).status_code == 401, route
    assert client.post("/v1/reader-audio/audio/synthesize",{"text":"synthetic"},content_type="application/json").status_code == 401
    assert client.get("/v1/health").status_code == 200
    for claims in ({}, {"sid":None}, {"exp":0}, {"sts":"pending"}, {"act":{"sub":"delegated"}}):
        token = signed_product("missing-profile", **claims)
        assert client.get(PROOF, HTTP_AUTHORIZATION=f"Bearer {token}").status_code == 401
    assert not UserProfile.objects.exists()


@pytest.mark.django_db
def test_existing_owner_receipt_and_resource_ownership_hold_after_erasure(signed_product, monkeypatch):
    client = Client()
    owner = UserProfile.objects.create(clerk_user_id="fixture-owner")
    peer = UserProfile.objects.create(clerk_user_id="fixture-peer")
    article = CanonicalArticle.objects.create(canonical_url="https://fixture.invalid/owner",
        url_hash="unit-auth-article-hash",title="Owner article")
    item = LibraryItem.objects.create(user=owner,article=article,state=LibraryItem.State.QUEUE,
        saved_via=LibraryItem.SavedVia.MANUAL,import_status=LibraryItem.ImportStatus.READY)
    owner_headers = {"HTTP_AUTHORIZATION": f"Bearer {signed_product(owner.clerk_user_id)}"}
    peer_headers = {"HTTP_AUTHORIZATION": f"Bearer {signed_product(peer.clerk_user_id)}"}

    receipt=client.get(PROOF, **owner_headers)
    assert receipt.status_code == 204 and receipt.content == b""
    assert receipt["Cache-Control"] == "private, no-store"
    assert receipt["X-ReaderPod-Product-Admission"] == "readerpod-existing-owner-v1"
    assert receipt.get("X-ReaderPod-Django-Artifact") is None
    assert [value["id"] for value in client.get("/v1/library/items", **owner_headers).json()["items"]] == [str(item.id)]
    assert client.get("/v1/library/items", **peer_headers).json()["items"] == []
    assert client.get(f"/v1/library/items/{item.id}/content", **peer_headers).status_code == 404

    artifact="a"*64
    monkeypatch.setattr("readerpod.api.mounted_artifact_id", lambda: artifact)
    assert client.get(PROOF, **owner_headers).status_code == 503
    assert client.get(PROOF, **owner_headers,HTTP_X_READERPOD_EXPECTED_DJANGO_ARTIFACT="b"*64).status_code == 503
    protected=client.get(PROOF, **owner_headers,HTTP_X_READERPOD_EXPECTED_DJANGO_ARTIFACT=artifact)
    assert protected.status_code == 204 and protected["X-ReaderPod-Django-Artifact"] == artifact

    _, browser_token = issue_browser_extension_token(user=owner, browser=BrowserExtensionToken.Browser.SAFARI,label="fixture")
    ErasureRequest.objects.create(user_id=owner.id,clerk_user_id=owner.clerk_user_id)
    assert client.get(PROOF, **owner_headers,HTTP_X_READERPOD_EXPECTED_DJANGO_ARTIFACT=artifact).status_code == 401
    assert client.get("/v1/library/items", **owner_headers).status_code == 401
    assert client.get("/v1/library/items", **peer_headers,HTTP_X_WORKER_SECRET="fixture-private-worker",
        HTTP_X_READERPOD_API_USER_ID=owner.clerk_user_id).status_code == 401
    assert authenticate_browser_extension_token(browser_token) is None
    assert LibraryItem.objects.filter(pk=item.id).exists(), "Admission is not an erasure operation"
    ErasureRequest.objects.create(user_id=uuid4(),clerk_user_id="already-removed-owner")
    removed_headers = {"HTTP_AUTHORIZATION": f"Bearer {signed_product('already-removed-owner')}"}
    assert client.get("/v1/library/items", **removed_headers).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id="already-removed-owner").exists()
    assert client.get("/v1/library/items", **peer_headers).status_code == 200



@pytest.mark.django_db
def test_existing_owner_can_access_the_new_voice_preview(signed_product, monkeypatch):
    owner = UserProfile.objects.create(clerk_user_id="fixture-preview-owner")
    headers = {"HTTP_AUTHORIZATION": f"Bearer {signed_product(owner.clerk_user_id)}"}
    seen = []

    def existing_preview(key):
        seen.append(key)
        return b"ID3synthetic-preview"

    monkeypatch.setattr("apps.audio.service.audio_store.get_bytes", existing_preview)
    client = Client()
    voices = client.get("/v1/reader-audio/audio/voices?lang=en", **headers)
    assert voices.status_code == 200
    assert voices.json()["language"] == "en"
    response = client.get("/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview", **headers)
    assert response.status_code == 200
    assert response.content == b"ID3synthetic-preview"
    assert response["Cache-Control"] == "private, no-store"
    assert len(seen) == 1


@pytest.mark.django_db
def test_voice_routes_are_registered_and_filtered_by_the_selected_language(signed_product):
    account = UserProfile.objects.create(clerk_user_id="fixture-catalog-owner")
    headers = {"HTTP_AUTHORIZATION": f"Bearer {signed_product(account.clerk_user_id)}"}
    client = Client()
    root = "/v1/reader-audio/audio"
    for language in ["en", "fr", "es", "ko", "ja", "zh-Hans", "zh-TW", "yue", "zh-yue-HK"]:
        path = f"{root}/voices?lang={language}"
        assert client.get(path).status_code == 401
        response = client.get(path, **headers)
        assert response.status_code == 200
        payload = response.json()
        ids = [voice["id"] for voice in payload["voices"]]
        assert payload["total"] == len(set(ids)) == len(ids)
        if "yue" in language:
            assert ids == [] and payload["default_voice_id"] is None
        else:
            assert payload["default_voice_id"] in ids
            assert all(voice["preview_url"] == f"{root}/voices/{voice['id']}/preview" for voice in payload["voices"])
    for invalid in [{}, {"text": ""}, {"voice_id": "unavailable"}]:
        response = client.post(f"{root}/synthesize", invalid, content_type="application/json", **headers)
        assert response.status_code in {400, 422}
