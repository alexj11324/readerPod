from types import SimpleNamespace

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.test import Client
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.extended.models import NewsletterAlias
from apps.extended.service import issue_browser_extension_token
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store

ALIAS_ROUTE = "/v1/extended/newsletters/alias"
INBOX_ROUTE = "/v1/extended/newsletters/inbox"
INBOUND_ROUTE = "/v1/extended/internal/newsletters/inbound"
TEST_EMAIL_SECRET = "synthetic-email-worker-secret-421"
TEST_WORKER_SECRET = "synthetic-worker-shared-secret-421"


@pytest.fixture
def synthetic_clerk(settings, monkeypatch):
    settings.CLERK_JWKS_URL = "https://clerk-fixture.invalid/.well-known/jwks.json"
    settings.CLERK_ISSUER = "https://clerk-fixture.invalid"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    settings.EMAIL_WORKER_SECRET = TEST_EMAIL_SECRET
    settings.WORKER_SHARED_SECRET = TEST_WORKER_SECRET

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    verifier = SimpleNamespace(
        get_signing_key_from_jwt=lambda _: SimpleNamespace(key=key.public_key())
    )
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: verifier)

    def sign(subject: str, *, email: str = "", exp_offset: int = 300) -> dict[str, str]:
        claims = {
            "iss": settings.CLERK_ISSUER,
            "aud": settings.CLERK_AUDIENCE,
            "sub": subject,
            "sid": f"session-{subject}",
            "email": email,
            "exp": int(timezone.now().timestamp()) + exp_offset,
        }
        token = jwt.encode(claims, key, algorithm="RS256")
        return {"Authorization": f"Bearer {token}"}

    return sign


def _initialize_synthetic_account(client: Client, headers: dict[str, str]) -> None:
    # Installing a valid fixture session is distinct from provisioning its account.
    reply = client.post(
        "/v1/users/session/initialize", data="{}", content_type="application/json", headers=headers
    )
    assert reply.status_code == 200
    assert reply["X-ReaderPod-Native-Setup"] == "readerpod-native-setup-v1"
    assert reply.json() == {"policy": "readerpod-account-v1", "ready": True}


def _deliver_synthetic_newsletter(
    client: Client,
    *,
    recipient_local_part: str,
    sender_email: str,
    sender_name: str,
    message_id: str,
    subject: str,
    markdown_body: str,
    hero_image_url: str | None = None,
    auth_header: str = f"Bearer {TEST_EMAIL_SECRET}",
    extra_headers: dict[str, str] | None = None,
):
    headers = {"Authorization": auth_header}
    if extra_headers:
        headers.update(extra_headers)
    return client.post(
        INBOUND_ROUTE,
        data={
            "recipient_local_part": recipient_local_part,
            "sender_email": sender_email,
            "sender_name": sender_name,
            "message_id": message_id,
            "subject": subject,
            "markdown_body": markdown_body,
            "hero_image_url": hero_image_url,
            "spf_pass": True,
            "dkim_pass": True,
            "received_at": "2026-12-16T10:30:00Z",
            "list_id": "<dispatch.synthetic.invalid>",
        },
        content_type="application/json",
        headers=headers,
    )


def _spy_private_body_reads(monkeypatch):
    calls: list[str] = []
    orig_read = article_content_repo.read_article_content
    orig_get_text = content_store.get_text
    orig_get_json = content_store.get_json

    def traced_read(*args, **kwargs):
        calls.append("read_article_content")
        return orig_read(*args, **kwargs)

    def traced_get_text(key: str):
        calls.append(f"get_text:{key}")
        return orig_get_text(key)

    def traced_get_json(key: str):
        calls.append(f"get_json:{key}")
        return orig_get_json(key)

    monkeypatch.setattr(article_content_repo, "read_article_content", traced_read)
    monkeypatch.setattr(content_store, "get_text", traced_get_text)
    monkeypatch.setattr(content_store, "get_json", traced_get_json)
    return calls


@pytest.mark.django_db
def test_two_synthetic_accounts_read_only_their_own_forwarded_newsletters(
    client, synthetic_clerk, monkeypatch
):
    alice_headers = synthetic_clerk("clerk_synth_alice_421", email="alice@synth.invalid")
    bob_headers = synthetic_clerk("clerk_synth_bob_421", email="bob@synth.invalid")
    assert client.get(ALIAS_ROUTE, headers=alice_headers).status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id="clerk_synth_alice_421").exists()
    _initialize_synthetic_account(client, alice_headers)
    _initialize_synthetic_account(client, bob_headers)

    alice_alias_resp = client.get(ALIAS_ROUTE, headers=alice_headers)
    bob_alias_resp = client.get(ALIAS_ROUTE, headers=bob_headers)
    assert alice_alias_resp.status_code == 200
    assert bob_alias_resp.status_code == 200
    assert alice_alias_resp["Cache-Control"] == "private, no-store"
    assert alice_alias_resp["Vary"] == "Authorization"

    alice_addr = alice_alias_resp.json()["address"]
    bob_addr = bob_alias_resp.json()["address"]
    alice_local = alice_addr.split("@")[0]
    bob_local = bob_addr.split("@")[0]
    assert alice_local.startswith("rp-")
    assert bob_local.startswith("rp-")
    assert alice_local != bob_local

    # Deliver distinct synthetic newsletters to Alice and Bob via EMAIL_WORKER_SECRET
    r_alice = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=alice_local,
        sender_email="editorial@alpha-synth.invalid",
        sender_name="Alpha Dispatch",
        message_id="<alice-synth-001@alpha-synth.invalid>",
        subject="Alice Private Systems Brief",
        markdown_body="# Alice Brief\n\nAlice-only confidential newsletter body.",
        hero_image_url="https://cdn.synth.invalid/alice-cover.png",
    )
    assert r_alice.status_code == 202 and r_alice.json()["status"] == "queued"

    r_bob = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=bob_local,
        sender_email="editorial@beta-synth.invalid",
        sender_name="Beta Digest",
        message_id="<bob-synth-001@beta-synth.invalid>",
        subject="Bob Private Architecture Notes",
        markdown_body="# Bob Notes\n\nBob-only confidential newsletter body.",
    )
    assert r_bob.status_code == 202 and r_bob.json()["status"] == "queued"

    # Alice reads ONLY Alice's mail via omitted token, ?token=, and ?address=
    for query in ("", f"?token={alice_local}", f"?address={alice_addr}"):
        resp = client.get(f"{INBOX_ROUTE}{query}", headers=alice_headers)
        assert resp.status_code == 200
        assert resp["Cache-Control"] == "private, no-store"
        assert resp["Vary"] == "Authorization"
        data = resp.json()
        assert data["ok"] is True
        assert data["token"] == alice_local
        assert data["forwarding_address"] == alice_addr
        assert data["count"] == 1
        assert len(data["items"]) == 1
        item = data["items"][0]
        assert item["title"] == "Alice Private Systems Brief"
        assert item["sender_name"] == "Alpha Dispatch"
        assert item["sender_email"] == "editorial@alpha-synth.invalid"
        assert item["source"] == "forwarding"
        assert item["hero_image_url"] == "https://cdn.synth.invalid/alice-cover.png"
        assert "Alice-only confidential" in item["plain_text"]
        assert "Bob-only" not in item["plain_text"]

    # Bob reads ONLY Bob's mail
    bob_inbox = client.get(f"{INBOX_ROUTE}?token={bob_local}", headers=bob_headers)
    assert bob_inbox.status_code == 200
    bob_data = bob_inbox.json()
    assert bob_data["token"] == bob_local
    assert bob_data["count"] == 1
    assert bob_data["items"][0]["title"] == "Bob Private Architecture Notes"
    assert "Bob-only confidential" in bob_data["items"][0]["plain_text"]
    assert "Alice-only" not in bob_data["items"][0]["plain_text"]

    # Cross-account read (Bob requesting Alice's alias) MUST be denied WITHOUT reading private bodies
    body_reads = _spy_private_body_reads(monkeypatch)
    for cross_query in (f"?token={alice_local}", f"?address={alice_addr}"):
        denied = client.get(f"{INBOX_ROUTE}{cross_query}", headers=bob_headers)
        assert denied.status_code == 403
        assert denied["Cache-Control"] == "private, no-store"
        assert denied.json()["ok"] is False
        assert denied.json()["code"] == "FORWARDING_ALIAS_FORBIDDEN"
        assert "Alice-only" not in denied.content.decode("utf-8")
    assert body_reads == [], f"Cross-account denied read must not read private bodies: {body_reads}"


@pytest.mark.django_db
def test_anonymous_disabled_rotated_unowned_legacy_and_guessed_reads_denied_without_body_reads(
    client, synthetic_clerk, monkeypatch
):
    alice_headers = synthetic_clerk("clerk_synth_alice_lifecycle", email="alice-life@synth.invalid")
    _initialize_synthetic_account(client, alice_headers)
    alice_alias_resp = client.get(ALIAS_ROUTE, headers=alice_headers)
    assert alice_alias_resp.status_code == 200
    alice_addr = alice_alias_resp.json()["address"]
    alice_local = alice_addr.split("@")[0]

    delivered = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=alice_local,
        sender_email="news@synth.invalid",
        sender_name="Synth Weekly",
        message_id="<alice-life-001@synth.invalid>",
        subject="Lifecycle Issue 1",
        markdown_body="Private issue body for lifecycle verification.",
    )
    assert delivered.status_code == 202 and delivered.json()["status"] == "queued"

    # Seed an unowned legacy DB newsletter row AND a legacy unowned R2 object
    unowned_article = CanonicalArticle.objects.create(
        source_type="newsletter",
        canonical_url="newsletter://legacy.invalid/unowned-001",
        url_hash="legacy_unowned_hash_421",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=None,
        source_domain="legacy.invalid",
        title="Historical Unowned Newsletter",
        authors=["Legacy Author"],
        word_count=12,
    )
    content_store.put_json(
        "forwarding/inbox/a7f2/1765276200000-fwd_legacy.json",
        {"id": "fwd_legacy", "title": "Legacy R2 Secret", "plain_text": "Must never be read"},
    )

    alice_profile = UserProfile.objects.get(clerk_user_id="clerk_synth_alice_lifecycle")
    _, ext_token = issue_browser_extension_token(
        user=alice_profile, browser="safari", label="Extension"
    )

    body_reads = _spy_private_body_reads(monkeypatch)
    initial_user_count = UserProfile.objects.count()
    initial_alias_count = NewsletterAlias.objects.count()

    # 1. Anonymous, forged, expired, unprovisioned/erased user, bare worker secret, email secret, extension token -> 401
    for headers in (
        {},
        {"Authorization": "Bearer not-a-real-jwt-token"},
        synthetic_clerk("clerk_synth_alice_lifecycle", exp_offset=-60),
        synthetic_clerk("clerk_synth_erased_or_missing_421", email="missing@synth.invalid"),
        {"X-Worker-Secret": TEST_WORKER_SECRET},
        {"Authorization": f"Bearer {TEST_EMAIL_SECRET}"},
        {"Authorization": f"Bearer {ext_token}"},
    ):
        resp = client.get(f"{INBOX_ROUTE}?token={alice_local}", headers=headers)
        assert resp.status_code == 401
    assert UserProfile.objects.count() == initial_user_count
    assert NewsletterAlias.objects.count() == initial_alias_count
    assert body_reads == []

    # 2. Unowned legacy token & guessed email/identifier -> 403 without reading bodies or auto-assigning
    for guessed in (
        "?token=a7f2",
        "?token=reader-a7f2",
        "?address=reader-a7f2@mail.getreaderpod.app",
        "?address=alice-life@synth.invalid",
        "?token=alice-life",
        "?token=clerk_synth_alice_lifecycle",
        f"?address={alice_local}@evil-domain.invalid",
    ):
        resp = client.get(f"{INBOX_ROUTE}{guessed}", headers=alice_headers)
        assert resp.status_code == 403, f"Expected 403 for {guessed}, got {resp.status_code}"
        assert resp.json()["code"] == "FORWARDING_ALIAS_FORBIDDEN"

    # Path traversal / invalid token -> 400 without body reads
    bad_syntax = client.get(f"{INBOX_ROUTE}?token=../secret", headers=alice_headers)
    assert bad_syntax.status_code == 400
    assert bad_syntax.json()["code"] == "INVALID_FORWARDING_TOKEN"

    unowned_article.refresh_from_db()
    assert unowned_article.owner_user is None
    assert NewsletterAlias.objects.count() == initial_alias_count
    assert body_reads == []

    # 3. Rotate alias -> old rotated alias denied (403) without body reads & rejects inbound mail
    rot_resp = client.post(ALIAS_ROUTE, headers=alice_headers)
    assert rot_resp.status_code == 201
    rotated_new_local = rot_resp.json()["address"].split("@")[0]
    assert rotated_new_local != alice_local

    old_read = client.get(f"{INBOX_ROUTE}?token={alice_local}", headers=alice_headers)
    assert old_read.status_code == 403
    assert old_read.json()["code"] == "FORWARDING_ALIAS_INACTIVE"
    assert body_reads == []

    old_inbound = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=alice_local,
        sender_email="news@synth.invalid",
        sender_name="Synth Weekly",
        message_id="<alice-old-alias@synth.invalid>",
        subject="Should Reject Rotated",
        markdown_body="Should not ingest.",
    )
    assert old_inbound.status_code == 202
    assert old_inbound.json()["status"] == "rejected_blocked_sender"

    # 4. Disable alias -> both explicit token and omitted token denied (403) without body reads
    disable_resp = client.delete(ALIAS_ROUTE, headers=alice_headers)
    assert disable_resp.status_code == 200
    assert disable_resp.json()["status"] == "disabled"

    # GET /newsletters/alias must preserve disabled state instead of silently minting an active alias
    alias_after_disable = client.get(ALIAS_ROUTE, headers=alice_headers)
    assert alias_after_disable.status_code == 200
    assert alias_after_disable.json()["status"] == "disabled"

    for disabled_query in ("", f"?token={rotated_new_local}"):
        resp = client.get(f"{INBOX_ROUTE}{disabled_query}", headers=alice_headers)
        assert resp.status_code == 403
        assert resp.json()["code"] == "FORWARDING_ALIAS_DISABLED"
    assert body_reads == []

    disabled_inbound = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=rotated_new_local,
        sender_email="news@synth.invalid",
        sender_name="Synth Weekly",
        message_id="<alice-disabled-alias@synth.invalid>",
        subject="Should Reject Disabled",
        markdown_body="Should not ingest.",
    )
    assert disabled_inbound.status_code == 202
    assert disabled_inbound.json()["status"] == "rejected_blocked_sender"
    assert not LibraryItem.objects.filter(article=unowned_article).exists()


@pytest.mark.django_db
def test_distinct_email_and_worker_service_authentication_boundaries(
    client, settings, synthetic_clerk, monkeypatch
):
    alice_headers = synthetic_clerk("clerk_synth_auth_alice", email="auth-alice@synth.invalid")
    bob_headers = synthetic_clerk("clerk_synth_auth_bob", email="auth-bob@synth.invalid")
    _initialize_synthetic_account(client, alice_headers)
    _initialize_synthetic_account(client, bob_headers)

    alice_local = client.get(ALIAS_ROUTE, headers=alice_headers).json()["address"].split("@")[0]
    bob_local = client.get(ALIAS_ROUTE, headers=bob_headers).json()["address"].split("@")[0]

    # Inbound endpoint MUST fail closed when EMAIL_WORKER_SECRET is unset (never accept dev fallback)
    settings.EMAIL_WORKER_SECRET = ""
    unset_resp = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=alice_local,
        sender_email="news@synth.invalid",
        sender_name="Synth",
        message_id="<unset-secret@synth.invalid>",
        subject="Unset Secret Test",
        markdown_body="Blocked.",
        auth_header="Bearer dev-email-worker-secret",
    )
    assert unset_resp.status_code == 401

    settings.EMAIL_WORKER_SECRET = TEST_EMAIL_SECRET

    # Inbound endpoint MUST reject empty/malformed payloads with 401 BEFORE schema validation (never 422)
    for bad_headers in ({}, {"Authorization": "Bearer wrong-secret"}, alice_headers):
        empty_resp = client.post(
            INBOUND_ROUTE,
            data={},
            content_type="application/json",
            headers=bad_headers,
        )
        assert empty_resp.status_code == 401

    # Inbound endpoint MUST reject Clerk JWT, X-Worker-Secret, and user-delegated headers
    for bad_headers in (
        alice_headers,
        {"X-Worker-Secret": TEST_WORKER_SECRET},
        {
            "Authorization": f"Bearer {TEST_EMAIL_SECRET}",
            "X-ReaderPod-Api-User-Id": "clerk_synth_auth_alice",
        },
    ):
        resp = client.post(
            INBOUND_ROUTE,
            data={
                "recipient_local_part": alice_local,
                "sender_email": "news@synth.invalid",
                "message_id": "<wrong-auth@synth.invalid>",
                "subject": "Wrong Auth",
                "text_body": "Blocked",
                "spf_pass": True,
                "dkim_pass": True,
            },
            content_type="application/json",
            headers=bad_headers,
        )
        assert resp.status_code == 401

    # Valid EMAIL_WORKER_SECRET ingests for Alice
    ok_inbound = _deliver_synthetic_newsletter(
        client,
        recipient_local_part=alice_local,
        sender_email="news@synth.invalid",
        sender_name="Synth",
        message_id="<ok-service-auth@synth.invalid>",
        subject="Service Auth Delivered",
        markdown_body="Delivered cleanly to Alice.",
    )
    assert ok_inbound.status_code == 202 and ok_inbound.json()["status"] == "queued"

    # Edge-proxied personal API token shape (X-Worker-Secret + X-ReaderPod-Api-User-Id) works ONLY
    # for existing owner profile + own active alias, and denies cross-account / missing user
    proxied_alice = client.get(
        f"{INBOX_ROUTE}?token={alice_local}",
        headers={
            "X-Worker-Secret": TEST_WORKER_SECRET,
            "X-ReaderPod-Api-User-Id": "clerk_synth_auth_alice",
        },
    )
    assert proxied_alice.status_code == 200
    assert proxied_alice.json()["count"] == 1
    assert proxied_alice.json()["items"][0]["title"] == "Service Auth Delivered"

    body_reads = _spy_private_body_reads(monkeypatch)
    proxied_cross = client.get(
        f"{INBOX_ROUTE}?token={bob_local}",
        headers={
            "X-Worker-Secret": TEST_WORKER_SECRET,
            "X-ReaderPod-Api-User-Id": "clerk_synth_auth_alice",
        },
    )
    assert proxied_cross.status_code == 403
    proxied_missing_user = client.get(
        f"{INBOX_ROUTE}?token={alice_local}",
        headers={
            "X-Worker-Secret": TEST_WORKER_SECRET,
            "X-ReaderPod-Api-User-Id": "clerk_never_provisioned_421",
        },
    )
    assert proxied_missing_user.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id="clerk_never_provisioned_421").exists()
    assert body_reads == []
