import pytest
from django.test import Client, RequestFactory, override_settings

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle, LibraryItem


@pytest.fixture
def seed_library(db):
    alice = UserProfile.objects.create(clerk_user_id="user_alice_pat", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="user_bob_pat", email="bob@example.com")

    alice_article = CanonicalArticle.objects.create(
        canonical_url="https://paulgraham.com/think.html",
        url_hash="hash_alice_think_001",
        source_domain="paulgraham.com",
        title="How to Think for Yourself",
        authors=["Paul Graham"],
        word_count=2400,
    )
    bob_article = CanonicalArticle.objects.create(
        canonical_url="https://stratechery.com/bob-private/",
        url_hash="hash_bob_private_002",
        source_domain="stratechery.com",
        title="Bob Private Essay",
        authors=["Ben Thompson"],
        word_count=1800,
    )

    alice_item = LibraryItem.objects.create(
        user=alice,
        article=alice_article,
        state=LibraryItem.State.QUEUE,
        saved_via=LibraryItem.SavedVia.MANUAL,
        import_status=LibraryItem.ImportStatus.READY,
    )
    LibraryItem.objects.create(
        user=bob,
        article=bob_article,
        state=LibraryItem.State.QUEUE,
        saved_via=LibraryItem.SavedVia.MANUAL,
        import_status=LibraryItem.ImportStatus.READY,
    )
    return {"alice": alice, "bob": bob, "alice_item": alice_item}


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="super-secret-edge-key-123", CLERK_JWKS_URL="")
def test_valid_worker_secret_and_api_user_header_authenticates_internal_edge_subject(seed_library):
    client = Client()
    # Internal Edge-to-Django Container identity bridge (without retired PAT Authorization header)
    resp = client.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="super-secret-edge-key-123",
        HTTP_X_READERPOD_API_USER_ID="user_alice_pat",
    )
    assert resp.status_code == 200
    data = resp.json()
    assert len(data["items"]) == 1
    assert data["items"][0]["id"] == str(seed_library["alice_item"].id)
    assert data["items"][0]["article"]["title"] == "How to Think for Yourself"

    # Existing user email is preserved (not clobbered)
    alice = UserProfile.objects.get(clerk_user_id="user_alice_pat")
    assert alice.email == "alice@example.com"


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="super-secret-edge-key-123", CLERK_JWKS_URL="")
@pytest.mark.parametrize(
    "pat_header",
    [
        "Bearer rp_live_0123456789abcdef0123456789abcdef",
        "Bearer RP_LIVE_0123456789ABCDEF0123456789ABCDEF",
        "Bearer rp_pat_0123456789abcdef0123456789abcdef",
        "Bearer RP_PAT_0123456789ABCDEF0123456789ABCDEF",
    ],
)
def test_retired_personal_api_tokens_always_rejected_even_with_valid_worker_secret(seed_library, pat_header):
    client = Client()
    resp = client.get(
        "/v1/library/items",
        HTTP_AUTHORIZATION=pat_header,
        HTTP_X_WORKER_SECRET="super-secret-edge-key-123",
        HTTP_X_READERPOD_API_USER_ID="user_alice_pat",
    )
    assert resp.status_code == 401


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="super-secret-edge-key-123", CLERK_JWKS_URL="")
def test_valid_worker_secret_cannot_provision_new_owner_on_a_product_read():
    client = Client()
    assert not UserProfile.objects.filter(clerk_user_id="user_new_pat_99").exists()

    resp = client.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="super-secret-edge-key-123",
        HTTP_X_READERPOD_API_USER_ID="user_new_pat_99",
    )
    assert resp.status_code == 401
    assert not UserProfile.objects.filter(clerk_user_id="user_new_pat_99").exists()


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="super-secret-edge-key-123", CLERK_JWKS_URL="")
def test_wrong_or_missing_worker_secret_returns_401(seed_library):
    client = Client()

    # Wrong secret + spoofed API user header -> 401
    wrong_secret = client.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="wrong-secret",
        HTTP_X_READERPOD_API_USER_ID="user_alice_pat",
    )
    assert wrong_secret.status_code == 401

    # Missing secret + spoofed API user header -> 401
    missing_secret = client.get(
        "/v1/library/items",
        HTTP_X_READERPOD_API_USER_ID="user_alice_pat",
    )
    assert missing_secret.status_code == 401

    # Valid secret but missing X-ReaderPod-Api-User-Id -> 401
    missing_user = client.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="super-secret-edge-key-123",
    )
    assert missing_user.status_code == 401


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="", CLERK_JWKS_URL="")
def test_empty_configured_worker_secret_fails_closed(seed_library):
    client = Client()
    resp = client.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="",
        HTTP_X_READERPOD_API_USER_ID="user_alice_pat",
    )
    assert resp.status_code == 401


@pytest.mark.django_db
@override_settings(WORKER_SHARED_SECRET="direct-secret-456", CLERK_JWKS_URL="")
def test_clerk_bearer_auth_authenticate_method_directly():
    UserProfile.objects.create(clerk_user_id="user_direct_1")
    rf = RequestFactory()
    auth = ClerkBearerAuth()

    valid_req = rf.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="direct-secret-456",
        HTTP_X_READERPOD_API_USER_ID="user_direct_1",
    )
    # Non-PAT token with valid internal worker headers authenticates active owner
    user = auth.authenticate(valid_req, "internal_edge_verified_context")
    assert user is not None
    assert user.clerk_user_id == "user_direct_1"

    # Retired PAT prefixes are ALWAYS rejected even when valid worker headers are present
    assert auth.authenticate(valid_req, "rp_live_token_abc12345") is None
    assert auth.authenticate(valid_req, "rp_pat_token_abc12345") is None

    bad_req = rf.get(
        "/v1/library/items",
        HTTP_X_WORKER_SECRET="bad-secret",
        HTTP_X_READERPOD_API_USER_ID="user_direct_1",
    )
    assert auth.authenticate(bad_req, "internal_edge_verified_context") is None
