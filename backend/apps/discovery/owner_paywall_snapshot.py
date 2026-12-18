"""Validated read-side contract for a singleton owner-approved paywall snapshot."""
import re
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from functools import wraps

_DOMAIN = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\Z", re.ASCII)


class OwnerPaywallUnavailable(Exception):
    """The database snapshot isn't commissioned or failed validation."""


@dataclass(frozen=True)
class OwnerPaywallSnapshot:
    revision: int
    domains: frozenset[str]

    def held(self, hostname: str) -> bool:
        host = hostname.strip().lower().removesuffix(".")
        return any(host == d or host.endswith("." + d) for d in self.domains)


def parse_owner_paywall_snapshot(revision: object, domains: object) -> OwnerPaywallSnapshot:
    if type(revision) is not int or not 1 <= revision <= (1 << 53) - 1 or type(domains) is not list:
        raise OwnerPaywallUnavailable("invalid_owner_paywall_snapshot")
    if any(type(d) is not str or len(d) > 253 or not _DOMAIN.fullmatch(d) for d in domains):
        raise OwnerPaywallUnavailable("invalid_owner_paywall_domains")
    if len(domains) != len(set(domains)):
        raise OwnerPaywallUnavailable("duplicate_owner_paywall_domain")
    if sum(len(domain) + 4 for domain in domains) > 64_000:
        raise OwnerPaywallUnavailable("owner_paywall_snapshot_too_large")
    return OwnerPaywallSnapshot(revision, frozenset(domains))


# A separate committed authority in the existing #301 PostgreSQL snapshot
# table. Generic Discover policy intentionally cannot write this reserved key.
OWNER_PAYWALL_CURRENT_KEY = "owner_paywall:current"
OWNER_PAYWALL_POLICY_VERSION = "owner_paywall_approved_v1"
OWNER_PAYWALL_RANKING_ENGINE = "owner_paywall_authority"


def load_current_owner_paywall() -> OwnerPaywallSnapshot:
    from django.db import DatabaseError
    from django.utils import timezone

    from apps.discovery.models import DiscoverRecommendationSnapshot

    try:
        row = DiscoverRecommendationSnapshot.objects.filter(
            snapshot_scope_key=OWNER_PAYWALL_CURRENT_KEY,
            user__isnull=True,
            policy_version=OWNER_PAYWALL_POLICY_VERSION,
            ranking_engine=OWNER_PAYWALL_RANKING_ENGINE,
            is_invalidated=False,
            expires_at__gt=timezone.now(),
        ).values_list("payload_json", flat=True).first()
    except DatabaseError as exc:
        raise OwnerPaywallUnavailable("owner_paywall_snapshot_read_failed") from exc
    if not isinstance(row, dict) or set(row) != {"revision", "domains"}:
        raise OwnerPaywallUnavailable("owner_paywall_snapshot_unavailable")
    return parse_owner_paywall_snapshot(row["revision"], row["domains"])


_operation: ContextVar[list[OwnerPaywallSnapshot | None] | None] = ContextVar("owner_paywall_operation", default=None)


@contextmanager
def owner_paywall_operation():
    if _operation.get() is not None:
        yield
        return
    # Load only if a product operation actually makes an owner-policy decision.
    token = _operation.set([])
    try:
        yield
    finally:
        _operation.reset(token)


def with_owner_paywall_operation(function):
    @wraps(function)
    def run(*args, **kwargs):
        with owner_paywall_operation():
            return function(*args, **kwargs)

    return run


def current_owner_paywall() -> OwnerPaywallSnapshot | None:
    scope = _operation.get()
    if scope:
        return scope[0]
    try:
        snapshot = load_current_owner_paywall()
    except OwnerPaywallUnavailable:
        snapshot = None
    if scope is not None:
        scope.append(snapshot)
    return snapshot


def current_owner_paywall_domains() -> frozenset[str]:
    snapshot = current_owner_paywall()
    return snapshot.domains if snapshot is not None else frozenset()
