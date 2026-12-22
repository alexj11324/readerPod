"""Request-scoped membership from the authenticated ReaderPod gateway."""

from datetime import datetime
from typing import Literal

from django.conf import settings
from django.utils import timezone
from ninja.errors import HttpError
from pydantic import AwareDatetime, BaseModel, ValidationError

from apps.accounts.models import UserProfile

MembershipTier = Literal["free", "plus", "pro", "trial"]


class VerifiedMembership(BaseModel):
    tier: Literal["free", "plus", "pro"]
    status: Literal["active", "grace_period", "expired"]
    product_id: str | None
    expires_at: AwareDatetime | None
    grace_period_expires_at: AwareDatetime | None
    trial_expires_at: AwareDatetime | None = None

    @property
    def is_pro(self) -> bool:
        return self.tier == "pro" and self.status in ("active", "grace_period")


def attach_verified_membership(user: UserProfile, payload: str) -> None:
    """Called only after the gateway's existing secret and exact owner are verified."""
    if not payload:
        return
    try:
        user._verified_membership = VerifiedMembership.model_validate_json(payload)
    except ValidationError:
        # An absent or malformed receipt is unknown, never a confirmed Free account.
        return


def verified_membership(user: UserProfile) -> VerifiedMembership | None:
    return getattr(user, "_verified_membership", None)


def uses_verified_membership() -> bool:
    return settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED


def _is_entitlement_status_active(
    status: str,
    expires_at: datetime | None,
    grace_period_expires_at: datetime | None,
    now: datetime,
) -> bool:
    if status == "active":
        return expires_at is None or expires_at > now
    if status == "grace_period":
        return grace_period_expires_at is None or grace_period_expires_at > now
    return False


def resolve_membership_tier(
    user: UserProfile,
    *,
    now: datetime | None = None,
) -> MembershipTier:
    """Resolve effective membership tier (`free`, `plus`, `pro`, or `trial`) for a user.

    Uses the authenticated Edge gateway `VerifiedMembership` snapshot when attached on the
    request; otherwise falls back to `UserProfile` (`pro_entitlement_active`,
    `trial_expires_at`) and `UserEntitlement`.
    """
    current_time = now or timezone.now()
    membership = verified_membership(user)
    if membership is not None:
        is_paid_active = _is_entitlement_status_active(
            membership.status,
            membership.expires_at,
            membership.grace_period_expires_at,
            current_time,
        )
        if is_paid_active and membership.tier == "pro":
            return "pro"
        if "trial_expires_at" in membership.model_fields_set:
            has_active_trial = (
                membership.trial_expires_at is not None
                and membership.trial_expires_at > current_time
            )
        else:
            has_active_trial = (
                user.trial_expires_at is not None
                and user.trial_expires_at > current_time
            )
        if has_active_trial:
            return "trial"
        if is_paid_active and membership.tier == "plus":
            return "plus"
        return "free"

    from apps.sync.models import UserEntitlement

    ent = (
        UserEntitlement.objects.filter(user_id=user.pk)
        .only("tier", "status", "expires_at", "grace_period_expires_at")
        .first()
    )
    if ent is not None:
        is_ent_active = _is_entitlement_status_active(
            ent.status,
            ent.expires_at,
            ent.grace_period_expires_at,
            current_time,
        )
        if is_ent_active and ent.tier == "pro":
            return "pro"
        if user.trial_expires_at is not None and user.trial_expires_at > current_time:
            return "trial"
        if is_ent_active and ent.tier == "plus":
            return "plus"
        return "free"

    if user.pro_entitlement_active:
        return "pro"
    if user.trial_expires_at is not None and user.trial_expires_at > current_time:
        return "trial"
    return "free"


def has_pro_membership(user: UserProfile) -> bool:
    if not uses_verified_membership():
        # Keep the existing product behavior until the read-only integration is provisioned.
        return bool(user.pro_entitlement_active)
    membership = verified_membership(user)
    if membership is None:
        raise HttpError(503, "Membership could not be verified. Try again shortly.")
    return membership.is_pro
