"""Request-scoped membership from the authenticated ReaderPod gateway."""

from typing import Literal

from django.conf import settings
from ninja.errors import HttpError
from pydantic import AwareDatetime, BaseModel, ValidationError

from apps.accounts.models import UserProfile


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


def has_pro_membership(user: UserProfile) -> bool:
    if not uses_verified_membership():
        # Keep the existing product behavior until the read-only integration is provisioned.
        return bool(user.pro_entitlement_active)
    membership = verified_membership(user)
    if membership is None:
        raise HttpError(503, "Membership could not be verified. Try again shortly.")
    return membership.is_pro
