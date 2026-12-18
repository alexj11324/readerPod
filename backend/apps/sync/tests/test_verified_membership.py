import json
from datetime import UTC, datetime, timedelta

import pytest

from apps.accounts.models import UserProfile
from apps.sync.models import EntitlementEvent, UserEntitlement


@pytest.mark.django_db
def test_django_paid_membership_uses_the_verified_edge_snapshot(client, settings):
    settings.WORKER_SHARED_SECRET = "test-membership-forwarding"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    member = UserProfile.objects.create(clerk_user_id="member_549")
    stale = UserProfile.objects.create(
        clerk_user_id="stale_549", pro_entitlement_active=True
    )
    expiry = (datetime.now(UTC) + timedelta(days=1)).isoformat()
    pro = {
        "tier": "pro", "status": "active", "product_id": "app.readerpod.pro.annual",
        "expires_at": expiry, "grace_period_expires_at": None,
    }
    free = {
        "tier": "free", "status": "expired", "product_id": None,
        "expires_at": None, "grace_period_expires_at": None,
    }

    def edge(profile, snapshot):
        return {
            "HTTP_X_WORKER_SECRET": settings.WORKER_SHARED_SECRET,
            "HTTP_X_READERPOD_API_USER_ID": profile.clerk_user_id,
            "HTTP_X_READERPOD_MEMBERSHIP": json.dumps(snapshot),
        }

    # A successful purchase has already propagated to the billing provider, but
    # no webhook has populated the Django projection.
    received = client.post("/v1/sync/entitlements/sync", **edge(member, pro))
    assert received.status_code == 200
    assert received.json()["tier"] == "pro"
    assert received.json()["pro_entitlement_active"] is True
    assert client.get("/v1/reader-audio/audio/quota", **edge(member, pro)).json()["tier"] == "pro"
    assert client.get("/v1/co-reader/co-reader/quota", **edge(member, pro)).json()["tier"] == "pro"

    independent = client.get("/v1/sync/entitlements/me", **edge(stale, free))
    assert independent.json()["tier"] == "free"
    assert client.get("/v1/reader-audio/audio/quota", **edge(stale, free)).json()["tier"] == "free"
    plus = {**pro, "tier": "plus", "product_id": "app.readerpod.plus.annual"}
    assert client.get("/v1/sync/entitlements/me", **edge(member, plus)).json()["tier"] == "plus"
    assert client.get("/v1/reader-audio/audio/quota", **edge(member, plus)).json()["tier"] == "free"

    assert client.get(
        "/v1/sync/entitlements/me", **{**edge(member, pro), "HTTP_X_WORKER_SECRET": "forged"}
    ).status_code == 401
    assert client.get(
        "/v1/sync/entitlements/me",
        **{**edge(member, pro), "HTTP_X_READERPOD_MEMBERSHIP": ""},
    ).status_code == 503
    assert client.get(
        "/v1/reader-audio/audio/quota",
        **{**edge(stale, free), "HTTP_X_READERPOD_MEMBERSHIP": ""},
    ).status_code == 503
    # Authorization of Pro podcast generation is distinct from paid provider calls:
    # a missing article makes authenticated Pro reach the ordinary validation.
    payload = {"article_id": "f1b0a427-bdfc-4494-84ef-a039d514fdba", "target_language": "en"}
    response = client.post("/v1/extended/audio/ai-podcasts", payload, content_type="application/json", HTTP_IDEMPOTENCY_KEY="readerpod-549-pro", **edge(member, pro))
    assert response.status_code == 404
    response = client.post("/v1/extended/audio/ai-podcasts", payload, content_type="application/json", HTTP_IDEMPOTENCY_KEY="readerpod-549-free", **edge(stale, free))
    assert response.status_code == 403
    assert EntitlementEvent.objects.count() == UserEntitlement.objects.count() == 0
    stale.refresh_from_db()
    assert stale.pro_entitlement_active is True


@pytest.mark.django_db
def test_django_without_provisioned_gateway_keeps_existing_membership_behavior(client, settings):
    settings.WORKER_SHARED_SECRET = "test-membership-unconfigured"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = False
    existing = UserProfile.objects.create(clerk_user_id="legacy_549", pro_entitlement_active=True)
    gateway = {"HTTP_X_WORKER_SECRET": settings.WORKER_SHARED_SECRET,
               "HTTP_X_READERPOD_API_USER_ID": existing.clerk_user_id}
    assert client.get("/v1/sync/entitlements/me", **gateway).json()["tier"] == "pro"
    assert client.get("/v1/reader-audio/audio/quota", **gateway).json()["tier"] == "pro"
