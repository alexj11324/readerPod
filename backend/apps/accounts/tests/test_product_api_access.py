from types import SimpleNamespace

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.utils import timezone

from apps.accounts.models import UserProfile


@pytest.mark.django_db
def test_direct_product_api_requires_existing_verified_owner_before_work(client, monkeypatch, settings):
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    owner = UserProfile.objects.create(clerk_user_id="fixture-existing-owner")
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)
    provider_calls = []

    class SyntheticTTS:
        def stream_edge_tts(self, text, *, voice_id):
            provider_calls.append((text, voice_id))
            return iter((b"synthetic-audio",))

    monkeypatch.setattr("apps.audio.tts_providers.UnifiedTTSService", SyntheticTTS)

    def bearer(subject, offset=300):
        token = jwt.encode({
            "sub": subject, "iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE,
            "exp": int(timezone.now().timestamp()) + offset,
        }, key, algorithm="RS256")
        return {"Authorization": f"Bearer {token}"}

    for path in (
        "/v1/discover/feed", "/v1/discover/sections/top_picks", "/v1/discover/related",
        "/v1/publishers/brand", "/v1/reader-audio/audio/voices",
    ):
        assert client.get(path).status_code == 401

    path = "/v1/reader-audio/audio/synthesize"
    payload = {"text": "synthetic-tts", "provider": "edge_tts", "voice_id": "fixture-voice"}
    for headers in ({}, bearer(owner.clerk_user_id, -10), bearer("fixture-not-initialized")):
        assert client.post(path, payload, content_type="application/json", headers=headers).status_code == 401
    assert provider_calls == []
    assert not UserProfile.objects.filter(clerk_user_id="fixture-not-initialized").exists()

    valid = client.post(path, payload, content_type="application/json", headers=bearer(owner.clerk_user_id))
    assert valid.status_code == 200
    assert b"".join(valid.streaming_content) == b"synthetic-audio"
    assert provider_calls == [("synthetic-tts", "fixture-voice")]
    assert client.get("/v1/health").status_code == 200
