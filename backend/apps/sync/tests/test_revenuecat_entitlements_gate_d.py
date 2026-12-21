"""Gate D RevenueCat Webhook & Server-Verified Entitlement Lifecycle Tests (Issue #32).

Covers mock RevenueCat StoreKit 2 webhooks with zero real charges:
- Invalid / missing Authorization signature rejection (401 fail-closed)
- Initial purchase (matching exact iOS StoreKit product IDs `app.readerpod.pro.annual` & `.monthly`)
- Renewal, uncancellation, and product change (monthly -> annual)
- Cancellation before period end (retains Pro until expiry) vs already expired (downgrades cleanly)
- Billing grace period (`BILLING_ISSUE`) + recovery renewal + expiration downgrade
- Refund (`REFUND`) & revocation (`SUBSCRIPTION_REVOKED`) immediate revoke with ZERO user data loss
- Duplicate webhook idempotency (`event.id`) & out-of-order stale timestamp guard (`event_timestamp_ms`)
- Cross-device Clerk ID resolution and server-authoritative entitlement enforcement (no client spoof)
"""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta

import pytest
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle, LibraryItem
from apps.sync.models import EntitlementEvent, Highlight, Note, UserEntitlement

pytestmark = pytest.mark.usefixtures("revenuecat_test_settings")

WEBHOOK_AUTH = {"Authorization": "Bearer readerpod-test-fixture"}


def _auth(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def _seed_user_data(user: UserProfile) -> tuple[LibraryItem, Highlight, Note]:
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=f"https://example.com/gate-d-{uuid.uuid4().hex[:8]}",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.com",
        title="Sustainable Reading Systems",
        detected_language="en",
    )
    item = LibraryItem.objects.create(user=user, article=article, tags=["reading"])
    hl = Highlight.objects.create(
        user=user,
        library_item=item,
        article=article,
        locator_id="blk_v1_0000_deadbeef",
        start_offset=0,
        end_offset=11,
        quoted_text="Sustainable",
    )
    note = Note.objects.create(
        user=user,
        library_item=item,
        locator_id="blk_v1_0000_deadbeef",
        body="Must survive downgrade and refund intact.",
    )
    return item, hl, note


def _webhook_body(
    *,
    event_id: str,
    event_type: str,
    app_user_id: str,
    ts_ms: int,
    product_id: str | None = "app.readerpod.pro.annual",
    expiration_at_ms: int | None = None,
    grace_period_expiration_at_ms: int | None = None,
) -> dict:
    return {
        "api_version": "1.0",
        "event": {
            "id": event_id,
            "type": event_type,
            "app_user_id": app_user_id,
            "product_id": product_id,
            "environment": "PRODUCTION",
            "entitlement_ids": ["pro"],
            "store": "APP_STORE",
            "event_timestamp_ms": ts_ms,
            "expiration_at_ms": expiration_at_ms,
            "grace_period_expiration_at_ms": grace_period_expiration_at_ms,
        },
    }


@pytest.mark.django_db
def test_revenuecat_webhook_rejects_invalid_and_missing_signatures(sync_client, sync_users):
    alice = sync_users["alice"]
    payload = _webhook_body(
        event_id="gate-d-bad-sig-1",
        event_type="INITIAL_PURCHASE",
        app_user_id=str(alice.id),
        ts_ms=1_800_000_001_000,
    )

    # 1. Missing Authorization header -> 401
    r_missing = sync_client.post("/billing/webhooks/revenuecat", json=payload)
    assert r_missing.status_code == 401
    assert r_missing.json()["error_code"] == "invalid_webhook_auth"

    # 2. Wrong scheme (non-Bearer) -> 401
    r_scheme = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=payload,
        headers={"Authorization": "Basic ZGV2LXNlY3JldA=="},
    )
    assert r_scheme.status_code == 401

    # 3. Wrong secret -> 401
    r_wrong = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=payload,
        headers={"Authorization": "Bearer totally-wrong-secret"},
    )
    assert r_wrong.status_code == 401

    alice.refresh_from_db()
    assert alice.pro_entitlement_active is False
    assert EntitlementEvent.objects.filter(event_id="gate-d-bad-sig-1").count() == 0


@pytest.mark.django_db
def test_revenuecat_full_lifecycle_purchase_renewal_grace_cancel_refund_revoke(
    sync_client, sync_users
):
    alice = sync_users["alice"]
    item, hl, note = _seed_user_data(alice)

    now = timezone.now()
    future_ms = int((now + timedelta(days=30)).timestamp() * 1000)
    far_future_ms = int((now + timedelta(days=365)).timestamp() * 1000)
    past_ms = int((now - timedelta(days=1)).timestamp() * 1000)

    # 1. INITIAL_PURCHASE (monthly, resolved via Clerk ID just like iOS LiveServicesManager.logIn(userID))
    r1 = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-01-init",
            event_type="INITIAL_PURCHASE",
            app_user_id=alice.clerk_user_id,
            product_id="app.readerpod.pro.monthly",
            ts_ms=1_800_000_010_000,
            expiration_at_ms=future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r1.status_code == 200
    assert r1.json() == {"status": "applied", "event_id": "gd-evt-01-init"}
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True
    ent = UserEntitlement.objects.get(user=alice)
    assert ent.tier == UserEntitlement.Tier.PRO
    assert ent.status == UserEntitlement.Status.ACTIVE
    assert ent.product_id == "app.readerpod.pro.monthly"

    # 2. Duplicate webhook idempotency (exact same event_id)
    r_dup = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-01-init",
            event_type="INITIAL_PURCHASE",
            app_user_id=alice.clerk_user_id,
            product_id="app.readerpod.pro.monthly",
            ts_ms=1_800_000_010_000,
            expiration_at_ms=future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_dup.status_code == 200
    assert r_dup.json()["status"] == "ignored_duplicate"
    assert EntitlementEvent.objects.filter(event_id="gd-evt-01-init").count() == 1

    # 3. PRODUCT_CHANGE monthly -> annual + RENEWAL
    r_change = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-02-upgrade",
            event_type="PRODUCT_CHANGE",
            app_user_id=str(alice.id),
            product_id="app.readerpod.pro.annual",
            ts_ms=1_800_000_020_000,
            expiration_at_ms=far_future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_change.status_code == 200
    assert r_change.json()["status"] == "applied"
    ent.refresh_from_db()
    assert ent.product_id == "app.readerpod.pro.annual"
    assert ent.status == UserEntitlement.Status.ACTIVE

    # 4. BILLING_ISSUE -> grace_period keeps Pro active while grace window open
    r_grace = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-03-grace",
            event_type="BILLING_ISSUE",
            app_user_id=str(alice.id),
            product_id="app.readerpod.pro.annual",
            ts_ms=1_800_000_030_000,
            expiration_at_ms=past_ms,
            grace_period_expiration_at_ms=future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_grace.status_code == 200
    ent.refresh_from_db()
    alice.refresh_from_db()
    assert ent.status == UserEntitlement.Status.GRACE_PERIOD
    assert ent.grace_period_expires_at is not None
    assert alice.pro_entitlement_active is True

    # 5. RENEWAL recovers from grace period cleanly
    r_renew = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-04-renew",
            event_type="RENEWAL",
            app_user_id=str(alice.id),
            product_id="app.readerpod.pro.annual",
            ts_ms=1_800_000_040_000,
            expiration_at_ms=far_future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_renew.status_code == 200
    ent.refresh_from_db()
    assert ent.status == UserEntitlement.Status.ACTIVE
    assert ent.grace_period_expires_at is None

    # 6. Stale out-of-order REFUND (older timestamp) MUST be ignored
    r_stale = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-00-stale-refund",
            event_type="REFUND",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_005_000,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_stale.status_code == 200
    assert r_stale.json()["status"] == "ignored_stale"
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True

    # 7. CANCELLATION with future expiration keeps Pro active until period ends
    r_cancel_future = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-05-cancel-future",
            event_type="CANCELLATION",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_050_000,
            expiration_at_ms=future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_cancel_future.status_code == 200
    alice.refresh_from_db()
    ent.refresh_from_db()
    assert alice.pro_entitlement_active is True
    assert ent.tier == UserEntitlement.Tier.PRO

    # 8. UNCANCELLATION keeps active
    r_uncancel = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-06-uncancel",
            event_type="UNCANCELLATION",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_060_000,
            expiration_at_ms=far_future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_uncancel.status_code == 200
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True

    # 9. CANCELLATION already past expiration downgrades to Free
    r_cancel_past = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-07-cancel-past",
            event_type="CANCELLATION",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_070_000,
            expiration_at_ms=past_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_cancel_past.status_code == 200
    alice.refresh_from_db()
    ent.refresh_from_db()
    assert alice.pro_entitlement_active is False
    assert ent.tier == UserEntitlement.Tier.FREE
    assert ent.status == UserEntitlement.Status.EXPIRED

    # 10. Re-subscribe then REFUND -> immediate REVOKED downgrade with ZERO user data loss
    sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-08-resub",
            event_type="INITIAL_PURCHASE",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_080_000,
            expiration_at_ms=far_future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    r_refund = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-09-refund",
            event_type="REFUND",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_090_000,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_refund.status_code == 200
    alice.refresh_from_db()
    ent.refresh_from_db()
    assert alice.pro_entitlement_active is False
    assert ent.tier == UserEntitlement.Tier.FREE
    assert ent.status == UserEntitlement.Status.REVOKED

    # 11. SUBSCRIPTION_REVOKED also revokes immediately
    sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-10-resub2",
            event_type="INITIAL_PURCHASE",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_100_000,
            expiration_at_ms=far_future_ms,
        ),
        headers=WEBHOOK_AUTH,
    )
    r_revoke = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-11-revoked",
            event_type="SUBSCRIPTION_REVOKED",
            app_user_id=str(alice.id),
            ts_ms=1_800_000_110_000,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert r_revoke.status_code == 200
    alice.refresh_from_db()
    ent.refresh_from_db()
    assert alice.pro_entitlement_active is False
    assert ent.status == UserEntitlement.Status.REVOKED

    # ZERO user data loss across every downgrade / refund / revocation
    assert LibraryItem.objects.filter(id=item.id).exists()
    assert Highlight.objects.filter(id=hl.id).exists()
    assert Note.objects.filter(id=note.id).exists()

    # Authoritative server entitlement check & sync endpoint reflect Free/Revoked
    me = sync_client.get("/entitlements/me", headers=_auth("tok-alice"))
    assert me.status_code == 200
    assert me.json()["pro_entitlement_active"] is False
    assert me.json()["status"] == "revoked"

    synced = sync_client.post("/entitlements/sync", headers=_auth("tok-alice"))
    assert synced.status_code == 200
    assert synced.json()["pro_entitlement_active"] is False


@pytest.mark.django_db
def test_revenuecat_webhook_unknown_user_fails_safely_without_mutating_other_users(
    sync_client, sync_users
):
    bob = sync_users["bob"]
    resp = sync_client.post(
        "/billing/webhooks/revenuecat",
        json=_webhook_body(
            event_id="gd-evt-unknown-user",
            event_type="INITIAL_PURCHASE",
            app_user_id="clerk_nonexistent_user_999",
            ts_ms=1_800_000_200_000,
        ),
        headers=WEBHOOK_AUTH,
    )
    assert resp.status_code == 200
    assert resp.json()["status"] == "ignored_stale"
    bob.refresh_from_db()
    assert bob.pro_entitlement_active is False
    evt = EntitlementEvent.objects.get(event_id="gd-evt-unknown-user")
    assert evt.processed_status == EntitlementEvent.ProcessedStatus.FAILED

@pytest.mark.django_db
@pytest.mark.parametrize("environment", ["SANDBOX", None, "unrecognized"])
def test_unrelated_environment_cannot_grant_revoke_or_consume_pro_receipt(
    sync_client, sync_users, environment
):
    user = sync_users["alice"]
    event = _webhook_body(
        event_id="env-check", event_type="INITIAL_PURCHASE", app_user_id=user.clerk_user_id,
        ts_ms=1_800_000_010_000,
    )
    def deliver():
        return sync_client.post("/billing/webhooks/revenuecat", json=event, headers=WEBHOOK_AUTH).json()

    if environment is None:
        del event["event"]["environment"]
    else:
        event["event"]["environment"] = environment
    assert deliver()["status"] == "ignored_environment"
    assert not UserEntitlement.objects.filter(user=user).exists()
    assert not EntitlementEvent.objects.filter(event_id="env-check").exists()
    event["event"]["environment"] = "PRODUCTION"
    assert deliver()["status"] == "applied"
    event["event"].update(id="other-refund", type="REFUND", environment=environment)
    assert deliver()["status"] == "ignored_environment"
    user.refresh_from_db()
    assert user.pro_entitlement_active

@pytest.mark.django_db
def test_plus_purchase_does_not_write_to_legacy_pro_projection(sync_client, sync_users):
    user = sync_users["alice"]
    event = _webhook_body(
        event_id="plus-only", event_type="INITIAL_PURCHASE", app_user_id=user.clerk_user_id,
        ts_ms=1_800_000_010_000, product_id="app.readerpod.plus.monthly",
    )
    event["event"]["entitlement_ids"] = ["plus"]
    result = sync_client.post("/billing/webhooks/revenuecat", json=event, headers=WEBHOOK_AUTH)
    assert result.json()["status"] == "ignored_entitlement"
    user.refresh_from_db()
    assert not user.pro_entitlement_active

def test_unconfigured_revenuecat_webhook_is_not_authorized(settings, rf):
    from apps.sync.api import _verify_revenuecat_webhook_auth

    settings.REVENUECAT_WEBHOOK_SECRET = ""
    assert not _verify_revenuecat_webhook_auth(rf.post("/", headers=WEBHOOK_AUTH))


@pytest.mark.django_db
def test_verified_subscription_extension_unknown_event_and_no_grace(sync_client, sync_users):
    user = sync_users["alice"]
    now = timezone.now()
    future_ms = int((now + timedelta(days=2)).timestamp() * 1000)
    ext_ms = future_ms + 86_400_000
    old_ms = int((now - timedelta(days=1)).timestamp() * 1000)

    def deliver(kind, index, expires):
        payload = _webhook_body(event_id=f"lifecycle-{index}", event_type=kind,
                                app_user_id=user.clerk_user_id, ts_ms=1_800_000_000_000 + index,
                                expiration_at_ms=expires)
        return sync_client.post("/billing/webhooks/revenuecat", json=payload, headers=WEBHOOK_AUTH).json()["status"]

    assert deliver("INITIAL_PURCHASE", 1, future_ms) == "applied"
    assert deliver("SUBSCRIPTION_EXTENDED", 2, ext_ms) == "applied"
    assert deliver("UNRECOGNIZED_EVENT", 3, None) == "ignored_event_type"
    entitlement = UserEntitlement.objects.get(user=user)
    assert entitlement.tier == UserEntitlement.Tier.PRO
    assert entitlement.last_event_id == "lifecycle-2"
    assert int(entitlement.expires_at.timestamp() * 1000) == ext_ms
    assert deliver("BILLING_ISSUE", 4, old_ms) == "applied"
    entitlement.refresh_from_db()
    assert entitlement.tier == UserEntitlement.Tier.FREE
    assert entitlement.grace_period_expires_at is None


@pytest.mark.django_db
@pytest.mark.parametrize("seed", range(12))
def test_only_latest_production_pro_event_can_change_access_across_replays(sync_client, sync_users, seed):
    import random

    user = sync_users["alice"]
    rng = random.Random(seed)
    events = ["INITIAL_PURCHASE", "RENEWAL", "REFUND", "RENEWAL", "EXPIRATION", "RENEWAL", "SUBSCRIPTION_REVOKED"]
    sequence = list(range(len(events))) + rng.choices(range(len(events)), k=6)
    rng.shuffle(sequence)
    newest = -1
    baseline = 1_800_000_010_000
    seen = set()

    def deliver(body):
        response = sync_client.post("/billing/webhooks/revenuecat", json=body, headers=WEBHOOK_AUTH)
        assert response.status_code == 200, response.content
        return response.json()["status"]

    for index in sequence:
        body = _webhook_body(
            event_id=f"event-{index}", event_type=events[index], app_user_id=user.clerk_user_id,
            ts_ms=baseline + index, expiration_at_ms=int((timezone.now() + timedelta(days=30)).timestamp() * 1000),
        )
        body["event"]["environment"] = "SANDBOX"
        assert deliver(body) == "ignored_environment"
        body["event"]["environment"] = "PRODUCTION"
        if index not in seen:
            body["event"]["entitlement_ids"] = ["plus"]
            assert deliver(body) == "ignored_entitlement"
            assert not EntitlementEvent.objects.filter(event_id=f"event-{index}").exists()
        body["event"]["entitlement_ids"] = ["pro"]
        expected = "ignored_duplicate" if index in seen else "ignored_stale" if index < newest else "applied"
        assert deliver(body) == expected
        seen.add(index)
        newest = max(newest, index)
        user.refresh_from_db()
        assert user.pro_entitlement_active == (events[newest] in {"INITIAL_PURCHASE", "RENEWAL"})
        assert UserEntitlement.objects.get(user=user).last_event_timestamp_ms == baseline + newest
        assert EntitlementEvent.objects.filter(user=user).count() == len(seen)


@pytest.mark.django_db
@pytest.mark.parametrize("paid_days", [None, -1, 2])
@pytest.mark.parametrize("grace_days", [None, -1, 1, 7])
def test_grace_and_paid_periods_survive_delayed_delivery_without_affecting_saved_work(
    sync_client, sync_users, paid_days, grace_days
):
    reader = sync_users["alice"]
    peer = sync_users["bob"]
    item, highlight, note = _seed_user_data(reader)
    initial_peer_state = peer.pro_entitlement_active
    now = timezone.now().replace(microsecond=125_000)

    def deadline(days):
        return None if days is None else int((now + timedelta(days=days)).timestamp() * 1000)

    def submit(kind, number, paid, grace=None, environment="PRODUCTION"):
        payload = _webhook_body(
            event_id=f"period-{number}", event_type=kind, app_user_id=reader.clerk_user_id,
            ts_ms=1_800_000_000_000 + number, expiration_at_ms=deadline(paid),
            grace_period_expiration_at_ms=deadline(grace),
        )
        payload["event"]["environment"] = environment
        response = sync_client.post("/billing/webhooks/revenuecat", json=payload, headers=WEBHOOK_AUTH)
        assert response.status_code == 200
        return response.json()["status"]

    def check_access(enabled, status):
        reader.refresh_from_db()
        peer.refresh_from_db()
        subscription = UserEntitlement.objects.get(user=reader)
        assert reader.pro_entitlement_active is enabled
        assert subscription.status == status
        assert subscription.tier == (UserEntitlement.Tier.PRO if enabled else UserEntitlement.Tier.FREE)
        assert peer.pro_entitlement_active is initial_peer_state
        assert LibraryItem.objects.filter(pk=item.pk, user=reader).exists()
        assert Highlight.objects.get(pk=highlight.pk).quoted_text == highlight.quoted_text
        assert Note.objects.get(pk=note.pk).body == note.body

    assert submit("INITIAL_PURCHASE", 1, 1) == "applied"
    assert submit("BILLING_ISSUE", 3, paid_days, grace_days) == "applied"
    in_grace = grace_days is not None and grace_days > 0
    paid = paid_days is not None and paid_days > 0
    status = UserEntitlement.Status
    if in_grace:
        expected = status.GRACE_PERIOD
    else:
        expected = status.ACTIVE if paid else status.BILLING_RETRY

    def check_billing_issue():
        check_access(in_grace or paid, expected)
        response = sync_client.get("/entitlements/me", headers=_auth("tok-alice"))
        assert response.status_code == 200
        membership = response.json()
        # #609. A paid term and a grace period can end independently or be absent.
        for field, days in (("expires_at", paid_days), ("grace_period_expires_at", grace_days)):
            value = membership[field]
            actual = None if value is None else datetime.fromisoformat(value)
            assert actual == (None if days is None else now + timedelta(days=days)), field

    check_billing_issue()
    assert submit("EXPIRATION", 2, -1) == "ignored_stale"
    check_billing_issue()
    assert submit("BILLING_ISSUE", 3, paid_days, grace_days) == "ignored_duplicate"
    check_billing_issue()
    assert submit("REFUND", 4, -1, environment="SANDBOX") == "ignored_environment"
    check_billing_issue()
    assert submit("RENEWAL", 4, 30) == "applied"
    check_access(True, status.ACTIVE)
    assert UserEntitlement.objects.get(user=reader).grace_period_expires_at is None
    assert submit("SUBSCRIPTION_EXTENDED", 5, 45) == "applied"
    check_access(True, status.ACTIVE)
    assert submit("CANCELLATION", 6, 45) == "applied"
    check_access(True, status.ACTIVE)
    assert submit("EXPIRATION", 7, -1) == "applied"
    check_access(False, status.EXPIRED)
