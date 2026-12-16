from types import SimpleNamespace
from uuid import uuid4

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.utils import timezone

from apps.accounts.erasure_boundary import freeze_admitted_erasure_owner
from apps.accounts.models import UserProfile
from apps.sync.models import ErasureAuditReceipt, ErasureRequest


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


@pytest.mark.django_db
def test_first_login_is_explicit_idempotent_and_cannot_resurrect_a_fenced_owner(client, settings, monkeypatch):
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    settings.WORKER_SHARED_SECRET = "only-synthetic-worker"
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)
    subject = "fixture-first-sign-in"
    token = jwt.encode({
        "sub": subject, "iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE,
        "exp": int(timezone.now().timestamp()) + 300,
    }, key, algorithm="RS256")
    jwt_header = {"Authorization": f"Bearer {token}"}
    service_header = {
        "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
        "X-ReaderPod-Api-User-Id": subject,
    }
    begin = "/v1/users/session/initialize"
    authority = "/v1/internal/accounts/product-session"
    def enroll(headers, body="{}"):
        return client.post(begin, body, headers=headers, content_type="application/json")

    for headers in ({}, service_header):
        assert enroll(headers).status_code == 401
    assert enroll(jwt_header, '{"owner":"fixture-other"}').status_code == 400
    assert client.get("/v1/library/items", headers=jwt_header).status_code == 401
    assert client.get(authority, headers=jwt_header).status_code == 401
    assert not UserProfile.objects.exists()

    for _ in range(2):
        accepted = enroll(jwt_header)
        assert accepted.status_code == 200
        assert accepted.json() == {"policy": "readerpod-account-v1", "ready": True}
        assert accepted["Cache-Control"] == "private, no-store"
    owner = UserProfile.objects.get(clerk_user_id=subject)
    assert UserProfile.objects.count() == 1
    assert client.get(authority, headers=service_header).status_code == 204
    assert client.get(authority, headers=jwt_header).status_code == 204

    pending = ErasureRequest.objects.create(user_id=owner.id)
    assert freeze_admitted_erasure_owner(job_id=pending.id, owner_id=owner.id, verified_subject=subject)
    assert client.get(authority, headers=jwt_header).status_code == 401
    assert client.get(authority, headers=service_header).status_code == 401
    assert enroll(jwt_header).status_code == 401
    # Drop only a disposable fixture row. Never call a deletion route or issuer.
    UserProfile.objects.filter(pk=owner.pk).delete()
    assert enroll(jwt_header).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=subject).exists()
    assert not ErasureAuditReceipt.objects.exists()


    possibly_erased_subject = "fixture-prior-unscoped-erasure"
    ErasureRequest.objects.create(
        user_id=uuid4(), clerk_user_id=possibly_erased_subject,
        status=ErasureRequest.Status.COMPLETED,
    )
    possible_legacy_token = jwt.encode({
        "sub": possibly_erased_subject, "iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE,
        "exp": int(timezone.now().timestamp()) + 300,
    }, key, algorithm="RS256")
    assert enroll({"Authorization": f"Bearer {possible_legacy_token}"}).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id=possibly_erased_subject).exists()


@pytest.mark.django_db
def test_issued_product_receipts_require_and_report_the_actual_paired_artifact(client, settings, monkeypatch):
    settings.CLERK_JWKS_URL = "https://fixture.invalid/jwks"
    settings.CLERK_ISSUER = "https://fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key()))
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)
    artifact = "a" * 64
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: artifact)
    subject = "fixture-pair-first-login"
    token = jwt.encode({
        "sub": subject, "iss": settings.CLERK_ISSUER, "aud": settings.CLERK_AUDIENCE,
        "exp": int(timezone.now().timestamp()) + 300,
    }, key, algorithm="RS256")
    auth = {"Authorization": f"Bearer {token}"}
    expected = "X-ReaderPod-Expected-Django-Artifact"
    observed = "X-ReaderPod-Django-Artifact"
    begin = "/v1/users/session/initialize"
    probe = "/v1/internal/accounts/product-session"

    for supplied in (auth, auth | {expected: "b" * 64}):
        denied = client.post(begin, "{}", content_type="application/json", headers=supplied)
        assert denied.status_code == 503
        assert denied["Cache-Control"] == "private, no-store"
        assert observed not in denied.headers
    assert not UserProfile.objects.filter(clerk_user_id=subject).exists()
    assert client.get(probe, headers=auth | {expected: artifact}).status_code == 401

    exact = auth | {expected: artifact}
    initialized = client.post(begin, "{}", content_type="application/json", headers=exact)
    assert initialized.status_code == 200 and initialized[observed] == artifact
    assert initialized.json() == {"policy": "readerpod-account-v1", "ready": True}
    for supplied in (auth, auth | {expected: "b" * 64}):
        mismatch = client.get(probe, headers=supplied)
        assert mismatch.status_code == 503 and observed not in mismatch.headers
    confirmed = client.get(probe, headers=exact)
    assert confirmed.status_code == 204 and confirmed[observed] == artifact
    assert confirmed["Cache-Control"] == "private, no-store"
    assert confirmed["Vary"] == "Authorization"
