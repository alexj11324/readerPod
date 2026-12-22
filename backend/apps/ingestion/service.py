import calendar
import os
import re
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from html import unescape as html_unescape
from itertools import batched
from typing import Any, Literal
from urllib.parse import urljoin, urlsplit, urlunsplit
from uuid import NAMESPACE_URL, UUID, uuid4, uuid5

import httpx
from django.conf import settings
from django.db import transaction
from django.db.models import BooleanField, Case, F, Q, Value, When
from django.utils import timezone

from apps.accounts.membership import MembershipTier, resolve_membership_tier
from apps.accounts.models import UserProfile
from apps.extraction.models import ImportJob
from apps.extraction.security import UnsafeURLError, canonicalize_url, detect_source_type
from apps.ingestion.feed_url import (
    canonicalize_feed_url,
    is_rsshub_url,
    parse_rsshub_feed_url,
    resolve_rsshub_site_url,
    rsshub_raw_r2_key,
)
from apps.ingestion.models import FeedSource, FeedSourceArticle, FeedSubscription
from apps.library.api import validate_safe_public_url
from apps.library.import_processing import article_has_stored_content
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.reading import completion_fields
from apps.library.storage import content_store
from apps.sync.models import SyncChangeLog, UserEntitlement

MAX_BACKOFF_MINUTES = 24 * 60
ERROR_STATUS_FAILURE_THRESHOLD = 3
DEFAULT_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)"
MAX_FEED_RESPONSE_BYTES = 4 * 1024 * 1024
MAX_FEED_REDIRECT_HOPS = 5

CLOUD_RSS_POLLER_ORIGIN_DEVICE_ID = "cloud-rss-poller"
WARM_BACKFILL_MAX_ITEMS = 20

FeedRouteKind = Literal["direct", "rsshub"]
FeedCadenceTier = Literal["free", "pro"]

ACTIVE_SUBSCRIPTION_STATUSES: tuple[str, ...] = (
    FeedSubscription.Status.ACTIVE,
    FeedSubscription.Status.ERROR,
)

DEFAULT_FEED_POLL_PRO_DIRECT_MINUTES = 60
DEFAULT_FEED_POLL_PRO_RSSHUB_MINUTES = 120
DEFAULT_FEED_POLL_FREE_DIRECT_MINUTES = 360
DEFAULT_FEED_POLL_FREE_RSSHUB_MINUTES = 720

_CADENCE_CONFIG_SPECS: dict[tuple[FeedCadenceTier, FeedRouteKind], tuple[str, int, int, int]] = {
    ("pro", "direct"): (
        "FEED_POLL_PRO_DIRECT_MINUTES",
        DEFAULT_FEED_POLL_PRO_DIRECT_MINUTES,
        30,
        120,
    ),
    ("pro", "rsshub"): (
        "FEED_POLL_PRO_RSSHUB_MINUTES",
        DEFAULT_FEED_POLL_PRO_RSSHUB_MINUTES,
        60,
        240,
    ),
    ("free", "direct"): (
        "FEED_POLL_FREE_DIRECT_MINUTES",
        DEFAULT_FEED_POLL_FREE_DIRECT_MINUTES,
        360,
        720,
    ),
    ("free", "rsshub"): (
        "FEED_POLL_FREE_RSSHUB_MINUTES",
        DEFAULT_FEED_POLL_FREE_RSSHUB_MINUTES,
        360,
        720,
    ),
}


DEFAULT_FEED_SUBSCRIPTION_LIMIT_FREE = 50
DEFAULT_FEED_SUBSCRIPTION_LIMIT_PLUS = 500
DEFAULT_FEED_SUBSCRIPTION_LIMIT_PRO = 2000

_SUBSCRIPTION_LIMIT_CONFIG_SPECS: dict[MembershipTier, tuple[str, int]] = {
    "free": ("FEED_SUBSCRIPTION_LIMIT_FREE", DEFAULT_FEED_SUBSCRIPTION_LIMIT_FREE),
    "plus": ("FEED_SUBSCRIPTION_LIMIT_PLUS", DEFAULT_FEED_SUBSCRIPTION_LIMIT_PLUS),
    "pro": ("FEED_SUBSCRIPTION_LIMIT_PRO", DEFAULT_FEED_SUBSCRIPTION_LIMIT_PRO),
    "trial": ("FEED_SUBSCRIPTION_LIMIT_PRO", DEFAULT_FEED_SUBSCRIPTION_LIMIT_PRO),
}


class InvalidFeedError(ValueError):
    """Raised when a URL does not return a valid RSS/Atom feed."""


class FeedFetchError(RuntimeError):
    """Raised when fetching an RSS/Atom feed fails over HTTP/network."""

    def __init__(self, message: str, *, error_code: str = "fetch_failed") -> None:
        super().__init__(message)
        self.error_code = error_code


class FeedSubscriptionLimitExceeded(Exception):
    """Raised when creating or reactivating a subscription exceeds the user's tier cap."""

    error_code = "FEED_SUBSCRIPTION_LIMIT_REACHED"

    def __init__(
        self,
        *,
        tier: MembershipTier,
        current_count: int,
        limit: int,
        message: str | None = None,
    ) -> None:
        self.tier = tier
        self.current_count = current_count
        self.limit = limit
        super().__init__(
            message
            or f"RSS subscription limit reached for {tier} tier ({current_count}/{limit})."
        )


@dataclass(frozen=True)
class FetchedFeedResponse:
    status_code: int
    body: str = ""
    etag: str = ""
    last_modified: str = ""


FeedFetcher = Callable[[str, str, str], FetchedFeedResponse]


@dataclass(frozen=True)
class PollResult:
    status: str  # "ok" | "not_modified" | "error"
    entries_created: int = 0
    entries_skipped: int = 0
    new_import_jobs: list[dict[str, str]] | None = None
    error_code: str | None = None
    consecutive_failures: int = 0
    next_poll_at: datetime | None = None


def validate_feed_fetch_url(raw_url: str) -> str:
    """Validate SSRF safety while preserving the origin server's exact redirect path spelling."""
    validate_safe_public_url(raw_url, resolve_dns=True)
    parsed = urlsplit(raw_url)
    if parsed.username is not None or parsed.password is not None:
        raise UnsafeURLError("Feed URL must not embed credentials")
    return urlunsplit((parsed.scheme.lower(), parsed.netloc, parsed.path or "/", parsed.query, ""))


def _configured_rsshub_base_url() -> str:
    raw = getattr(settings, "RSSHUB_BASE_URL", "") or os.environ.get("RSSHUB_BASE_URL", "")
    clean = str(raw or "").strip().rstrip("/")
    if not clean:
        return ""
    parsed = urlsplit(clean)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        return ""
    return clean


def _fetch_rsshub_feed(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
    """Resolve an `rsshub://` feed from R2 staged payload (written by RssIngestionWorkflow) or RSSHUB_BASE_URL."""
    try:
        canonical_url, _namespace, route_path = parse_rsshub_feed_url(url)
    except UnsafeURLError as exc:
        raise FeedFetchError(f"Unsafe rsshub:// feed URL: {exc}", error_code="unsafe_url") from exc

    # 1. Check R2 staged raw XML written by `RssIngestionWorkflow` (container-to-container bridge).
    raw_key = rsshub_raw_r2_key(canonical_url)
    try:
        staged_body = content_store.get_text(raw_key)
    except Exception:
        staged_body = None
    if staged_body and staged_body.strip():
        return FetchedFeedResponse(
            status_code=200,
            body=staged_body,
            etag=etag,
            last_modified=last_modified,
        )

    # 2. Fall back to HTTP `RSSHUB_BASE_URL` when explicitly configured.
    rsshub_base = _configured_rsshub_base_url()
    if not rsshub_base:
        raise FeedFetchError(
            "RSSHub transport is not configured for direct Django fetch.",
            error_code="rsshub_unavailable",
        )

    target_url = f"{rsshub_base}{route_path}"
    headers = {
        "User-Agent": DEFAULT_USER_AGENT,
        "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml",
    }
    if etag:
        headers["If-None-Match"] = etag
    if last_modified:
        headers["If-Modified-Since"] = last_modified

    try:
        with httpx.Client(timeout=15.0, follow_redirects=True) as client:
            with client.stream("GET", target_url, headers=headers) as resp:
                body = ""
                if resp.status_code == 200:
                    chunks: list[bytes] = []
                    total = 0
                    for chunk in resp.iter_bytes(chunk_size=64 * 1024):
                        total += len(chunk)
                        if total > MAX_FEED_RESPONSE_BYTES:
                            raise FeedFetchError(
                                f"Feed response exceeded {MAX_FEED_RESPONSE_BYTES} bytes",
                                error_code="response_too_large",
                            )
                        chunks.append(chunk)
                    encoding = resp.encoding or "utf-8"
                    body = b"".join(chunks).decode(encoding, errors="replace")
                return FetchedFeedResponse(
                    status_code=resp.status_code,
                    body=body,
                    etag=resp.headers.get("ETag", ""),
                    last_modified=resp.headers.get("Last-Modified", ""),
                )
    except httpx.TimeoutException as exc:
        raise FeedFetchError(f"RSSHub request timed out: {canonical_url}", error_code="timeout") from exc
    except httpx.HTTPError as exc:
        raise FeedFetchError(f"RSSHub request failed: {exc}", error_code="network_error") from exc


def default_feed_fetcher(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
    """Fetch an RSS/Atom feed (or `rsshub://` route) with conditional headers, SSRF checks, and a byte cap."""
    if is_rsshub_url(url):
        return _fetch_rsshub_feed(url, etag=etag, last_modified=last_modified)

    headers = {"User-Agent": DEFAULT_USER_AGENT, "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml"}
    if etag:
        headers["If-None-Match"] = etag
    if last_modified:
        headers["If-Modified-Since"] = last_modified

    try:
        current_url = validate_feed_fetch_url(url)
    except UnsafeURLError as exc:
        raise FeedFetchError(f"Unsafe feed URL: {exc}", error_code="unsafe_url") from exc

    try:
        with httpx.Client(timeout=10.0, follow_redirects=False) as client:
            response: httpx.Response | None = None
            for _hop in range(MAX_FEED_REDIRECT_HOPS + 1):
                with client.stream("GET", current_url, headers=headers) as resp:
                    if resp.status_code in {301, 302, 303, 307, 308} and resp.headers.get("location"):
                        try:
                            current_url = validate_feed_fetch_url(
                                urljoin(current_url, resp.headers["location"])
                            )
                        except UnsafeURLError as exc:
                            raise FeedFetchError(
                                f"Unsafe feed redirect: {exc}", error_code="unsafe_redirect"
                            ) from exc
                        continue

                    body = ""
                    if resp.status_code == 200:
                        chunks: list[bytes] = []
                        total = 0
                        for chunk in resp.iter_bytes(chunk_size=64 * 1024):
                            total += len(chunk)
                            if total > MAX_FEED_RESPONSE_BYTES:
                                raise FeedFetchError(
                                    f"Feed response exceeded {MAX_FEED_RESPONSE_BYTES} bytes",
                                    error_code="response_too_large",
                                )
                            chunks.append(chunk)
                        encoding = resp.encoding or "utf-8"
                        body = b"".join(chunks).decode(encoding, errors="replace")
                    response = resp
                    break
            else:
                raise FeedFetchError("Feed redirect limit exceeded", error_code="too_many_redirects")
    except httpx.TimeoutException as exc:
        raise FeedFetchError(f"Feed request timed out: {url}", error_code="timeout") from exc
    except httpx.HTTPError as exc:
        raise FeedFetchError(f"Feed request failed: {exc}", error_code="network_error") from exc

    assert response is not None
    return FetchedFeedResponse(
        status_code=response.status_code,
        body=body,
        etag=response.headers.get("ETag", ""),
        last_modified=response.headers.get("Last-Modified", ""),
    )


def compute_backoff_minutes(poll_interval_minutes: int, consecutive_failures: int) -> int:
    """Exponential backoff capped at MAX_BACKOFF_MINUTES (24h)."""
    base = max(1, poll_interval_minutes)
    exponent = max(1, consecutive_failures)
    return min(base * (2**exponent), MAX_BACKOFF_MINUTES)


def resolve_feed_route_kind(feed_url: str | None) -> FeedRouteKind:
    """Classify a feed URL as 'rsshub' (`rsshub://`) or 'direct' (`http(s)://`)."""
    return "rsshub" if is_rsshub_url(feed_url) else "direct"


def get_feed_subscription_limit(tier: MembershipTier) -> int:
    """Resolve runtime-configurable RSS subscription cap for a membership tier."""
    env_key, default_val = _SUBSCRIPTION_LIMIT_CONFIG_SPECS[tier]
    raw_env = os.environ.get(env_key)
    if raw_env is not None and raw_env.strip() != "":
        raw: Any = raw_env
    else:
        raw = getattr(settings, env_key, None)

    if raw is None or (isinstance(raw, str) and not raw.strip()):
        return default_val
    try:
        value = int(str(raw).strip())
    except (TypeError, ValueError):
        return default_val
    return value if value > 0 else default_val


def get_user_feed_subscription_limit(
    user: UserProfile,
    *,
    now: datetime | None = None,
) -> tuple[MembershipTier, int]:
    """Return `(effective_tier, subscription_limit)` for a user."""
    tier = resolve_membership_tier(user, now=now)
    return tier, get_feed_subscription_limit(tier)


def _assert_subscription_cap_allows_addition(
    user: UserProfile,
    *,
    now: datetime,
) -> None:
    """Fail closed with `FeedSubscriptionLimitExceeded` if user is at/above their active cap."""
    tier, limit = get_user_feed_subscription_limit(user, now=now)
    current_count = FeedSubscription.objects.filter(
        user=user,
        status__in=ACTIVE_SUBSCRIPTION_STATUSES,
    ).count()
    if current_count >= limit:
        raise FeedSubscriptionLimitExceeded(
            tier=tier,
            current_count=current_count,
            limit=limit,
        )


def get_poll_interval_minutes(
    effective_tier: FeedCadenceTier,
    route_kind: FeedRouteKind,
) -> int:
    """Resolve runtime-configurable tiered polling cadence in minutes with safe bounds."""
    env_key, default_val, min_val, max_val = _CADENCE_CONFIG_SPECS[(effective_tier, route_kind)]
    raw_env = os.environ.get(env_key)
    if raw_env is not None and raw_env.strip() != "":
        raw: Any = raw_env
    else:
        raw = getattr(settings, env_key, None)

    if raw is None or (isinstance(raw, str) and not raw.strip()):
        value = default_val
    else:
        try:
            value = int(str(raw).strip())
        except (TypeError, ValueError):
            value = default_val
    return max(min_val, min(max_val, value))


def active_pro_subscription_q(now: datetime | None = None) -> Q:
    """Q filter on FeedSubscription rows whose subscriber holds active Pro/Plus/Trial entitlement."""
    current_time = now or timezone.now()
    paid_tier = Q(user__entitlement__tier__in=("pro", "plus"))
    active_unexpired = Q(user__entitlement__status=UserEntitlement.Status.ACTIVE) & (
        Q(user__entitlement__expires_at__isnull=True)
        | Q(user__entitlement__expires_at__gt=current_time)
    )
    grace_unexpired = Q(user__entitlement__status=UserEntitlement.Status.GRACE_PERIOD) & (
        Q(user__entitlement__grace_period_expires_at__isnull=True)
        | Q(user__entitlement__grace_period_expires_at__gt=current_time)
    )
    active_trial = Q(user__trial_expires_at__gt=current_time)
    return (
        Q(user__pro_entitlement_active=True)
        | active_trial
        | (paid_tier & (active_unexpired | grace_unexpired))
    )


def _user_has_active_pro_entitlement(user: UserProfile, *, now: datetime) -> bool:
    """In-memory equivalent of `active_pro_subscription_q` for pre-fetched UserProfile rows."""
    if user.pro_entitlement_active:
        return True
    if user.trial_expires_at is not None and user.trial_expires_at > now:
        return True
    try:
        ent = user.entitlement
    except UserEntitlement.DoesNotExist:
        return False
    if ent.tier not in ("pro", "plus"):
        return False
    if ent.status == UserEntitlement.Status.ACTIVE:
        return ent.expires_at is None or ent.expires_at > now
    if ent.status == UserEntitlement.Status.GRACE_PERIOD:
        return ent.grace_period_expires_at is None or ent.grace_period_expires_at > now
    return False


def resolve_feed_cadence(
    feed: FeedSource,
    *,
    now: datetime | None = None,
) -> tuple[FeedCadenceTier, FeedRouteKind, int]:
    """Resolve `(effective_tier, route_kind, poll_interval_minutes)` for one FeedSource."""
    current_time = now or timezone.now()
    route_kind = resolve_feed_route_kind(feed.canonical_feed_url)
    has_pro = (
        FeedSubscription.objects.filter(
            feed_id=feed.pk,
            status__in=ACTIVE_SUBSCRIPTION_STATUSES,
        )
        .filter(active_pro_subscription_q(current_time))
        .exists()
    )
    effective_tier: FeedCadenceTier = "pro" if has_pro else "free"
    interval = get_poll_interval_minutes(effective_tier, route_kind)
    return effective_tier, route_kind, interval


def resolve_feed_cadences_by_id(
    feeds: list[FeedSource],
    *,
    now: datetime | None = None,
) -> dict[UUID, tuple[FeedCadenceTier, FeedRouteKind, int]]:
    """Batch-resolve `(effective_tier, route_kind, poll_interval_minutes)` in one SQL query."""
    if not feeds:
        return {}
    current_time = now or timezone.now()
    feed_ids = list(dict.fromkeys(feed.pk for feed in feeds))
    pro_feed_ids = set(
        FeedSubscription.objects.filter(
            feed_id__in=feed_ids,
            status__in=ACTIVE_SUBSCRIPTION_STATUSES,
        )
        .filter(active_pro_subscription_q(current_time))
        .values_list("feed_id", flat=True)
        .distinct()
    )
    resolved: dict[UUID, tuple[FeedCadenceTier, FeedRouteKind, int]] = {}
    for feed in feeds:
        route_kind = resolve_feed_route_kind(feed.canonical_feed_url)
        tier: FeedCadenceTier = "pro" if feed.pk in pro_feed_ids else "free"
        interval = get_poll_interval_minutes(tier, route_kind)
        resolved[feed.pk] = (tier, route_kind, interval)
    return resolved


def _compute_reconciled_next_poll_at(
    feed: FeedSource,
    *,
    old_interval: int,
    new_interval: int,
    now: datetime,
) -> datetime | None:
    """Adjust next_poll_at on cadence promotion/demotion without breaking failure backoff."""
    if feed.consecutive_failures > 0:
        return feed.next_poll_at

    max_allowed = now + timedelta(minutes=new_interval)
    if new_interval < old_interval:
        # Promotion (e.g. Free -> Pro): pull next_poll_at forward immediately if overdue or > new interval.
        if feed.last_polled_at is not None:
            target = min(max_allowed, max(now, feed.last_polled_at + timedelta(minutes=new_interval)))
        else:
            target = max_allowed
        if feed.next_poll_at is not None and feed.next_poll_at > target:
            return target
        return feed.next_poll_at

    if new_interval > old_interval:
        # Demotion (e.g. Pro -> Free): relax future polls to Free cadence without delaying never-polled feeds.
        if feed.last_polled_at is not None:
            relaxed = feed.last_polled_at + timedelta(minutes=new_interval)
            if relaxed > now and (feed.next_poll_at is None or feed.next_poll_at < relaxed):
                return relaxed
            return feed.next_poll_at
        if feed.next_poll_at is not None and feed.next_poll_at > now:
            return max(feed.next_poll_at, max_allowed)
        return feed.next_poll_at

    # Unchanged interval: still cap any stale over-long next_poll_at on healthy feeds.
    if feed.next_poll_at is not None and feed.next_poll_at > max_allowed:
        return max_allowed
    return feed.next_poll_at


def reconcile_feed_cadences_for_feeds(
    feed_ids: list[UUID],
    *,
    now: datetime | None = None,
    pro_user_overrides: dict[UUID, bool] | None = None,
) -> int:
    """Recompute poll_interval_minutes and next_poll_at for affected FeedSources in bulk.

    Deactivates orphaned feeds (0 active/error subscribers) by clearing next_poll_at and
    resetting poll_interval_minutes to Free cadence so they are excluded from due scheduling.
    """
    unique_ids = list(dict.fromkeys(feed_ids))
    if not unique_ids:
        return 0
    current_time = now or timezone.now()

    with transaction.atomic():
        feeds = list(
            FeedSource.objects.select_for_update()
            .filter(id__in=unique_ids)
            .order_by("id")
        )
        if not feeds:
            return 0

        locked_ids = [feed.pk for feed in feeds]
        active_subs_qs = FeedSubscription.objects.filter(
            feed_id__in=locked_ids,
            status__in=ACTIVE_SUBSCRIPTION_STATUSES,
        )
        active_feed_ids = set(active_subs_qs.values_list("feed_id", flat=True).distinct())

        pro_feed_ids: set[UUID] = set()
        if active_feed_ids:
            override_map = pro_user_overrides or {}
            forced_pro_users = [uid for uid, is_pro in override_map.items() if is_pro]
            forced_free_users = [uid for uid, is_pro in override_map.items() if not is_pro]

            db_pro_qs = active_subs_qs.filter(feed_id__in=active_feed_ids).filter(
                active_pro_subscription_q(current_time)
            )
            if forced_free_users:
                db_pro_qs = db_pro_qs.exclude(user_id__in=forced_free_users)
            pro_feed_ids.update(db_pro_qs.values_list("feed_id", flat=True).distinct())

            if forced_pro_users:
                pro_feed_ids.update(
                    active_subs_qs.filter(
                        feed_id__in=active_feed_ids,
                        user_id__in=forced_pro_users,
                    )
                    .values_list("feed_id", flat=True)
                    .distinct()
                )

        feeds_to_update: list[FeedSource] = []
        for feed in feeds:
            route_kind = resolve_feed_route_kind(feed.canonical_feed_url)
            if feed.pk not in active_feed_ids:
                # Orphan deactivation: 0 active/error subscribers.
                orphan_interval = get_poll_interval_minutes("free", route_kind)
                if (
                    feed.route_kind != route_kind
                    or feed.effective_tier != FeedSource.EffectiveTier.FREE
                    or feed.poll_interval_minutes != orphan_interval
                    or feed.next_poll_at is not None
                ):
                    feed.route_kind = route_kind
                    feed.effective_tier = FeedSource.EffectiveTier.FREE
                    feed.poll_interval_minutes = orphan_interval
                    feed.next_poll_at = None
                    feeds_to_update.append(feed)
                continue

            effective_tier: FeedCadenceTier = "pro" if feed.pk in pro_feed_ids else "free"
            new_interval = get_poll_interval_minutes(effective_tier, route_kind)
            new_next_poll_at = _compute_reconciled_next_poll_at(
                feed,
                old_interval=feed.poll_interval_minutes,
                new_interval=new_interval,
                now=current_time,
            )
            if (
                feed.route_kind != route_kind
                or feed.effective_tier != effective_tier
                or feed.poll_interval_minutes != new_interval
                or feed.next_poll_at != new_next_poll_at
            ):
                feed.route_kind = route_kind
                feed.effective_tier = effective_tier
                feed.poll_interval_minutes = new_interval
                feed.next_poll_at = new_next_poll_at
                feeds_to_update.append(feed)

        if feeds_to_update:
            FeedSource.objects.bulk_update(
                feeds_to_update,
                ["route_kind", "effective_tier", "poll_interval_minutes", "next_poll_at"],
                batch_size=_INGEST_BULK_BATCH_SIZE,
            )
        return len(feeds_to_update)


def reconcile_feed_cadences_for_user(
    user: UserProfile,
    *,
    now: datetime | None = None,
    effective_user_pro: bool | None = None,
) -> int:
    """Reconcile shared polling cadences for every FeedSource subscribed by `user`."""
    feed_ids = list(
        FeedSubscription.objects.filter(
            user=user,
            status__in=ACTIVE_SUBSCRIPTION_STATUSES,
        )
        .values_list("feed_id", flat=True)
        .distinct()
    )
    if not feed_ids:
        return 0
    overrides = {user.pk: effective_user_pro} if effective_user_pro is not None else None
    return reconcile_feed_cadences_for_feeds(feed_ids, now=now, pro_user_overrides=overrides)


def _parse_entry_published(entry: Any) -> datetime | None:
    struct_time = entry.get("published_parsed") or entry.get("updated_parsed")
    if not struct_time:
        return None
    try:
        ts = calendar.timegm(struct_time)
        return datetime.fromtimestamp(ts, tz=UTC)
    except (OverflowError, TypeError, ValueError):
        return None


def _extract_entry_authors(entry: Any) -> list[dict[str, str]]:
    authors: list[dict[str, str]] = []
    if entry.get("authors"):
        for a in entry.get("authors", []):
            name = (a.get("name") or "").strip() if isinstance(a, dict) else str(a).strip()
            if name:
                authors.append({"name": name})
    elif entry.get("author"):
        name = str(entry.get("author")).strip()
        if name:
            authors.append({"name": name})
    return authors


_UNSAFE_XML_DECL_RE = re.compile(r"<!DOCTYPE\b[\s\S]*?(?:\]\s*>|>)|<!ENTITY\b[^>]*>", re.IGNORECASE)
_HTML_TAG_RE = re.compile(r"<script[\s\S]*?</script>|<style[\s\S]*?</style>|<[^>]+>", re.IGNORECASE)
_RAW_URL_RE = re.compile(r"https?://\S+", re.IGNORECASE)
_CJK_CHAR_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]")


def strip_unsafe_xml_declarations(raw_body: str) -> str:
    """Remove DOCTYPE/ENTITY declarations before XML parsing (Content G security contract)."""
    return _UNSAFE_XML_DECL_RE.sub("", raw_body or "")


_TRUNCATION_TEXT_SUFFIX_RE = re.compile(
    r"(?:\.\.\.|…|\[\.\.\.\]|\[…\]|\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*)\s*$",
    re.IGNORECASE,
)
_TRUNCATION_LINK_HTML_RE = re.compile(
    r"<a\b[^>]*>\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*\s*</a>\s*(?:</(?:p|div|span)>\s*)*$",
    re.IGNORECASE,
)


def has_truncation_signal(raw_html: str, plain_text: str) -> bool:
    """Detect explicit summary truncation markers (ellipsis, 查看全文, Read more)."""
    trimmed = (plain_text or "").strip()
    if not trimmed:
        return False
    if _TRUNCATION_TEXT_SUFFIX_RE.search(trimmed):
        return True
    if raw_html and _TRUNCATION_LINK_HTML_RE.search(raw_html.strip()):
        return True
    return False


def classify_body_completeness(
    content_html: str,
    content_text: str,
    summary_text: str,
) -> tuple[bool, str]:
    """
    Parity with Edge `feed-parser.ts`: classify feed entry body completeness as
    'full' | 'partial' | 'summary_only' | 'empty'. Never marks truncated content:encoded
    or summary-only RSS items as full.
    """
    c_text = (content_text or "").strip()
    s_text = (summary_text or "").strip()
    if c_text and has_truncation_signal(content_html, c_text):
        return False, ("partial" if len(c_text) >= 240 else "summary_only")
    if len(c_text) >= 120 and len(c_text) >= len(s_text):
        return True, "full"
    if c_text and not s_text:
        return False, ("partial" if len(c_text) >= 60 else "summary_only")
    if s_text:
        return False, "summary_only"
    return False, "empty"


_RICH_DESCRIPTION_BLOCK_TAG_RE = re.compile(
    r"<(?:p|img|h[1-6]|figure|blockquote|ul|ol|pre)\b",
    re.IGNORECASE,
)


def should_promote_rss_description(summary_html: str, summary_text: str) -> bool:
    """Promote rich non-truncated RSS 2.0 `<description>` HTML (e.g. RSSHub) to `content_html`."""
    if not summary_html:
        return False
    trimmed = (summary_text or "").strip()
    if not trimmed:
        return False
    if has_truncation_signal(summary_html, trimmed):
        return False
    if len(trimmed) >= 240:
        return True
    if len(trimmed) >= 120 and len(_RICH_DESCRIPTION_BLOCK_TAG_RE.findall(summary_html)) >= 2:
        return True
    return False


def extract_visible_entry_text(entry: Any) -> tuple[str, bool, str]:
    """
    Prefer `content:encoded` / Atom `<content>` over `<summary>` when richer, and promote
    non-truncated full-HTML RSS 2.0 `<description>` bodies (such as RSSHub `sspai/index`)
    when `<content:encoded>` is absent. Strip HTML markup and raw URLs so word_count
    reflects visible body prose (Content G — Issue #38).
    Returns `(plain_text, has_full_content, content_html)`.
    """
    content_html = ""
    raw_content = entry.get("content")
    if isinstance(raw_content, list):
        for part in raw_content:
            if isinstance(part, dict) and part.get("value"):
                candidate = str(part.get("value") or "").strip()
                if len(candidate) > len(content_html):
                    content_html = candidate
    summary_html = str(entry.get("summary") or entry.get("description") or "").strip()

    def _clean(html_or_text: str) -> str:
        text = html_unescape(_HTML_TAG_RE.sub(" ", html_or_text))
        return " ".join(text.split()).strip()

    content_text = _clean(content_html) if content_html else ""
    summary_text = _clean(summary_html) if summary_html else ""
    if not content_html and should_promote_rss_description(summary_html, summary_text):
        content_html = summary_html
        content_text = summary_text
    has_full, _completeness = classify_body_completeness(content_html, content_text, summary_text)
    primary = content_text if len(content_text) >= len(summary_text) else summary_text
    return primary, has_full, content_html


def count_visible_prose_words(text: str) -> int:
    """Count visible prose words excluding raw URL strings (parity with Edge feed/newsletter parser)."""
    if not text:
        return 0
    without_urls = _RAW_URL_RE.sub(" ", text)
    cjk_count = len(_CJK_CHAR_RE.findall(without_urls))
    non_cjk = _CJK_CHAR_RE.sub(" ", without_urls)
    latin_words = sum(1 for tok in non_cjk.split() if any(ch.isalnum() for ch in tok))
    return latin_words + (cjk_count + 1) // 2


def _stored_import_status_from_fields(
    *,
    has_stored_content: bool,
    access_state: str,
) -> str | None:
    if not has_stored_content:
        return None
    if access_state in {
        CanonicalArticle.AccessState.PUBLIC_FULL,
        CanonicalArticle.AccessState.AUTHORIZED_FULL,
    }:
        return LibraryItem.ImportStatus.READY
    if access_state in {
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    }:
        return LibraryItem.ImportStatus.FALLBACK
    if access_state in {
        CanonicalArticle.AccessState.FETCH_FAILED,
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
    }:
        return LibraryItem.ImportStatus.FAILED
    return None


def _stored_article_import_status(article: CanonicalArticle) -> str | None:
    """Map already-extracted canonical content to the equivalent terminal per-user import state."""
    return _stored_import_status_from_fields(
        has_stored_content=article_has_stored_content(article),
        access_state=article.access_state,
    )


@dataclass(frozen=True)
class _PreparedFeedEntry:
    canonical_url: str
    url_hash: str
    source_domain: str
    title: str
    authors: list[dict[str, str]]
    published_at: datetime | None
    source_type: str
    word_count: int


@dataclass(frozen=True)
class _PublicArticleRef:
    id: UUID
    stored_import_status: str | None


_INGEST_BULK_BATCH_SIZE = 200


def _bulk_create_count_inserted(
    model: type[Any],
    objs: list[Any],
    *,
    batch_size: int = _INGEST_BULK_BATCH_SIZE,
) -> int:
    """Run `bulk_create(..., ignore_conflicts=True)` and return exact inserted rowcount, or -1 if unknown."""
    if not objs:
        return 0
    inserted = 0
    matched_statements = 0
    unknown_rowcount = False
    conn = transaction.get_connection()

    def _count_rows(
        execute: Callable[..., Any],
        sql: str,
        params: Any,
        many: bool,
        context: dict[str, Any],
    ) -> Any:
        nonlocal inserted, matched_statements, unknown_rowcount
        result = execute(sql, params, many, context)
        upper_sql = sql.upper()
        if "ON CONFLICT" in upper_sql or "OR IGNORE" in upper_sql:
            matched_statements += 1
            rc = getattr(context.get("cursor"), "rowcount", None)
            if isinstance(rc, int) and rc >= 0:
                inserted += rc
            else:
                unknown_rowcount = True
        return result

    with conn.execute_wrapper(_count_rows):
        model.objects.bulk_create(
            objs,
            ignore_conflicts=True,
            batch_size=batch_size,
        )
    if unknown_rowcount or matched_statements == 0:
        return -1
    return inserted


def _fetch_public_article_refs(url_hashes: list[str]) -> dict[str, _PublicArticleRef]:
    """Fetch public CanonicalArticle IDs and stored-content status without transferring content_json."""
    if not url_hashes:
        return {}
    has_json_expr = Case(
        When(
            Q(content_json__isnull=False)
            & ~Q(content_json={})
            & ~Q(content_json=[])
            & ~Q(content_json=""),
            then=Value(True),
        ),
        default=Value(False),
        output_field=BooleanField(),
    )
    refs: dict[str, _PublicArticleRef] = {}
    rows = (
        CanonicalArticle.objects.filter(
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            url_hash__in=url_hashes,
        )
        .annotate(_has_content_json=has_json_expr)
        .values_list(
            "id",
            "url_hash",
            "access_state",
            "r2_markdown_key",
            "r2_content_key",
            "_has_content_json",
        )
    )
    for article_id, url_hash, access_state, r2_md_key, r2_content_key, has_json in rows:
        has_stored = bool(r2_md_key or r2_content_key or has_json)
        refs[url_hash] = _PublicArticleRef(
            id=article_id,
            stored_import_status=_stored_import_status_from_fields(
                has_stored_content=has_stored,
                access_state=access_state,
            ),
        )
    return refs


def _serialize_rss_library_item_sync(
    item: LibraryItem,
    *,
    source_feed_id: UUID | None = None,
) -> dict[str, Any]:
    """Serialize a public-article RSS LibraryItem for SyncChangeLog without touching item.article."""
    saved_via = (
        LibraryItem.SavedVia.SHARE_EXTENSION
        if item.saved_via == "browser_extension"
        else item.saved_via
    )
    payload: dict[str, Any] = {
        "id": str(item.id),
        "article_id": str(item.article_id),
        "state": item.state,
        "queue_order": item.queue_order,
        "is_pinned": item.is_pinned,
        "is_favorite": item.is_favorite,
        "tags": list(item.tags or []),
        "note": item.note or "",
        "progress_locator_id": item.progress_locator_id,
        "progress_ratio": item.progress_ratio,
        **completion_fields(item),
        "saved_via": saved_via,
        "import_status": item.import_status,
        "saved_at": item.saved_at.isoformat() if item.saved_at else None,
        "archived_at": item.archived_at.isoformat() if item.archived_at else None,
    }
    if source_feed_id is not None:
        payload["source_feed_id"] = str(source_feed_id)
    return payload


def _rss_ingest_mutation_id(user_id: UUID, library_item_id: UUID) -> UUID:
    return uuid5(NAMESPACE_URL, f"readerpod:rss_ingest:{user_id}:{library_item_id}")


def _ingest_parsed_entries(
    feed: FeedSource,
    parsed: Any,
    subscriptions: list[FeedSubscription],
    *,
    import_jobs_out: list[dict[str, str]] | None = None,
) -> tuple[int, int]:
    entries_created = 0
    entries_skipped = 0

    feed_meta = getattr(parsed, "feed", {}) or {}
    feed_base = (
        feed_meta.get("link")
        or feed.site_url
        or (
            resolve_rsshub_site_url(feed.canonical_feed_url)
            if is_rsshub_url(feed.canonical_feed_url)
            else feed.canonical_feed_url
        )
        or ""
    ).strip()

    prepared_entries: list[_PreparedFeedEntry] = []
    for entry in getattr(parsed, "entries", []):
        raw_link = (entry.get("link") or "").strip()
        if not raw_link:
            guid = (entry.get("id") or "").strip()
            if guid.startswith(("http://", "https://")):
                raw_link = guid
        if not raw_link:
            continue
        if feed_base and not raw_link.startswith(("http://", "https://")):
            raw_link = urljoin(feed_base, raw_link)
        try:
            safe_link = validate_safe_public_url(raw_link, resolve_dns=False)
            canonical_url, url_hash = canonicalize_url(safe_link)
        except UnsafeURLError:
            continue

        title = html_unescape(_HTML_TAG_RE.sub(" ", str(entry.get("title") or canonical_url))).strip()
        title = " ".join(title.split()) or canonical_url
        visible_text, _has_full_content, _content_html = extract_visible_entry_text(entry)
        word_count = count_visible_prose_words(visible_text)
        published_at = _parse_entry_published(entry)
        authors = _extract_entry_authors(entry)
        source_type = detect_source_type(canonical_url)

        prepared_entries.append(
            _PreparedFeedEntry(
                canonical_url=canonical_url,
                url_hash=url_hash,
                source_domain=urlsplit(canonical_url).hostname or "",
                title=title,
                authors=authors,
                published_at=published_at,
                source_type=source_type,
                word_count=word_count,
            )
        )

    if not prepared_entries:
        return 0, 0

    # 1. Bulk pre-fetch & bulk-create public CanonicalArticles by url_hash.
    unique_entries_by_hash: dict[str, _PreparedFeedEntry] = {}
    for entry in prepared_entries:
        unique_entries_by_hash.setdefault(entry.url_hash, entry)

    all_hashes = list(unique_entries_by_hash.keys())
    articles_by_hash = _fetch_public_article_refs(all_hashes)

    missing_hashes = [h for h in all_hashes if h not in articles_by_hash]
    if missing_hashes:
        new_articles = [
            CanonicalArticle(
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                url_hash=entry.url_hash,
                source_type=entry.source_type,
                canonical_url=entry.canonical_url,
                owner_user=None,
                source_domain=entry.source_domain,
                title=entry.title,
                authors=entry.authors,
                published_at=entry.published_at,
                detected_language="en",
                access_state=CanonicalArticle.AccessState.METADATA_ONLY,
                word_count=entry.word_count,
            )
            for h in missing_hashes
            for entry in (unique_entries_by_hash[h],)
        ]
        inserted_articles = _bulk_create_count_inserted(
            CanonicalArticle,
            new_articles,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )
        if inserted_articles == len(new_articles):
            for article in new_articles:
                articles_by_hash[article.url_hash] = _PublicArticleRef(
                    id=article.id,
                    stored_import_status=None,
                )
        else:
            articles_by_hash.update(_fetch_public_article_refs(missing_hashes))

    # 1b. Bulk-record strong `(feed, article)` attribution links for warm backfill & feed detail.
    feed_article_links: list[FeedSourceArticle] = []
    for url_hash, entry in unique_entries_by_hash.items():
        article_ref = articles_by_hash.get(url_hash)
        if article_ref is None:
            continue
        feed_article_links.append(
            FeedSourceArticle(
                feed_id=feed.pk,
                article_id=article_ref.id,
                published_at=entry.published_at,
            )
        )
    if feed_article_links:
        FeedSourceArticle.objects.bulk_create(
            feed_article_links,
            ignore_conflicts=True,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )

    if not subscriptions:
        return 0, 0

    # 2. Bulk pre-fetch, create, and status-sync LibraryItems across all subscribers.
    sub_user_ids = list(dict.fromkeys(sub.user_id for sub in subscriptions))
    article_ids = list({ref.id for ref in articles_by_hash.values()})

    existing_items: dict[tuple[UUID, UUID], LibraryItem] = {
        (item.user_id, item.article_id): item
        for item in LibraryItem.objects.filter(
            user_id__in=sub_user_ids,
            article_id__in=article_ids,
        ).only(
            "id",
            "user_id",
            "article_id",
            "state",
            "queue_order",
            "is_pinned",
            "is_favorite",
            "tags",
            "note",
            "progress_locator_id",
            "progress_ratio",
            "read_completed",
            "read_revision",
            "progress_observed_at",
            "saved_via",
            "import_status",
            "saved_at",
            "archived_at",
        )
    }

    seen_item_keys: set[tuple[UUID, UUID]] = set(existing_items.keys())
    items_to_create: list[LibraryItem] = []
    items_to_update_by_id: dict[UUID, LibraryItem] = {}

    for entry in prepared_entries:
        article_ref = articles_by_hash.get(entry.url_hash)
        if article_ref is None:
            continue
        stored_import_status = article_ref.stored_import_status
        for sub in subscriptions:
            pair_key = (sub.user_id, article_ref.id)
            if pair_key not in seen_item_keys:
                seen_item_keys.add(pair_key)
                items_to_create.append(
                    LibraryItem(
                        user_id=sub.user_id,
                        article_id=article_ref.id,
                        state=LibraryItem.State.INBOX,
                        saved_via=LibraryItem.SavedVia.RSS,
                        import_status=stored_import_status or LibraryItem.ImportStatus.QUEUED,
                    )
                )
                entries_created += 1
            else:
                entries_skipped += 1
                existing_item = existing_items.get(pair_key)
                if (
                    existing_item is not None
                    and stored_import_status is not None
                    and existing_item.import_status != stored_import_status
                ):
                    existing_item.import_status = stored_import_status
                    items_to_update_by_id[existing_item.id] = existing_item

    inserted_ids: set[UUID] = set()
    if items_to_create:
        inserted_items = _bulk_create_count_inserted(
            LibraryItem,
            items_to_create,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )
        if inserted_items == len(items_to_create):
            inserted_ids = {item.id for item in items_to_create}
        else:
            created_ids = [item.id for item in items_to_create]
            for id_chunk in batched(created_ids, _INGEST_BULK_BATCH_SIZE):
                inserted_ids.update(
                    LibraryItem.objects.filter(id__in=list(id_chunk)).values_list("id", flat=True)
                )
            conflict_skips = len(items_to_create) - len(inserted_ids)
            if conflict_skips > 0:
                entries_created -= conflict_skips
                entries_skipped += conflict_skips
    if items_to_update_by_id:
        LibraryItem.objects.bulk_update(
            list(items_to_update_by_id.values()),
            ["import_status"],
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )

    # 2b. Emit bulk SyncChangeLog upserts for newly created/updated subscriber LibraryItems
    # so `/v1/sync/pull` converges incrementally with zero external I/O inside the atomic tx.
    # Only emit creation logs for PKs actually persisted (never phantom UUIDs skipped by
    # ignore_conflicts=True on concurrent insert). Use uuid4() for status transitions so
    # repeat state transitions (e.g. ready -> fallback -> ready) are never dropped.
    change_logs: list[SyncChangeLog] = []
    for item in items_to_create:
        if item.id not in inserted_ids:
            continue
        change_logs.append(
            SyncChangeLog(
                user_id=item.user_id,
                entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
                entity_id=item.id,
                operation=SyncChangeLog.Operation.UPSERT,
                entity_version=1,
                payload_json=_serialize_rss_library_item_sync(item, source_feed_id=feed.pk),
                origin_device_id=CLOUD_RSS_POLLER_ORIGIN_DEVICE_ID,
                mutation_id=_rss_ingest_mutation_id(item.user_id, item.id),
            )
        )
    for item in items_to_update_by_id.values():
        change_logs.append(
            SyncChangeLog(
                user_id=item.user_id,
                entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
                entity_id=item.id,
                operation=SyncChangeLog.Operation.UPSERT,
                entity_version=1,
                payload_json=_serialize_rss_library_item_sync(item, source_feed_id=feed.pk),
                origin_device_id=CLOUD_RSS_POLLER_ORIGIN_DEVICE_ID,
                mutation_id=uuid4(),
            )
        )
    if change_logs:
        SyncChangeLog.objects.bulk_create(
            change_logs,
            ignore_conflicts=True,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )

    # 3. Bulk pre-fetch & bulk-create ImportJobs when requested for unextracted entries.
    if import_jobs_out is not None:
        active_statuses = {
            ImportJob.Status.QUEUED,
            ImportJob.Status.FETCHING,
            ImportJob.Status.PARSING,
        }
        job_specs: dict[tuple[UUID, str], tuple[str, str]] = {}
        needed_idem_keys: set[str] = set()
        for entry in prepared_entries:
            article_ref = articles_by_hash.get(entry.url_hash)
            if article_ref is None or article_ref.stored_import_status is not None:
                continue
            idempotency_key = f"rss:{feed.id}:{entry.url_hash}"[:128]
            needed_idem_keys.add(idempotency_key)
            for sub in subscriptions:
                job_specs.setdefault(
                    (sub.user_id, idempotency_key),
                    (entry.canonical_url, entry.source_type),
                )

        if job_specs:
            existing_jobs: dict[tuple[UUID, str], tuple[UUID, str]] = {
                (user_id, idem_key): (job_id, status)
                for job_id, user_id, idem_key, status in ImportJob.objects.filter(
                    user_id__in=sub_user_ids,
                    idempotency_key__in=list(needed_idem_keys),
                ).values_list("id", "user_id", "idempotency_key", "status")
            }

            missing_job_pairs = [pair for pair in job_specs if pair not in existing_jobs]
            if missing_job_pairs:
                new_jobs = [
                    ImportJob(
                        user_id=user_id,
                        idempotency_key=idem_key,
                        submitted_url=job_specs[(user_id, idem_key)][0],
                        source_type=job_specs[(user_id, idem_key)][1],
                        status=ImportJob.Status.QUEUED,
                    )
                    for user_id, idem_key in missing_job_pairs
                ]
                inserted_jobs = _bulk_create_count_inserted(
                    ImportJob,
                    new_jobs,
                    batch_size=_INGEST_BULK_BATCH_SIZE,
                )
                if inserted_jobs == len(new_jobs):
                    for job in new_jobs:
                        existing_jobs[(job.user_id, job.idempotency_key)] = (job.id, job.status)
                else:
                    missing_idem_keys = list({idem_key for _, idem_key in missing_job_pairs})
                    for job_id, user_id, idem_key, status in ImportJob.objects.filter(
                        user_id__in=sub_user_ids,
                        idempotency_key__in=missing_idem_keys,
                    ).values_list("id", "user_id", "idempotency_key", "status"):
                        existing_jobs[(user_id, idem_key)] = (job_id, status)

            listed_job_ids = {existing["job_id"] for existing in import_jobs_out}
            for (user_id, idem_key), (canonical_url, source_type) in job_specs.items():
                job_info = existing_jobs.get((user_id, idem_key))
                if job_info is None:
                    continue
                job_id, status = job_info
                job_id_str = str(job_id)
                if status in active_statuses and job_id_str not in listed_job_ids:
                    listed_job_ids.add(job_id_str)
                    import_jobs_out.append(
                        {
                            "job_id": job_id_str,
                            "url": canonical_url,
                            "user_id": str(user_id),
                            "source_type": source_type,
                        }
                    )

    return entries_created, entries_skipped


def _active_import_jobs_for_feed(feed: FeedSource, now: datetime) -> list[dict[str, str]]:
    """Recover active RSS extraction jobs even when the feed itself is unchanged (HTTP 304)."""
    prefix = f"rss:{feed.id}:"
    stale_processing_before = now - timedelta(minutes=3)
    recoverable_statuses = [ImportJob.Status.QUEUED, ImportJob.Status.FETCHING, ImportJob.Status.PARSING]
    jobs: list[dict[str, str]] = []
    for job in ImportJob.objects.filter(
        user__feed_subscriptions__feed=feed,
        idempotency_key__startswith=prefix,
        status__in=recoverable_statuses,
    ).distinct().order_by("created_at"):
        if job.status in {ImportJob.Status.FETCHING, ImportJob.Status.PARSING}:
            if job.processing_started_at is not None and job.processing_started_at > stale_processing_before:
                continue
        jobs.append(
            {
                "job_id": str(job.id),
                "url": job.submitted_url,
                "user_id": str(job.user_id),
                "source_type": job.source_type,
            }
        )
    return jobs


def _backfill_warm_feed_for_subscriber(
    feed: FeedSource,
    user: UserProfile,
    *,
    limit: int = WARM_BACKFILL_MAX_ITEMS,
) -> tuple[bool, int]:
    """Backfill up to `limit` recent Zone A public FeedSourceArticle rows into subscriber Inbox.

    Returns `(has_warm_links, inserted_count)` where `has_warm_links` is True whenever at least
    one Zone A public `FeedSourceArticle` row exists for this feed (distinct from `inserted_count == 0`
    when the subscriber already owns all recent articles).

    Executes strictly inside the short atomic subscribe transaction with 0 upstream HTTP/R2 calls
    and strict Zone A (`visibility_zone="public"`, `owner_user__isnull=True`) tenant isolation.
    """
    has_json_expr = Case(
        When(
            Q(article__content_json__isnull=False)
            & ~Q(article__content_json={})
            & ~Q(article__content_json=[])
            & ~Q(article__content_json=""),
            then=Value(True),
        ),
        default=Value(False),
        output_field=BooleanField(),
    )
    recent_rows = list(
        FeedSourceArticle.objects.filter(
            feed_id=feed.pk,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__owner_user__isnull=True,
        )
        .annotate(_has_content_json=has_json_expr)
        .order_by(F("published_at").desc(nulls_last=True), "-discovered_at")
        .values_list(
            "article_id",
            "article__canonical_url",
            "article__url_hash",
            "article__source_type",
            "article__access_state",
            "article__r2_markdown_key",
            "article__r2_content_key",
            "_has_content_json",
        )[:limit]
    )
    if not recent_rows:
        return False, 0

    article_ids = [row[0] for row in recent_rows]
    existing_article_ids = set(
        LibraryItem.objects.filter(user=user, article_id__in=article_ids).values_list(
            "article_id", flat=True
        )
    )

    items_to_create: list[LibraryItem] = []
    import_job_candidates: list[tuple[UUID, ImportJob]] = []
    for (
        article_id,
        canonical_url,
        url_hash,
        source_type,
        access_state,
        r2_md_key,
        r2_content_key,
        has_json,
    ) in recent_rows:
        if article_id in existing_article_ids:
            continue
        has_stored = bool(r2_md_key or r2_content_key or has_json)
        stored_import_status = _stored_import_status_from_fields(
            has_stored_content=has_stored,
            access_state=access_state,
        )
        new_item = LibraryItem(
            user_id=user.pk,
            article_id=article_id,
            state=LibraryItem.State.INBOX,
            saved_via=LibraryItem.SavedVia.RSS,
            import_status=stored_import_status or LibraryItem.ImportStatus.QUEUED,
        )
        items_to_create.append(new_item)
        if stored_import_status is None:
            import_job_candidates.append(
                (
                    new_item.id,
                    ImportJob(
                        user_id=user.pk,
                        idempotency_key=f"rss:{feed.id}:{url_hash}"[:128],
                        submitted_url=canonical_url,
                        source_type=source_type,
                        status=ImportJob.Status.QUEUED,
                    ),
                )
            )

    if not items_to_create:
        return True, 0

    inserted_ids: set[UUID] = set()
    inserted_count = _bulk_create_count_inserted(
        LibraryItem,
        items_to_create,
        batch_size=_INGEST_BULK_BATCH_SIZE,
    )
    if inserted_count == len(items_to_create):
        inserted_ids = {item.id for item in items_to_create}
    else:
        created_ids = [item.id for item in items_to_create]
        for id_chunk in batched(created_ids, _INGEST_BULK_BATCH_SIZE):
            inserted_ids.update(
                LibraryItem.objects.filter(id__in=list(id_chunk)).values_list("id", flat=True)
            )

    change_logs = [
        SyncChangeLog(
            user_id=item.user_id,
            entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
            entity_id=item.id,
            operation=SyncChangeLog.Operation.UPSERT,
            entity_version=1,
            payload_json=_serialize_rss_library_item_sync(item, source_feed_id=feed.pk),
            origin_device_id=CLOUD_RSS_POLLER_ORIGIN_DEVICE_ID,
            mutation_id=_rss_ingest_mutation_id(item.user_id, item.id),
        )
        for item in items_to_create
        if item.id in inserted_ids
    ]
    if change_logs:
        SyncChangeLog.objects.bulk_create(
            change_logs,
            ignore_conflicts=True,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )

    import_jobs_to_create = [
        job for item_id, job in import_job_candidates if item_id in inserted_ids
    ]
    if import_jobs_to_create:
        ImportJob.objects.bulk_create(
            import_jobs_to_create,
            ignore_conflicts=True,
            batch_size=_INGEST_BULK_BATCH_SIZE,
        )

    return True, len(inserted_ids)


def _apply_poll_failure(feed: FeedSource, *, error_code: str, now: datetime) -> PollResult:
    with transaction.atomic():
        tier, route_kind, interval = resolve_feed_cadence(feed, now=now)
        feed.route_kind = route_kind
        feed.effective_tier = tier
        feed.poll_interval_minutes = interval
        feed.consecutive_failures += 1
        feed.last_error_code = error_code
        feed.last_polled_at = now
        backoff = compute_backoff_minutes(interval, feed.consecutive_failures)
        feed.next_poll_at = now + timedelta(minutes=backoff)
        feed.save(
            update_fields=[
                "route_kind",
                "effective_tier",
                "poll_interval_minutes",
                "consecutive_failures",
                "last_error_code",
                "last_polled_at",
                "next_poll_at",
            ]
        )

        if feed.consecutive_failures >= ERROR_STATUS_FAILURE_THRESHOLD:
            FeedSubscription.objects.filter(
                feed=feed, status=FeedSubscription.Status.ACTIVE
            ).update(status=FeedSubscription.Status.ERROR)

    return PollResult(
        status="error",
        error_code=error_code,
        consecutive_failures=feed.consecutive_failures,
        next_poll_at=feed.next_poll_at,
    )


def poll_feed_source(
    feed: FeedSource,
    *,
    fetcher: FeedFetcher | None = None,
    now: datetime | None = None,
    create_import_jobs: bool = False,
) -> PollResult:
    """Poll a FeedSource with ETag/Last-Modified, deduplicate entries into Inbox, and backoff on failures."""
    current_time = now or timezone.now()
    fetch_fn = fetcher or default_feed_fetcher

    try:
        canonicalize_feed_url(feed.canonical_feed_url, resolve_dns=False)
    except UnsafeURLError:
        return _apply_poll_failure(feed, error_code="unsafe_url", now=current_time)

    try:
        response = fetch_fn(feed.canonical_feed_url, feed.etag, feed.last_modified)
    except FeedFetchError as exc:
        return _apply_poll_failure(feed, error_code=exc.error_code, now=current_time)
    except (OSError, RuntimeError, ValueError):
        return _apply_poll_failure(feed, error_code="fetch_exception", now=current_time)

    if response.status_code == 304:
        with transaction.atomic():
            tier, route_kind, interval = resolve_feed_cadence(feed, now=current_time)
            feed.route_kind = route_kind
            feed.effective_tier = tier
            feed.poll_interval_minutes = interval
            feed.consecutive_failures = 0
            feed.last_error_code = ""
            feed.last_polled_at = current_time
            feed.next_poll_at = current_time + timedelta(minutes=interval)
            # A reader may have joined during the request. An older 304 cannot
            # postpone the unconditional refresh requested by that subscription.
            applied = FeedSource.objects.filter(
                pk=feed.pk, etag=feed.etag, last_modified=feed.last_modified
            ).update(
                route_kind=feed.route_kind,
                effective_tier=feed.effective_tier,
                poll_interval_minutes=feed.poll_interval_minutes,
                consecutive_failures=feed.consecutive_failures,
                last_error_code=feed.last_error_code,
                last_polled_at=feed.last_polled_at,
                next_poll_at=feed.next_poll_at,
            )
            if applied:
                FeedSubscription.objects.filter(
                    feed=feed, status=FeedSubscription.Status.ERROR
                ).update(status=FeedSubscription.Status.ACTIVE)
            else:
                feed.refresh_from_db()
        return PollResult(
            status="not_modified",
            entries_created=0,
            entries_skipped=0,
            new_import_jobs=(
                _active_import_jobs_for_feed(feed, current_time) if create_import_jobs else None
            ),
            consecutive_failures=feed.consecutive_failures,
            next_poll_at=feed.next_poll_at,
        )

    if response.status_code >= 400 or response.status_code < 200:
        return _apply_poll_failure(
            feed, error_code=f"http_{response.status_code}", now=current_time
        )

    import feedparser

    parsed = feedparser.parse(strip_unsafe_xml_declarations(response.body))
    feed_meta = getattr(parsed, "feed", {}) or {}
    feed_title = (feed_meta.get("title") or "").strip()
    entries = getattr(parsed, "entries", [])
    if getattr(parsed, "bozo", False) and not feed_title and not entries:
        return _apply_poll_failure(feed, error_code="invalid_feed", now=current_time)

    with transaction.atomic():
        active_subs = list(
            FeedSubscription.objects.select_related("user", "user__entitlement").filter(
                feed=feed, status__in=ACTIVE_SUBSCRIPTION_STATUSES
            )
        )
        if any(sub.status == FeedSubscription.Status.ERROR for sub in active_subs):
            FeedSubscription.objects.filter(
                feed=feed, status=FeedSubscription.Status.ERROR
            ).update(status=FeedSubscription.Status.ACTIVE)
            for sub in active_subs:
                if sub.status == FeedSubscription.Status.ERROR:
                    sub.status = FeedSubscription.Status.ACTIVE
        route_kind = resolve_feed_route_kind(feed.canonical_feed_url)
        effective_tier: FeedCadenceTier = (
            "pro"
            if any(_user_has_active_pro_entitlement(sub.user, now=current_time) for sub in active_subs)
            else "free"
        )
        interval = get_poll_interval_minutes(effective_tier, route_kind)

        if feed_title:
            feed.title = feed_title[:255]
        site_url = (feed_meta.get("link") or "").strip()
        if site_url and site_url.startswith(("http://", "https://")):
            feed.site_url = site_url
        elif not feed.site_url and is_rsshub_url(feed.canonical_feed_url):
            feed.site_url = resolve_rsshub_site_url(feed.canonical_feed_url)
        if response.etag:
            feed.etag = response.etag[:255]
        if response.last_modified:
            feed.last_modified = response.last_modified[:255]

        feed.route_kind = route_kind
        feed.effective_tier = effective_tier
        feed.poll_interval_minutes = interval
        feed.consecutive_failures = 0
        feed.last_error_code = ""
        feed.last_polled_at = current_time
        feed.next_poll_at = current_time + timedelta(minutes=interval)
        feed.save(
            update_fields=[
                "title",
                "site_url",
                "route_kind",
                "effective_tier",
                "etag",
                "last_modified",
                "poll_interval_minutes",
                "consecutive_failures",
                "last_error_code",
                "last_polled_at",
                "next_poll_at",
            ]
        )

        import_jobs: list[dict[str, str]] = []
        created_count, skipped_count = _ingest_parsed_entries(
            feed,
            parsed,
            active_subs,
            import_jobs_out=import_jobs if create_import_jobs else None,
        )

    return PollResult(
        status="ok",
        entries_created=created_count,
        entries_skipped=skipped_count,
        new_import_jobs=import_jobs if create_import_jobs else None,
        consecutive_failures=0,
        next_poll_at=feed.next_poll_at,
    )


def subscribe_user_to_feed(
    user: UserProfile,
    feed_url: str,
    *,
    fetcher: FeedFetcher | None = None,
    now: datetime | None = None,
) -> FeedSubscription:
    """Validate and subscribe a user to an RSS/Atom or `rsshub://` feed, ingesting initial entries into Inbox."""
    canonical_feed_url, _ = canonicalize_feed_url(feed_url, resolve_dns=False)
    current_time = now or timezone.now()

    known = FeedSource.objects.filter(canonical_feed_url=canonical_feed_url).exists()
    parsed: Any = None
    response: FetchedFeedResponse | None = None

    if not known:
        # Unknown feed cannot already belong to the user; fail closed before making
        # any upstream HTTP request if the user is already at or above their tier cap.
        _assert_subscription_cap_allows_addition(user, now=current_time)
        fetch_fn = fetcher or default_feed_fetcher
        try:
            response = fetch_fn(canonical_feed_url, "", "")
        except FeedFetchError as exc:
            # For validated `rsshub://` subscriptions when Django cannot directly reach
            # `RssHubContainer` (which is Worker-bound), persist the FeedSource so the
            # Cloudflare `RssIngestionWorkflow` polls it on the next cycle instead of rejecting
            # cloud sync for valid `rsshub://` feeds.
            if is_rsshub_url(canonical_feed_url) and exc.error_code == "rsshub_unavailable" and fetcher is None:
                response = None
            else:
                raise
        if response is not None:
            if response.status_code != 200:
                raise FeedFetchError(
                    f"Feed returned HTTP {response.status_code}",
                    error_code=f"http_{response.status_code}",
                )
            import feedparser

            parsed = feedparser.parse(strip_unsafe_xml_declarations(response.body))
            feed_meta = getattr(parsed, "feed", {}) or {}
            feed_title = (feed_meta.get("title") or "").strip()
            entries = getattr(parsed, "entries", [])
            if getattr(parsed, "bozo", False) and not feed_title and not entries:
                raise InvalidFeedError("URL did not return a valid RSS or Atom feed.")
            if not feed_title and not entries:
                raise InvalidFeedError("Feed is empty or not a recognized RSS/Atom document.")

    feed_meta = getattr(parsed, "feed", {}) or {}
    resolved_site = (feed_meta.get("link") or "").strip()
    if not resolved_site.startswith(("http://", "https://")) and is_rsshub_url(canonical_feed_url):
        resolved_site = resolve_rsshub_site_url(canonical_feed_url)

    with transaction.atomic():
        # Serialize concurrent subscription additions for the same user so parallel
        # requests cannot both observe N-1 and bypass the tier cap.
        UserProfile.objects.select_for_update(no_key=True).only("pk").get(pk=user.pk)

        existing_sub = (
            FeedSubscription.objects.filter(
                user=user,
                feed__canonical_feed_url=canonical_feed_url,
            )
            .only("id", "status")
            .first()
        )
        if existing_sub is None or existing_sub.status not in ACTIVE_SUBSCRIPTION_STATUSES:
            _assert_subscription_cap_allows_addition(user, now=current_time)

        # Two readers can both finish validation before either has saved the feed.
        feed, new_source = FeedSource.objects.select_for_update().get_or_create(
            canonical_feed_url=canonical_feed_url,
            defaults={
                "title": (feed_meta.get("title") or canonical_feed_url).strip()[:255],
                "site_url": resolved_site,
                "route_kind": resolve_feed_route_kind(canonical_feed_url),
                "effective_tier": FeedSource.EffectiveTier.FREE,
                "etag": (response.etag if response else "")[:255],
                "last_modified": (response.last_modified if response else "")[:255],
                "last_polled_at": current_time if response is not None else None,
                "next_poll_at": current_time,
            },
        )
        subscription, joined = FeedSubscription.objects.get_or_create(
            user=user,
            feed=feed,
            defaults={"status": FeedSubscription.Status.ACTIVE},
        )
        reactivated = False
        if not joined and subscription.status == FeedSubscription.Status.PAUSED:
            subscription.status = FeedSubscription.Status.ACTIVE
            subscription.save(update_fields=["status"])
            reactivated = True
        subscription.feed = feed

        resolved_tier, resolved_route_kind, resolved_interval = resolve_feed_cadence(
            feed, now=current_time
        )

        warm_backfill_satisfied = False
        if joined and parsed is not None:
            _ingest_parsed_entries(feed, parsed, [subscription], import_jobs_out=[])
            warm_backfill_satisfied = True
        elif joined and feed.last_polled_at is not None:
            # Spec 011 FR-006 (Phase 1B): Warm feed — zero upstream fetches, preserve
            # ETag/Last-Modified, and immediately backfill <= 20 Zone A public entries
            # when FeedSourceArticle links exist. If a pre-Phase-1B warm source has 0
            # FeedSourceArticle rows yet, fall through to one coalesced unconditional poll
            # so FeedSourceArticle self-heals instead of stranding subscribers behind 304s.
            has_warm_links, _backfilled = _backfill_warm_feed_for_subscriber(feed, user)
            warm_backfill_satisfied = has_warm_links

        if new_source:
            feed.route_kind = resolved_route_kind
            feed.effective_tier = resolved_tier
            feed.poll_interval_minutes = resolved_interval
            # Initial fetch succeeded -> schedule next poll at the resolved tiered interval;
            # cold deferred rsshub:// (response is None) stays due immediately (`current_time`).
            feed.next_poll_at = (
                current_time + timedelta(minutes=resolved_interval)
                if response is not None
                else current_time
            )
            feed.save(
                update_fields=[
                    "route_kind",
                    "effective_tier",
                    "poll_interval_minutes",
                    "next_poll_at",
                ]
            )
        elif joined and (feed.last_polled_at is None or not warm_backfill_satisfied):
            # Cold existing source (never polled yet) OR pre-Phase-1B warm source with 0
            # FeedSourceArticle links: coalesce new readers into one unconditional refresh
            # while preserving any failure backoff delay.
            feed.route_kind = resolved_route_kind
            feed.effective_tier = resolved_tier
            feed.etag = ""
            feed.last_modified = ""
            feed.poll_interval_minutes = resolved_interval
            if not feed.consecutive_failures and (
                feed.next_poll_at is None or feed.next_poll_at > current_time
            ):
                feed.next_poll_at = current_time
            feed.save(
                update_fields=[
                    "route_kind",
                    "effective_tier",
                    "etag",
                    "last_modified",
                    "poll_interval_minutes",
                    "next_poll_at",
                ]
            )
        else:
            # Warm join, paused reactivation, or idempotent re-subscribe: NEVER clear
            # ETag/Last-Modified; persist route_kind/effective_tier and reconcile next_poll_at smoothly.
            if feed.next_poll_at is None and not feed.consecutive_failures:
                if feed.last_polled_at is not None:
                    new_next_poll_at: datetime | None = max(
                        current_time,
                        feed.last_polled_at + timedelta(minutes=resolved_interval),
                    )
                elif reactivated:
                    # Reactivating a paused subscription on a never-polled orphaned feed
                    # (e.g. deferred rsshub://) must schedule it for immediate polling.
                    new_next_poll_at = current_time
                else:
                    new_next_poll_at = None
            else:
                new_next_poll_at = _compute_reconciled_next_poll_at(
                    feed,
                    old_interval=feed.poll_interval_minutes,
                    new_interval=resolved_interval,
                    now=current_time,
                )
            if (
                feed.route_kind != resolved_route_kind
                or feed.effective_tier != resolved_tier
                or feed.poll_interval_minutes != resolved_interval
                or feed.next_poll_at != new_next_poll_at
            ):
                feed.route_kind = resolved_route_kind
                feed.effective_tier = resolved_tier
                feed.poll_interval_minutes = resolved_interval
                feed.next_poll_at = new_next_poll_at
                feed.save(
                    update_fields=[
                        "route_kind",
                        "effective_tier",
                        "poll_interval_minutes",
                        "next_poll_at",
                    ]
                )

    return subscription


def unsubscribe_user_from_feed(
    user: UserProfile,
    subscription_id: UUID,
    *,
    now: datetime | None = None,
) -> bool:
    """Unsubscribe from a feed while preserving all existing Queue/Archive/Library items."""
    current_time = now or timezone.now()
    with transaction.atomic():
        # Match `subscribe_user_to_feed` lock order strictly to prevent AB-BA deadlocks:
        # UserProfile (no_key) -> FeedSource (FOR UPDATE) -> FeedSubscription (DELETE).
        UserProfile.objects.select_for_update(no_key=True).only("pk").get(pk=user.pk)
        sub = (
            FeedSubscription.objects.filter(id=subscription_id, user=user)
            .only("id", "feed_id")
            .first()
        )
        if sub is None:
            return False
        feed_id = sub.feed_id
        FeedSource.objects.select_for_update().filter(pk=feed_id).only("pk").first()
        deleted_count, _ = FeedSubscription.objects.filter(id=subscription_id, user=user).delete()
        if deleted_count == 0:
            return False
        reconcile_feed_cadences_for_feeds([feed_id], now=current_time)
    return True
