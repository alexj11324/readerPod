from datetime import timedelta

import pytest
from django.db import DatabaseError
from django.test import Client
from django.utils import timezone

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.metadata_policy import source_polling_disposition
from apps.discovery.models import DiscoverRecommendationSnapshot
from apps.discovery.owner_paywall_snapshot import (
    OWNER_PAYWALL_CURRENT_KEY,
    OWNER_PAYWALL_POLICY_VERSION,
    OWNER_PAYWALL_RANKING_ENGINE,
    OwnerPaywallUnavailable,
    current_owner_paywall,
    load_current_owner_paywall,
    owner_paywall_operation,
    parse_owner_paywall_snapshot,
)
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo


def create_approved_fixture(domains, *, revision=1):
    return DiscoverRecommendationSnapshot.objects.create(
        snapshot_scope_key=OWNER_PAYWALL_CURRENT_KEY,
        policy_version=OWNER_PAYWALL_POLICY_VERSION,
        ranking_engine=OWNER_PAYWALL_RANKING_ENGINE,
        payload_json={"revision": revision, "domains": domains},
        expires_at=timezone.now() + timedelta(days=1),
    )


@pytest.mark.django_db
def test_live_revision_removal_unavailable_and_private_library(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "local-fixture-secret")
    user = UserProfile.objects.create(clerk_user_id="test-reader")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: user if token == "test-reader" else None)
    url, url_hash = canonicalize_url("https://edition.held.example/synthetic/article")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=url_hash, visibility_zone="public", source_type="web",
        source_domain="edition.held.example", title="Synthetic owner-policy edition", access_state="public_full",
    )
    item = LibraryItem.objects.create(user=user, article=article, import_status="ready")
    private = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=url_hash, visibility_zone="private", owner_user=user, source_type="web",
        source_domain="edition.held.example", title="Synthetic private edition", access_state="authorized_full",
    )
    private_item = LibraryItem.objects.create(user=user, article=private, import_status="ready")
    for target in (article, private):
        article_content_repo.write_article_content(target, blocks=[{
            "locator_id": "blk_v1_0000_1111aaaa", "position": 0, "block_type": "paragraph",
            "plain_text": "A readable synthetic saved edition with no publisher traffic.",
        }])
    client = Client()
    service_path = "/v1/discover/owner-paywall-snapshot"
    service = {"HTTP_X_WORKER_SECRET": "local-fixture-secret"}
    human = {"HTTP_AUTHORIZATION": "Bearer test-reader"}
    assert client.get(service_path, **service).status_code == 503
    assert client.get(service_path, **human).status_code == 401
    assert client.get(service_path, HTTP_X_READERPOD_API_USER_ID=user.clerk_user_id, **service).status_code == 401
    row = create_approved_fixture(["held.example", "another.example"])
    before = client.get(service_path, **service)
    assert before.status_code == 200
    assert before.json() == {"revision": 1, "domains": ["another.example", "held.example"]}
    assert "no-store" in before["Cache-Control"]
    assert evaluate_extraction_policy(url).decision == "paywall_handoff"
    assert evaluate_extraction_policy("https://held.example.invalid/fictional").decision == "open"
    assert source_polling_disposition(site_domain="held.example", feed_url="", is_active=True, is_withdrawn=False) == "policy_hold"
    detail = client.get(f"/v1/library/items/{item.id}", **human)
    assert detail.json()["article"]["fallback_reason"] == "owner_paywall_policy"
    assert client.get(f"/v1/library/items/{item.id}/content", **human).json()["code"] == "owner_paywall_policy"
    assert client.get(f"/v1/library/items/{private_item.id}/content", **human).status_code == 200

    with owner_paywall_operation():
        assert current_owner_paywall().revision == 1
        DiscoverRecommendationSnapshot.objects.filter(pk=row.pk).update(payload_json={"revision": 2, "domains": []})
        assert current_owner_paywall().held("held.example")  # One decision within already-admitted work.
    assert client.get(service_path, **service).json() == {"revision": 2, "domains": []}
    stale = client.get(f"/v1/library/items/{item.id}", HTTP_X_READERPOD_OWNER_PAYWALL_REVISION="1", **service, **human)
    assert stale.status_code == 503
    assert stale.json()["code"] == "owner_paywall_snapshot_changed"
    forged = client.get(f"/v1/library/items/{item.id}", HTTP_X_READERPOD_OWNER_PAYWALL_REVISION="1", **human)
    assert forged.status_code == 200
    assert forged.json()["article"]["access_state"] == "public_full"
    assert evaluate_extraction_policy(url).decision == "open"
    assert source_polling_disposition(site_domain="held.example", feed_url="", is_active=True, is_withdrawn=False) == "active"
    detail = client.get(f"/v1/library/items/{item.id}", **human)
    assert detail.json()["article"]["access_state"] == "public_full"
    assert detail.json()["article"]["fallback_reason"] is None
    assert client.get(f"/v1/library/items/{item.id}/content", **human).status_code == 200

    def broken(*args, **kwargs):
        raise DatabaseError("synthetic unavailable connection")

    monkeypatch.setattr(DiscoverRecommendationSnapshot.objects, "filter", broken)
    with pytest.raises(OwnerPaywallUnavailable):
        load_current_owner_paywall()
    assert evaluate_extraction_policy(url).decision == "open"
    assert client.get(service_path, **service).status_code == 503


@pytest.mark.parametrize("rev,domains", [(False, []), (0, []), (1, ["held.example", "held.example"]), (1, ["https://held.example"])])
def test_snapshot_invalidity_cannot_be_an_approved_empty_policy(rev, domains):
    with pytest.raises(OwnerPaywallUnavailable):
        parse_owner_paywall_snapshot(rev, domains)
