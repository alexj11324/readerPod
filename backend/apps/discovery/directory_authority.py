"""Zone A non-PII live directory authority aggregation for Feeds Directory rankings.

Computes deterministic authority scores and honest real metrics from existing
PostgreSQL tables (DiscoverySource, FeedSource, FeedSubscription, CatalogItem,
ArticleDecision, ExternalTrendSignal, PlatformEngagementSignal, PublisherProfile,
AuthorProfile, AuthorIdentity, AuthorArticle) without hardcoded publication lists
or schema migrations.
"""

from __future__ import annotations

import math
import os
import re
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from typing import Literal
from urllib.parse import parse_qsl, urlencode, urlsplit
from uuid import UUID

from django.conf import settings
from django.db.models import (
    Case,
    Count,
    Exists,
    F,
    FloatField,
    Max,
    OuterRef,
    Q,
    Subquery,
    Sum,
    Value,
    When,
)
from django.utils import timezone
from ninja import Schema
from pydantic import Field

from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    PublisherProfile,
)
from apps.discovery.registry import (
    is_shared_hosting_apex_host,
    is_substack_host,
    normalize_domain,
    resolve_author_avatar_url,
)
from apps.discovery.service import normalize_topics
from apps.extraction.security import TRACKING_PARAMS, UnsafeURLError, assert_safe_public_url
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.models import CanonicalArticle

DEFAULT_SOURCES_LIMIT = 200
MAX_SOURCES_LIMIT = 500
DEFAULT_WRITERS_LIMIT = 80
MAX_WRITERS_LIMIT = 200
MIN_ANONYMOUS_SUBSCRIBERS = 2
MAX_HEALTHY_CONSECUTIVE_FAILURES = 3
SOURCE_TOPICS_SAMPLE_LIMIT = 2_000
WRITER_TOPICS_SAMPLE_LIMIT = 2_000

# Non-subscribable internal discovery adapters (JSON APIs / editorial placeholders)
# are never exposed as RSS/Atom/RSSHub feeds in the user-facing directory.
_NON_SUBSCRIBABLE_SOURCE_KINDS = frozenset(
    {
        DiscoverySource.SourceKind.EDITORIAL_SEED,
        DiscoverySource.SourceKind.HN_API,
        DiscoverySource.SourceKind.PODCAST_CHART,
        DiscoverySource.SourceKind.X_RANKING_FEED,
    }
)

# Private or credential-carrying query parameters that must never leak from user
# FeedSource URLs into Zone A public directory projections.
_PRIVATE_FEED_QUERY_KEYS = frozenset(
    {
        "access_token",
        "api_key",
        "apikey",
        "auth",
        "email",
        "key",
        "pass",
        "password",
        "private",
        "private_token",
        "pwd",
        "secret",
        "sig",
        "signature",
        "token",
        "uid",
        "user",
    }
)

# Generic editorial taxonomy slug -> canonical Feeds Directory category slug.
_TOPIC_TO_CATEGORY: dict[str, str] = {
    "ai": "ai-tech",
    "ai-tech": "ai-tech",
    "computing": "ai-tech",
    "hardware": "ai-tech",
    "llm": "ai-tech",
    "machine-learning": "ai-tech",
    "robotics": "ai-tech",
    "tech": "ai-tech",
    "technology": "ai-tech",
    "databases": "engineering",
    "dev": "engineering",
    "developer": "engineering",
    "engineering": "engineering",
    "infrastructure": "engineering",
    "open-source": "engineering",
    "programming": "engineering",
    "security": "engineering",
    "software-engineering": "engineering",
    "systems": "engineering",
    "webdev": "engineering",
    "biology": "science",
    "climate": "science",
    "health": "science",
    "math": "science",
    "mathematics": "science",
    "medicine": "science",
    "neuroscience": "science",
    "physics": "science",
    "research": "science",
    "science": "science",
    "space": "science",
    "business": "finance",
    "crypto": "finance",
    "economics": "finance",
    "entrepreneurship": "finance",
    "finance": "finance",
    "investing": "finance",
    "markets": "finance",
    "startups": "finance",
    "venture": "finance",
    "architecture": "design",
    "design": "design",
    "industrial-design": "design",
    "product": "design",
    "typography": "design",
    "ui": "design",
    "ux": "design",
    "current-affairs": "news",
    "geopolitics": "news",
    "journalism": "news",
    "law": "news",
    "news": "news",
    "policy": "news",
    "politics": "news",
    "world": "news",
    "arts": "culture",
    "books": "culture",
    "classic-longform": "culture",
    "culture": "culture",
    "essays": "culture",
    "film": "culture",
    "history": "culture",
    "humanities": "culture",
    "literature": "culture",
    "media": "culture",
    "music": "culture",
    "philosophy": "culture",
    "psychology": "culture",
    "society": "culture",
    "audio": "podcasts",
    "podcast": "podcasts",
    "podcasts": "podcasts",
    "channel": "channels-video",
    "channels": "channels-video",
    "channels-video": "channels-video",
    "video": "channels-video",
    "blogs": "writers",
    "newsletter": "writers",
    "newsletters": "writers",
    "writer": "writers",
    "writers": "writers",
}

SourceKindLiteral = Literal["feed", "writer", "newsletter", "podcast", "video", "channel"]
TransportLiteral = Literal["direct_rss", "rsshub"]


DEFAULT_PUBLIC_API_ORIGIN = "https://getreaderpod.app"
_VALID_PUBLISHER_RASTER_ASSET_RE = re.compile(
    r"^(?:publishers/assets/|/v1/publishers/asset/)?([a-f0-9]{64}\.(?:png|webp|jpg|jpeg|gif|avif))$"
)
_RAW_URL_TITLE_RE = re.compile(r"^(?:https?|rsshub|feed|ftp|javascript|data|mailto)://|^(?:javascript|data|mailto):", re.IGNORECASE)
_UNKNOWN_AUTHOR_TITLE_RE = re.compile(r"^unknown\s+author(?:\s*\(|$)", re.IGNORECASE)


class DirectoryAuthoritySourceSchema(Schema):
    feed_url: str
    site_url: str
    site_domain: str
    title: str
    subtitle: str = ""
    icon_url: str | None = None
    language: str = ""
    categories: list[str] = Field(default_factory=list)
    topics: list[str] = Field(default_factory=list)
    source_kind: SourceKindLiteral = "feed"
    transport: TransportLiteral = "direct_rss"
    avg_quality_score: float | None = None
    recent_posts_7d: int = 0
    recent_posts_30d: int = 0
    last_published_at: str | None = None
    trend_hits_30d: int = 0
    active_subscribers: int | None = None
    authority_score: float


class DirectoryAuthorityWriterSchema(Schema):
    id: str
    name: str
    domain: str
    publication: str = ""
    bio: str = ""
    avatar_url: str | None = None
    feed_url: str
    site_url: str = ""
    language: str = ""
    categories: list[str] = Field(default_factory=list)
    topics: list[str] = Field(default_factory=list)
    article_count: int = 0
    recent_posts_30d: int = 0
    last_published_at: str | None = None
    authority_score: float


class DirectoryAuthorityResponseSchema(Schema):
    generated_at: str
    sources: list[DirectoryAuthoritySourceSchema] = Field(default_factory=list)
    writers: list[DirectoryAuthorityWriterSchema] = Field(default_factory=list)


@dataclass
class _SourceStats:
    recent_posts_7d: int = 0
    recent_posts_30d: int = 0
    last_published_at: datetime | None = None
    quality_sum: float = 0.0
    quality_count: int = 0
    trend_hits_30d: int = 0
    engagement_score: float = 0.0
    language_counts: Counter[str] = field(default_factory=Counter)
    content_kind_counts: Counter[str] = field(default_factory=Counter)
    topic_counts: Counter[str] = field(default_factory=Counter)

    @property
    def avg_quality_score(self) -> float | None:
        if self.quality_count <= 0:
            return None
        avg = self.quality_sum / self.quality_count
        return round(max(0.0, min(1.0, avg)), 4)

    @property
    def dominant_language(self) -> str:
        if not self.language_counts:
            return ""
        # Deterministic tie-break: highest count first, then lexicographical code.
        return min(self.language_counts.items(), key=lambda kv: (-kv[1], kv[0]))[0]

    @property
    def dominant_content_kind(self) -> str:
        if not self.content_kind_counts:
            return ""
        return min(self.content_kind_counts.items(), key=lambda kv: (-kv[1], kv[0]))[0]


@dataclass
class _PublisherInfo:
    display_name: str
    brand_description: str
    is_multi_author: bool
    icon_url: str | None = None


def _format_iso_utc(value: datetime | None) -> str | None:
    if value is None:
        return None
    aware = timezone.make_aware(value, UTC) if timezone.is_naive(value) else value
    return aware.astimezone(UTC).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _normalize_language_code(raw: str | None) -> str:
    cleaned = (raw or "").strip().replace("_", "-")
    if not cleaned:
        return ""
    lower = cleaned.lower()
    parts = [part for part in lower.split("-") if part]
    if not parts:
        return ""
    primary = parts[0]
    if primary in {"zh", "cmn"}:
        if any(tag in parts for tag in ("hant", "tw", "hk", "mo")):
            return "zh-Hant"
        return "zh-Hans"
    return primary


def _normalize_rsshub_route_to_url(raw_route: str | None) -> str:
    cleaned = (raw_route or "").strip()
    if not cleaned:
        return ""
    if cleaned.lower().startswith("rsshub://"):
        body = cleaned[len("rsshub://") :].lstrip("/")
    else:
        body = cleaned.lstrip("/")
    if not body:
        return ""
    return f"rsshub://{body}"


def _transport_for_feed_url(feed_url: str) -> TransportLiteral:
    return "rsshub" if feed_url.strip().lower().startswith("rsshub://") else "direct_rss"


def _is_safe_public_directory_feed_url(
    raw_url: str | None, *, check_private_tokens: bool = False
) -> bool:
    cleaned = (raw_url or "").strip()
    if not cleaned or len(cleaned) > 2048:
        return False
    if any(ch.isspace() or ord(ch) < 32 for ch in cleaned):
        return False

    lower = cleaned.lower()
    if lower.startswith("rsshub://"):
        remainder = cleaned[len("rsshub://") :]
        route_part, _, query_part = remainder.partition("?")
        route_part = route_part.split("#", 1)[0].strip("/")
        if not route_part or "//" in route_part or "@" in route_part:
            return False
        segments = route_part.split("/")
        if any(seg in {"", ".", ".."} for seg in segments):
            return False
        if check_private_tokens and query_part:
            for key, _ in parse_qsl(query_part.split("#", 1)[0], keep_blank_values=True):
                if key.lower() in _PRIVATE_FEED_QUERY_KEYS:
                    return False
        return True

    try:
        parsed = urlsplit(cleaned)
    except ValueError:
        return False
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        return False
    if parsed.username is not None or parsed.password is not None:
        return False
    try:
        assert_safe_public_url(cleaned, resolve_dns=False)
    except UnsafeURLError:
        return False
    if check_private_tokens and parsed.query:
        for key, _ in parse_qsl(parsed.query, keep_blank_values=True):
            if key.lower() in _PRIVATE_FEED_QUERY_KEYS:
                return False
    return True


def _is_safe_public_site_url(raw_url: str | None) -> bool:
    cleaned = (raw_url or "").strip()
    if not cleaned or len(cleaned) > 2048:
        return False
    if cleaned.lower().startswith("rsshub://"):
        return False
    return _is_safe_public_directory_feed_url(cleaned, check_private_tokens=False)


def _sanitize_safe_https_icon_url(raw_url: str | None) -> str | None:
    cleaned = (raw_url or "").strip()
    if not cleaned or len(cleaned) > 2048:
        return None
    if any(ch.isspace() or ord(ch) < 32 for ch in cleaned):
        return None
    try:
        parsed = urlsplit(cleaned)
    except ValueError:
        return None
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        return None
    if parsed.username is not None or parsed.password is not None:
        return None
    try:
        assert_safe_public_url(cleaned, resolve_dns=False)
    except UnsafeURLError:
        return None
    return cleaned


def _resolve_public_api_origin() -> str:
    configured = (
        getattr(settings, "PUBLIC_API_ORIGIN", "") or os.environ.get("PUBLIC_API_ORIGIN", "")
    ).strip().rstrip("/")
    if configured:
        safe = _sanitize_safe_https_icon_url(configured)
        if safe:
            parsed = urlsplit(safe)
            return f"{parsed.scheme.lower()}://{parsed.netloc}"
    return DEFAULT_PUBLIC_API_ORIGIN


def _resolve_publisher_icon_url(
    *,
    icon_r2_key: str | None,
    logo_r2_key: str | None,
    logo_source_url: str | None,
) -> str | None:
    origin = _resolve_public_api_origin()
    for raw_key in (icon_r2_key, logo_r2_key):
        key = (raw_key or "").strip()
        if not key:
            continue
        direct_https = _sanitize_safe_https_icon_url(key)
        if direct_https:
            return direct_https
        match = _VALID_PUBLISHER_RASTER_ASSET_RE.match(key.lstrip("/")) or _VALID_PUBLISHER_RASTER_ASSET_RE.match(key)
        if match:
            return _sanitize_safe_https_icon_url(f"{origin}/v1/publishers/asset/{match.group(1)}")
    return _sanitize_safe_https_icon_url(logo_source_url)


def _resolve_writer_avatar_url(author: AuthorProfile) -> str | None:
    resolved = resolve_author_avatar_url(author)
    if not resolved:
        return None
    cleaned = resolved.strip()
    if cleaned.startswith("/v1/authors/avatar/"):
        cleaned = f"{_resolve_public_api_origin()}{cleaned}"
    return _sanitize_safe_https_icon_url(cleaned)


def _clean_directory_title(raw: str | None) -> str:
    cleaned = (raw or "").strip()
    if not cleaned:
        return ""
    if _RAW_URL_TITLE_RE.match(cleaned) or _UNKNOWN_AUTHOR_TITLE_RE.match(cleaned):
        return ""
    return cleaned


def _canonical_feed_key(raw_url: str | None) -> str:
    cleaned = (raw_url or "").strip()
    if not cleaned:
        return ""
    if cleaned.lower().startswith("rsshub://"):
        remainder = cleaned[len("rsshub://") :]
        route_part, _, query_part = remainder.partition("?")
        route_part = route_part.split("#", 1)[0].strip("/").lower()
        if not route_part:
            return ""
        query_items = sorted(
            (k.lower(), v)
            for k, v in parse_qsl(query_part.split("#", 1)[0], keep_blank_values=False)
            if not (k.lower().startswith("utm_") or k.lower() in TRACKING_PARAMS)
        )
        suffix = f"?{urlencode(query_items, doseq=True)}" if query_items else ""
        return f"rsshub://{route_part}{suffix}"

    try:
        parsed = urlsplit(cleaned)
    except ValueError:
        return ""
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        return ""
    host = parsed.hostname.lower().removeprefix("www.")
    path = parsed.path.rstrip("/").lower()
    query_items = sorted(
        (k.lower(), v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=False)
        if not (k.lower().startswith("utm_") or k.lower() in TRACKING_PARAMS)
    )
    suffix = f"?{urlencode(query_items, doseq=True)}" if query_items else ""
    return f"{host}{path}{suffix}"


def _extract_domain(*candidates: str | None) -> str:
    for candidate in candidates:
        raw = (candidate or "").strip()
        if not raw or raw.lower().startswith("rsshub://"):
            continue
        domain = normalize_domain(raw)
        if domain:
            return domain
    return ""


def _resolve_site_url(
    *, site_url: str = "", site_domain: str = "", feed_url: str = ""
) -> str:
    if _is_safe_public_site_url(site_url):
        return site_url.strip()
    if site_domain:
        return f"https://{site_domain}"
    if feed_url and not feed_url.lower().startswith("rsshub://"):
        try:
            parsed = urlsplit(feed_url)
            if parsed.scheme.lower() in {"http", "https"} and parsed.hostname:
                return f"{parsed.scheme.lower()}://{parsed.hostname.lower()}"
        except ValueError:
            pass
    return ""


def _map_topics_to_categories(
    topics: list[str],
    *,
    source_kind: SourceKindLiteral = "feed",
    is_writer: bool = False,
) -> list[str]:
    categories: list[str] = []
    seen: set[str] = set()

    def add_cat(cat: str) -> None:
        if cat and cat not in seen:
            seen.add(cat)
            categories.append(cat)

    if is_writer or source_kind == "writer":
        add_cat("writers")
    for topic in topics:
        mapped = _TOPIC_TO_CATEGORY.get(topic)
        if mapped:
            add_cat(mapped)
    if source_kind == "podcast":
        add_cat("podcasts")
    elif source_kind == "video":
        add_cat("channels-video")
    return categories


def _compute_source_authority_score(
    *,
    now: datetime,
    avg_quality_score: float | None,
    recent_posts_7d: int,
    recent_posts_30d: int,
    last_published_at: datetime | None,
    trend_hits_30d: int,
    active_subscribers: int | None,
    engagement_score: float = 0.0,
) -> float:
    """Deterministic 0..100 source authority score built strictly from observed signals."""
    quality_pts = (
        45.0 * max(0.0, min(1.0, avg_quality_score))
        if avg_quality_score is not None
        else 0.0
    )

    recency_pts = 0.0
    if last_published_at is not None:
        aware_pub = (
            timezone.make_aware(last_published_at, UTC)
            if timezone.is_naive(last_published_at)
            else last_published_at
        )
        age_days = max(0.0, (now - aware_pub).total_seconds() / 86400.0)
        recency_pts = 15.0 * math.exp(-age_days / 14.0)

    cadence_7d = (
        min(6.0, 6.0 * math.log1p(max(0, recent_posts_7d)) / math.log1p(7))
        if recent_posts_7d > 0
        else 0.0
    )
    cadence_30d = (
        min(4.0, 4.0 * math.log1p(max(0, recent_posts_30d)) / math.log1p(20))
        if recent_posts_30d > 0
        else 0.0
    )

    trend_pts = (
        15.0 * (1.0 - math.exp(-max(0, trend_hits_30d) / 4.0))
        if trend_hits_30d > 0
        else 0.0
    )

    sub_pts = 0.0
    if active_subscribers is not None and active_subscribers >= MIN_ANONYMOUS_SUBSCRIBERS:
        sub_pts = min(15.0, 15.0 * math.log1p(active_subscribers) / math.log1p(100))

    # Threshold-gated Zone A community engagement provides a small capped boost
    # inside the community signal budget when present, and contributes 0 otherwise.
    eng_pts = (
        min(5.0, 5.0 * (1.0 - math.exp(-engagement_score / 20.0)))
        if engagement_score > 0.0
        else 0.0
    )
    community_pts = min(15.0, sub_pts + eng_pts)

    total = quality_pts + recency_pts + cadence_7d + cadence_30d + trend_pts + community_pts
    return round(max(0.0, min(100.0, total)), 2)


def _compute_writer_authority_score(
    *,
    now: datetime,
    avg_quality_score: float | None,
    article_count: int,
    recent_posts_30d: int,
    last_published_at: datetime | None,
    is_verified: bool,
) -> float:
    """Deterministic 0..100 writer authority score from real activity, corpus depth, and quality."""
    quality_pts = (
        40.0 * max(0.0, min(1.0, avg_quality_score))
        if avg_quality_score is not None
        else 0.0
    )

    recency_pts = 0.0
    if last_published_at is not None:
        aware_pub = (
            timezone.make_aware(last_published_at, UTC)
            if timezone.is_naive(last_published_at)
            else last_published_at
        )
        age_days = max(0.0, (now - aware_pub).total_seconds() / 86400.0)
        recency_pts = 20.0 * math.exp(-age_days / 21.0)

    recent_vol_pts = (
        min(15.0, 15.0 * math.log1p(max(0, recent_posts_30d)) / math.log1p(12))
        if recent_posts_30d > 0
        else 0.0
    )

    depth_pts = (
        min(20.0, 20.0 * math.log1p(max(0, article_count)) / math.log1p(50))
        if article_count > 0
        else 0.0
    )

    verified_pts = 5.0 if is_verified else 0.0

    total = quality_pts + recency_pts + recent_vol_pts + depth_pts + verified_pts
    return round(max(0.0, min(100.0, total)), 2)


def _active_catalog_item_q() -> Q:
    return (
        Q(is_suppressed=False)
        & Q(is_dead_link=False)
        & Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        & ~Q(triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER)
        & ~Q(
            rights_state__in=[
                CatalogItem.RightsState.WITHDRAWN,
                CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL,
            ]
        )
    )


def _recent_window_q(cutoff: datetime) -> Q:
    return Q(published_at__gte=cutoff) | Q(published_at__isnull=True, discovered_at__gte=cutoff)


def _healthy_subscribable_source_q(prefix: str = "source__") -> Q:
    return (
        Q(**{f"{prefix}is_active": True})
        & Q(**{f"{prefix}is_withdrawn": False})
        & Q(**{f"{prefix}consecutive_failures__lt": MAX_HEALTHY_CONSECUTIVE_FAILURES})
        & ~Q(**{f"{prefix}source_kind__in": _NON_SUBSCRIBABLE_SOURCE_KINDS})
        & ~Q(**{f"{prefix}discovery_method": AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD})
    )


def _eligible_source_join_q(prefix: str, excluded_healthy_source_ids: set[UUID]) -> Q:
    q = _healthy_subscribable_source_q(prefix)
    if excluded_healthy_source_ids:
        q &= ~Q(**{f"{prefix}id__in": excluded_healthy_source_ids})
    return q


def _completed_decision_exists(catalog_item_ref: str) -> Exists:
    return Exists(
        ArticleDecision.objects.filter(
            catalog_item_id=OuterRef(catalog_item_ref),
            status=ArticleDecision.DecisionStatus.COMPLETED,
            composite_score__isnull=False,
        )
    )


def _latest_clamped_decision_subquery(catalog_item_ref: str) -> Subquery:
    return Subquery(
        ArticleDecision.objects.filter(
            catalog_item_id=OuterRef(catalog_item_ref),
            status=ArticleDecision.DecisionStatus.COMPLETED,
            composite_score__isnull=False,
        )
        .annotate(
            clamped_score=Case(
                When(composite_score__lt=0.0, then=Value(0.0)),
                When(composite_score__gt=1.0, then=Value(1.0)),
                default=F("composite_score"),
                output_field=FloatField(),
            )
        )
        .order_by("-updated_at", "-created_at", "-id")
        .values("clamped_score")[:1]
    )


def _load_publisher_profiles(domains: set[str]) -> dict[str, _PublisherInfo]:
    if not domains:
        return {}
    normalized_domains = {domain.strip().lower() for domain in domains if domain and domain.strip()}
    if not normalized_domains:
        return {}
    lookup_hosts = normalized_domains | {f"www.{domain}" for domain in normalized_domains}
    publishers: dict[str, _PublisherInfo] = {}
    rows = PublisherProfile.objects.filter(domain__in=lookup_hosts).values_list(
        "domain",
        "display_name",
        "brand_description",
        "is_multi_author",
        "icon_r2_key",
        "logo_r2_key",
        "logo_source_url",
    )
    for (
        raw_domain,
        display_name,
        brand_description,
        is_multi_author,
        icon_r2_key,
        logo_r2_key,
        logo_source_url,
    ) in rows:
        norm = normalize_domain(raw_domain)
        if not norm:
            continue
        resolved_icon_url = _resolve_publisher_icon_url(
            icon_r2_key=icon_r2_key,
            logo_r2_key=logo_r2_key,
            logo_source_url=logo_source_url,
        )
        existing = publishers.get(norm)
        if existing is None:
            publishers[norm] = _PublisherInfo(
                display_name=(display_name or "").strip(),
                brand_description=(brand_description or "").strip(),
                is_multi_author=bool(is_multi_author),
                icon_url=resolved_icon_url,
            )
        else:
            publishers[norm] = _PublisherInfo(
                display_name=existing.display_name or (display_name or "").strip(),
                brand_description=existing.brand_description or (brand_description or "").strip(),
                is_multi_author=existing.is_multi_author or bool(is_multi_author),
                icon_url=existing.icon_url or resolved_icon_url,
            )
    return publishers


def _resolve_source_kind(
    *,
    discovery_source: DiscoverySource | None,
    feed_url: str,
    site_domain: str,
    dominant_content_kind: str,
    is_single_verified_author_feed: bool,
    publisher: _PublisherInfo | None,
) -> SourceKindLiteral:
    if (
        discovery_source is not None
        and discovery_source.source_category == DiscoverySource.SourceCategory.PODCAST_EPISODES
    ) or dominant_content_kind == CatalogItem.ContentKind.PODCAST_EPISODE:
        return "podcast"

    if (
        discovery_source is not None
        and (
            discovery_source.source_category == DiscoverySource.SourceCategory.SUBSTACK
            or discovery_source.source_kind == DiscoverySource.SourceKind.SUBSTACK_CURATED
        )
    ) or is_substack_host(site_domain) or is_substack_host(feed_url):
        return "newsletter"

    if dominant_content_kind == CatalogItem.ContentKind.VIDEO:
        return "video"

    if _transport_for_feed_url(feed_url) == "rsshub":
        return "channel"

    if is_single_verified_author_feed and not (publisher and publisher.is_multi_author):
        return "writer"

    return "feed"


def _load_candidate_authors() -> tuple[list[AuthorProfile], dict[UUID, list[dict]], dict[str, UUID | None]]:
    """Load non-conflict authors with article_count > 0 and at least one feed/route candidate."""
    identity_has_feed = Exists(
        AuthorIdentity.objects.filter(author_id=OuterRef("pk")).filter(
            ~Q(feed_url="") | ~Q(rsshub_route="")
        )
    )
    authors = list(
        AuthorProfile.objects.filter(identity_conflict=False, article_count__gt=0)
        .filter(~Q(feed_url="") | identity_has_feed)
        .only(
            "id",
            "display_name",
            "bio",
            "personal_website",
            "primary_domain",
            "avatar_r2_key",
            "avatar_source_url",
            "feed_url",
            "article_count",
            "verified_at",
        )
    )
    author_ids = [author.id for author in authors]
    identities_by_author: dict[UUID, list[dict]] = defaultdict(list)
    if author_ids:
        for row in (
            AuthorIdentity.objects.filter(author_id__in=author_ids)
            .filter(~Q(feed_url="") | ~Q(rsshub_route=""))
            .values("author_id", "domain", "platform", "profile_url", "feed_url", "rsshub_route", "verified_at")
        ):
            identities_by_author[row["author_id"]].append(row)

    # Track exact feed keys uniquely owned by a single verified non-conflict author.
    author_feed_owner: dict[str, UUID | None] = {}

    def record_owner(feed_url: str, author_id: UUID) -> None:
        key = _canonical_feed_key(feed_url)
        if not key:
            return
        if key not in author_feed_owner:
            author_feed_owner[key] = author_id
        elif author_feed_owner[key] != author_id:
            author_feed_owner[key] = None

    for author in authors:
        if author.feed_url:
            record_owner(author.feed_url, author.id)
        for ident in identities_by_author.get(author.id, ()):
            if ident["feed_url"]:
                record_owner(ident["feed_url"], author.id)
            elif ident["rsshub_route"]:
                record_owner(_normalize_rsshub_route_to_url(ident["rsshub_route"]), author.id)

    return authors, identities_by_author, author_feed_owner


def _resolve_author_feed(
    author: AuthorProfile, identities: list[dict]
) -> tuple[str, str, str]:
    """Return (feed_url, domain, site_url) for a verified author or ('', '', '') if ineligible."""
    primary_domain = _extract_domain(author.primary_domain, author.personal_website)
    if primary_domain and discover_owner_paywall_held(primary_domain):
        return "", "", ""

    candidates: list[tuple[int, str, str, str]] = []
    # Priority 0: direct AuthorProfile.feed_url
    direct_feed = (author.feed_url or "").strip()
    if (
        direct_feed
        and _is_safe_public_directory_feed_url(direct_feed)
        and not discover_owner_paywall_held(direct_feed)
    ):
        domain = primary_domain or _extract_domain(direct_feed)
        if not (domain and discover_owner_paywall_held(domain)):
            site_url = _resolve_site_url(
                site_url=author.personal_website,
                site_domain=domain,
                feed_url=direct_feed,
            )
            candidates.append((0, direct_feed, domain, site_url))

    for ident in identities:
        ident_verified = ident.get("verified_at") is not None
        ident_domain = _extract_domain(ident.get("domain"), ident.get("profile_url"))
        ident_profile_url = (ident.get("profile_url") or "").strip()

        ident_feed = (ident.get("feed_url") or "").strip()
        if (
            ident_feed
            and _is_safe_public_directory_feed_url(ident_feed)
            and not discover_owner_paywall_held(ident_feed)
        ):
            domain = primary_domain or ident_domain or _extract_domain(ident_feed)
            if not (domain and discover_owner_paywall_held(domain)):
                site_url = _resolve_site_url(
                    site_url=author.personal_website or ident_profile_url,
                    site_domain=domain,
                    feed_url=ident_feed,
                )
                candidates.append((1 if ident_verified else 2, ident_feed, domain, site_url))
            continue

        rsshub_url = _normalize_rsshub_route_to_url(ident.get("rsshub_route"))
        if (
            rsshub_url
            and _is_safe_public_directory_feed_url(rsshub_url)
            and not discover_owner_paywall_held(rsshub_url)
        ):
            domain = primary_domain or ident_domain
            if not (domain and discover_owner_paywall_held(domain)):
                site_url = _resolve_site_url(
                    site_url=author.personal_website or ident_profile_url,
                    site_domain=domain,
                    feed_url=rsshub_url,
                )
                candidates.append((3 if ident_verified else 4, rsshub_url, domain, site_url))

    if not candidates:
        return "", "", ""

    candidates.sort(key=lambda entry: (entry[0], entry[1]))
    _, feed_url, domain, site_url = candidates[0]
    return feed_url, domain, site_url


def build_directory_authority(
    *,
    limit: int = DEFAULT_SOURCES_LIMIT,
    writers_limit: int = DEFAULT_WRITERS_LIMIT,
    now: datetime | None = None,
) -> DirectoryAuthorityResponseSchema:
    """Build Zone A non-PII live authority rankings for sources and writers."""
    effective_now = now or timezone.now()
    if timezone.is_naive(effective_now):
        effective_now = timezone.make_aware(effective_now, UTC)
    effective_limit = max(0, min(MAX_SOURCES_LIMIT, int(limit)))
    effective_writers_limit = max(0, min(MAX_WRITERS_LIMIT, int(writers_limit)))

    cutoff_7d = effective_now - timedelta(days=7)
    cutoff_30d = effective_now - timedelta(days=30)

    # 1. Inspect all subscribable DiscoverySource rows (grouping by canonical feed key
    #    so withdrawn/inactive/failing lifecycle rows fail-closed across aliases).
    grouped_discovery: dict[str, list[DiscoverySource]] = defaultdict(list)
    excluded_healthy_source_ids: set[UUID] = set()
    for row in (
        DiscoverySource.objects.exclude(source_kind__in=_NON_SUBSCRIBABLE_SOURCE_KINDS)
        .exclude(discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD)
        .only(
            "id",
            "source_kind",
            "source_category",
            "name",
            "feed_url",
            "site_domain",
            "default_topics",
            "language_hint",
            "is_active",
            "is_withdrawn",
            "consecutive_failures",
            "discovery_method",
            "created_at",
        )
        .order_by("created_at", "id")
    ):
        feed_key = _canonical_feed_key(row.feed_url)
        if not feed_key:
            if (
                row.is_active
                and not row.is_withdrawn
                and row.consecutive_failures < MAX_HEALTHY_CONSECUTIVE_FAILURES
            ):
                excluded_healthy_source_ids.add(row.id)
            continue
        grouped_discovery[feed_key].append(row)

    blocked_feed_keys: set[str] = set()
    eligible_discovery_groups: dict[str, list[DiscoverySource]] = {}
    eligible_source_ids: set[UUID] = set()
    source_id_to_feed_key: dict[UUID, str] = {}

    for feed_key, rows in grouped_discovery.items():
        if any(
            row.is_withdrawn
            or not row.is_active
            or row.consecutive_failures >= MAX_HEALTHY_CONSECUTIVE_FAILURES
            for row in rows
        ):
            blocked_feed_keys.add(feed_key)
            for row in rows:
                if (
                    row.is_active
                    and not row.is_withdrawn
                    and row.consecutive_failures < MAX_HEALTHY_CONSECUTIVE_FAILURES
                ):
                    excluded_healthy_source_ids.add(row.id)
            continue

        representative = next(
            (r for r in rows if r.feed_url.lower().startswith("https://")),
            rows[0],
        )
        site_domain = _extract_domain(representative.site_domain, representative.feed_url)
        if not _is_safe_public_directory_feed_url(representative.feed_url):
            excluded_healthy_source_ids.update(row.id for row in rows)
            continue
        if discover_owner_paywall_held(representative.feed_url) or (
            site_domain and discover_owner_paywall_held(site_domain)
        ):
            blocked_feed_keys.add(feed_key)
            excluded_healthy_source_ids.update(row.id for row in rows)
            continue

        eligible_discovery_groups[feed_key] = rows
        for row in rows:
            eligible_source_ids.add(row.id)
            source_id_to_feed_key[row.id] = feed_key

    # 2. Aggregate anonymous active FeedSubscription counts (>= 2) per healthy FeedSource.
    #    Zero user IDs or emails are ever loaded.
    feed_sources_by_key: dict[str, dict] = {}
    for row in (
        FeedSource.objects.filter(consecutive_failures__lt=MAX_HEALTHY_CONSECUTIVE_FAILURES)
        .values("id", "canonical_feed_url", "title", "site_url")
        .annotate(
            active_sub_count=Count(
                "subscriptions",
                filter=Q(subscriptions__status=FeedSubscription.Status.ACTIVE),
                distinct=True,
            )
        )
        .filter(active_sub_count__gte=MIN_ANONYMOUS_SUBSCRIBERS)
    ):
        feed_key = _canonical_feed_key(row["canonical_feed_url"])
        if not feed_key or feed_key in blocked_feed_keys:
            continue
        existing_fs = feed_sources_by_key.get(feed_key)
        if existing_fs is None:
            feed_sources_by_key[feed_key] = row
        else:
            existing_fs["active_sub_count"] = max(
                int(existing_fs["active_sub_count"]),
                int(row["active_sub_count"]),
            )
            if not existing_fs["title"] and row["title"]:
                existing_fs["title"] = row["title"]
            if not existing_fs["site_url"] and row["site_url"]:
                existing_fs["site_url"] = row["site_url"]

    # 3. Load candidate verified authors (also identifies single-author DiscoverySources).
    candidate_authors, identities_by_author, author_feed_owner = _load_candidate_authors()

    # 4. Aggregate CatalogItem, ArticleDecision, ExternalTrendSignal, and
    #    PlatformEngagementSignal metrics for eligible DiscoverySources in focused SQL queries.
    stats_by_feed_key: dict[str, _SourceStats] = defaultdict(_SourceStats)
    active_q = _active_catalog_item_q()
    recent_7d_q = _recent_window_q(cutoff_7d)
    recent_30d_q = _recent_window_q(cutoff_30d)

    if eligible_source_ids:
        # Use a relational join predicate on DiscoverySource instead of passing a
        # giant `source_id IN (<500-2000 UUIDs>)` parameter list to PostgreSQL.
        eligible_source_q = _eligible_source_join_q("source__", excluded_healthy_source_ids)
        eligible_engagement_source_q = _eligible_source_join_q(
            "catalog_item__source__", excluded_healthy_source_ids
        )

        # Single consolidated CatalogItem scan for cadence, recency, quality,
        # dominant 30d language (+ all-time fallback), and dominant 30d content_kind.
        all_time_lang_counts: dict[str, Counter[str]] = defaultdict(Counter)
        source_recent_30d_counts: dict[UUID, int] = defaultdict(int)
        source_scored_30d_counts: dict[UUID, int] = defaultdict(int)

        for agg in (
            CatalogItem.objects.filter(active_q, eligible_source_q)
            .values("source_id", "detected_language", "content_kind")
            .annotate(
                total_count=Count("id"),
                recent_posts_7d=Count("id", filter=recent_7d_q),
                recent_posts_30d=Count("id", filter=recent_30d_q),
                last_published_at=Max("published_at"),
                sum_item_quality=Sum(
                    "quality_score",
                    filter=recent_30d_q & Q(quality_score__isnull=False),
                ),
                scored_item_count=Count(
                    "id",
                    filter=recent_30d_q & Q(quality_score__isnull=False),
                ),
            )
        ):
            src_id = agg["source_id"]
            feed_key = source_id_to_feed_key.get(src_id)
            if not feed_key:
                continue
            stat = stats_by_feed_key[feed_key]
            total_cnt = int(agg["total_count"] or 0)
            recent_7d = int(agg["recent_posts_7d"] or 0)
            recent_30d = int(agg["recent_posts_30d"] or 0)
            scored_count = int(agg["scored_item_count"] or 0)

            stat.recent_posts_7d += recent_7d
            stat.recent_posts_30d += recent_30d
            source_recent_30d_counts[src_id] += recent_30d
            source_scored_30d_counts[src_id] += scored_count

            pub = agg["last_published_at"]
            if pub is not None and (stat.last_published_at is None or pub > stat.last_published_at):
                stat.last_published_at = pub
            if scored_count > 0 and agg["sum_item_quality"] is not None:
                stat.quality_sum += float(agg["sum_item_quality"])
                stat.quality_count += scored_count

            lang = _normalize_language_code(agg["detected_language"])
            if lang:
                if recent_30d > 0:
                    stat.language_counts[lang] += recent_30d
                if total_cnt > 0:
                    all_time_lang_counts[feed_key][lang] += total_cnt
            if recent_30d > 0 and agg["content_kind"]:
                stat.content_kind_counts[agg["content_kind"]] += recent_30d

        for feed_key, fallback_langs in all_time_lang_counts.items():
            stat = stats_by_feed_key[feed_key]
            if not stat.language_counts:
                stat.language_counts.update(fallback_langs)

        has_recent_30d_items = any(cnt > 0 for cnt in source_recent_30d_counts.values())
        has_unscored_30d_items = any(
            recent_cnt > source_scored_30d_counts.get(src_id, 0)
            for src_id, recent_cnt in source_recent_30d_counts.items()
        )

        # Fallback latest completed ArticleDecision.composite_score for 30d active CatalogItems
        # whose CatalogItem.quality_score is NULL (skipped entirely when all 30d items are scored).
        if has_unscored_30d_items:
            unscored_30d_items = CatalogItem.objects.filter(
                active_q,
                recent_30d_q,
                eligible_source_q,
                quality_score__isnull=True,
            )
            seen_decision_items: set[UUID] = set()
            for item_id, src_id, comp_score in (
                ArticleDecision.objects.filter(
                    status=ArticleDecision.DecisionStatus.COMPLETED,
                    composite_score__isnull=False,
                    catalog_item__in=unscored_30d_items,
                )
                .order_by("catalog_item_id", "-updated_at", "-created_at")
                .values_list("catalog_item_id", "catalog_item__source_id", "composite_score")
            ):
                if item_id in seen_decision_items:
                    continue
                seen_decision_items.add(item_id)
                feed_key = source_id_to_feed_key.get(src_id)
                if feed_key and comp_score is not None:
                    stat = stats_by_feed_key[feed_key]
                    stat.quality_sum += max(0.0, min(1.0, float(comp_score)))
                    stat.quality_count += 1

        # Recent topics from 30d active items (tightly bounded for 0.25 vCPU latency).
        if has_recent_30d_items:
            for src_id, raw_topics in (
                CatalogItem.objects.filter(active_q, recent_30d_q, eligible_source_q)
                .exclude(topics=[])
                .order_by("-published_at", "-discovered_at")
                .values_list("source_id", "topics")[:SOURCE_TOPICS_SAMPLE_LIMIT]
            ):
                feed_key = source_id_to_feed_key.get(src_id)
                if feed_key and isinstance(raw_topics, list):
                    for topic in normalize_topics(raw_topics):
                        stats_by_feed_key[feed_key].topic_counts[topic] += 1

        # Zone A threshold-met PlatformEngagementSignal (deduplicated per catalog_item).
        for row in (
            PlatformEngagementSignal.objects.filter(
                eligible_engagement_source_q,
                meets_min_threshold=True,
                decayed_score__gt=0.0,
                computed_at__gte=cutoff_30d,
                catalog_item__is_suppressed=False,
                catalog_item__is_dead_link=False,
                catalog_item__article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            )
            .values("catalog_item_id", "catalog_item__source_id")
            .annotate(peak_score=Max("decayed_score"))
        ):
            feed_key = source_id_to_feed_key.get(row["catalog_item__source_id"])
            if feed_key and row["peak_score"] is not None:
                stats_by_feed_key[feed_key].engagement_score += float(row["peak_score"])

    # 5. Aggregate ExternalTrendSignal over last 30d (both direct source_id matches and
    #    non-shared-hosting domain attribution for items captured via aggregators like HN).
    trend_hits_by_source_id: dict[UUID, int] = defaultdict(int)
    trend_hits_unowned_domain: dict[str, int] = defaultdict(int)
    for row in (
        ExternalTrendSignal.objects.filter(
            captured_at__gte=cutoff_30d,
            catalog_item__is_suppressed=False,
            catalog_item__is_dead_link=False,
            catalog_item__article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        )
        .exclude(catalog_item__triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER)
        .exclude(
            catalog_item__rights_state__in=[
                CatalogItem.RightsState.WITHDRAWN,
                CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL,
            ]
        )
        .values("catalog_item__source_id", "catalog_item__source_domain")
        .annotate(hits=Count("id"))
    ):
        hits = int(row["hits"] or 0)
        if hits <= 0:
            continue
        src_id = row["catalog_item__source_id"]
        if src_id in eligible_source_ids:
            trend_hits_by_source_id[src_id] += hits
        else:
            norm_dom = normalize_domain(row["catalog_item__source_domain"])
            if norm_dom and not is_shared_hosting_apex_host(norm_dom):
                trend_hits_unowned_domain[norm_dom] += hits

    for src_id, hits in trend_hits_by_source_id.items():
        feed_key = source_id_to_feed_key.get(src_id)
        if feed_key:
            stats_by_feed_key[feed_key].trend_hits_30d += hits

    # Build a domain -> unique eligible feed_key lookup so unowned aggregator trend hits
    # only map to a dedicated single-feed publisher domain (never duplicating across multi-feeds).
    domain_to_feed_keys: dict[str, list[str]] = defaultdict(list)
    for feed_key, rows in eligible_discovery_groups.items():
        rep = rows[0]
        dom = _extract_domain(rep.site_domain, rep.feed_url)
        if dom and not is_shared_hosting_apex_host(dom):
            domain_to_feed_keys[dom].append(feed_key)

    for dom, hits in trend_hits_unowned_domain.items():
        keys = domain_to_feed_keys.get(dom, [])
        if len(keys) == 1:
            stats_by_feed_key[keys[0]].trend_hits_30d += hits

    # 6. Collect all domains needed for PublisherProfile hydration (sources + writers) in one query.
    all_domains: set[str] = set()
    for rows in eligible_discovery_groups.values():
        dom = _extract_domain(rows[0].site_domain, rows[0].feed_url)
        if dom:
            all_domains.add(dom)
    for feed_key, fs_row in feed_sources_by_key.items():
        if feed_key in eligible_discovery_groups:
            continue
        dom = _extract_domain(fs_row["site_url"], fs_row["canonical_feed_url"])
        if dom:
            all_domains.add(dom)

    # Resolve candidate writers' feeds & domains up front so PublisherProfile loads once.
    resolved_writers_raw: list[tuple[AuthorProfile, str, str, str]] = []
    if effective_writers_limit > 0:
        for author in candidate_authors:
            if not (author.display_name or "").strip():
                continue
            feed_url, domain, site_url = _resolve_author_feed(
                author, identities_by_author.get(author.id, [])
            )
            if not feed_url:
                continue
            resolved_writers_raw.append((author, feed_url, domain, site_url))
            if domain:
                all_domains.add(domain)

    # 7. Aggregate AuthorArticle metrics for resolved writers.
    writer_author_ids = [entry[0].id for entry in resolved_writers_raw]
    writer_article_stats: dict[UUID, dict] = {}
    writer_quality_sums: dict[UUID, float] = defaultdict(float)
    writer_quality_counts: dict[UUID, int] = defaultdict(int)
    writer_lang_counts: dict[UUID, Counter[str]] = defaultdict(Counter)
    writer_topic_counts: dict[UUID, Counter[str]] = defaultdict(Counter)
    writer_source_names: dict[UUID, Counter[str]] = defaultdict(Counter)
    writer_source_domains: dict[UUID, Counter[str]] = defaultdict(Counter)

    if writer_author_ids:
        valid_catalog_q = Q(
            catalog_item__isnull=False,
            catalog_item__is_suppressed=False,
            catalog_item__is_dead_link=False,
            catalog_item__article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        ) & ~Q(catalog_item__triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER) & ~Q(
            catalog_item__rights_state__in=[
                CatalogItem.RightsState.WITHDRAWN,
                CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL,
            ]
        )
        scored_catalog_q = valid_catalog_q & Q(catalog_item__quality_score__isnull=False)
        public_author_article_q = (Q(catalog_item__isnull=True) | valid_catalog_q) & (
            Q(canonical_article__isnull=True)
            | Q(canonical_article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        )

        # Single consolidated AuthorArticle scan for article counts, recency, scored quality,
        # and linked CatalogItem language counts (eliminates a redundant multi-table scan).
        author_scored_counts: dict[UUID, int] = defaultdict(int)
        author_valid_counts: dict[UUID, int] = defaultdict(int)
        for agg in (
            AuthorArticle.objects.filter(public_author_article_q, author_id__in=writer_author_ids)
            .values("author_id", "catalog_item__detected_language")
            .annotate(
                linked_article_count=Count("id"),
                recent_posts_30d=Count("id", filter=Q(published_at__gte=cutoff_30d)),
                last_published_at=Max("published_at"),
                sum_catalog_quality=Sum("catalog_item__quality_score", filter=scored_catalog_q),
                scored_catalog_count=Count("id", filter=scored_catalog_q),
                valid_catalog_count=Count("id", filter=valid_catalog_q),
            )
        ):
            author_id = agg["author_id"]
            existing = writer_article_stats.get(author_id)
            linked_cnt = int(agg["linked_article_count"] or 0)
            recent_30d = int(agg["recent_posts_30d"] or 0)
            pub = agg["last_published_at"]
            if existing is None:
                writer_article_stats[author_id] = {
                    "linked_article_count": linked_cnt,
                    "recent_posts_30d": recent_30d,
                    "last_published_at": pub,
                }
            else:
                existing["linked_article_count"] += linked_cnt
                existing["recent_posts_30d"] += recent_30d
                prev_pub = existing["last_published_at"]
                if pub is not None and (prev_pub is None or pub > prev_pub):
                    existing["last_published_at"] = pub

            scored_cnt = int(agg["scored_catalog_count"] or 0)
            valid_cnt = int(agg["valid_catalog_count"] or 0)
            author_scored_counts[author_id] += scored_cnt
            author_valid_counts[author_id] += valid_cnt
            if scored_cnt > 0 and agg["sum_catalog_quality"] is not None:
                writer_quality_sums[author_id] += float(agg["sum_catalog_quality"])
                writer_quality_counts[author_id] += scored_cnt
            if valid_cnt > 0:
                lang = _normalize_language_code(agg["catalog_item__detected_language"])
                if lang:
                    writer_lang_counts[author_id][lang] += valid_cnt

        writers_with_valid_catalog = [
            a_id for a_id, valid_cnt in author_valid_counts.items() if valid_cnt > 0
        ]
        unscored_writer_ids = [
            a_id
            for a_id, valid_cnt in author_valid_counts.items()
            if valid_cnt > author_scored_counts.get(a_id, 0)
        ]

        # Fallback latest completed ArticleDecision score aggregated in PostgreSQL per author_id
        # (avoids transferring tens of thousands of raw UUID pairs + giant IN (...) lists to Python).
        if unscored_writer_ids:
            latest_writer_decision = _latest_clamped_decision_subquery("catalog_item_id")
            for row in (
                AuthorArticle.objects.filter(
                    valid_catalog_q,
                    _completed_decision_exists("catalog_item_id"),
                    author_id__in=unscored_writer_ids,
                    catalog_item__quality_score__isnull=True,
                )
                .values("author_id")
                .annotate(
                    dec_sum=Sum(latest_writer_decision),
                    dec_count=Count("id"),
                )
            ):
                cnt = int(row["dec_count"] or 0)
                if cnt > 0 and row["dec_sum"] is not None:
                    writer_quality_sums[row["author_id"]] += float(row["dec_sum"])
                    writer_quality_counts[row["author_id"]] += cnt

        missing_lang_authors = [
            a_id for a_id in writer_author_ids if not writer_lang_counts.get(a_id)
        ]
        if missing_lang_authors:
            for row in (
                AuthorArticle.objects.filter(
                    author_id__in=missing_lang_authors,
                    canonical_article__isnull=False,
                    canonical_article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                )
                .values("author_id", "canonical_article__detected_language")
                .annotate(cnt=Count("id"))
            ):
                lang = _normalize_language_code(row["canonical_article__detected_language"])
                if lang:
                    writer_lang_counts[row["author_id"]][lang] += int(row["cnt"] or 0)

        # Writer topics from linked public CatalogItems (bounded for 0.25 vCPU latency).
        if writers_with_valid_catalog:
            for a_id, raw_topics in (
                AuthorArticle.objects.filter(
                    valid_catalog_q, author_id__in=writers_with_valid_catalog
                )
                .exclude(catalog_item__topics=[])
                .order_by("-published_at", "-created_at")
                .values_list("author_id", "catalog_item__topics")[:WRITER_TOPICS_SAMPLE_LIMIT]
            ):
                if isinstance(raw_topics, list):
                    for topic in normalize_topics(raw_topics):
                        writer_topic_counts[a_id][topic] += 1

        # Dominant source_name / source_domain for writer publication attribution.
        for row in (
            AuthorArticle.objects.filter(author_id__in=writer_author_ids)
            .values("author_id", "source_name", "source_domain")
            .annotate(cnt=Count("id"))
        ):
            cnt = int(row["cnt"] or 0)
            src_name = (row["source_name"] or "").strip()
            src_dom = normalize_domain(row["source_domain"])
            if src_name:
                writer_source_names[row["author_id"]][src_name] += cnt
            if src_dom:
                writer_source_domains[row["author_id"]][src_dom] += cnt
                all_domains.add(src_dom)

    publishers_by_domain = _load_publisher_profiles(all_domains)

    # 8. Assemble sources[] (DiscoverySource + eligible community FeedSources).
    sources: list[DirectoryAuthoritySourceSchema] = []
    if effective_limit > 0:
        for feed_key, rows in eligible_discovery_groups.items():
            representative = next(
                (r for r in rows if r.feed_url.lower().startswith("https://")),
                rows[0],
            )
            feed_url = representative.feed_url.strip()
            site_domain = _extract_domain(representative.site_domain, feed_url)
            publisher = publishers_by_domain.get(site_domain) if site_domain else None
            fs_row = feed_sources_by_key.get(feed_key)
            stat = stats_by_feed_key.get(feed_key) or _SourceStats()

            active_subscribers: int | None = None
            if fs_row is not None and int(fs_row["active_sub_count"]) >= MIN_ANONYMOUS_SUBSCRIBERS:
                active_subscribers = int(fs_row["active_sub_count"])

            title = (
                _clean_directory_title(representative.name)
                or _clean_directory_title(publisher.display_name if publisher else "")
                or _clean_directory_title(fs_row["title"] if fs_row and fs_row.get("title") else "")
                or _clean_directory_title(site_domain)
            )
            if not title:
                continue
            subtitle = publisher.brand_description if publisher else ""
            icon_url = publisher.icon_url if publisher else None
            site_url = _resolve_site_url(
                site_url=fs_row["site_url"] if fs_row else "",
                site_domain=site_domain,
                feed_url=feed_url,
            )

            language = stat.dominant_language or _normalize_language_code(
                representative.language_hint
            )

            merged_topics: list[str] = []
            seen_topics: set[str] = set()
            for row in rows:
                for topic in normalize_topics(row.default_topics if isinstance(row.default_topics, list) else []):
                    if topic not in seen_topics:
                        seen_topics.add(topic)
                        merged_topics.append(topic)
            for topic, _ in sorted(stat.topic_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:8]:
                if topic not in seen_topics:
                    seen_topics.add(topic)
                    merged_topics.append(topic)

            is_single_author = author_feed_owner.get(feed_key) is not None
            source_kind = _resolve_source_kind(
                discovery_source=representative,
                feed_url=feed_url,
                site_domain=site_domain,
                dominant_content_kind=stat.dominant_content_kind,
                is_single_verified_author_feed=is_single_author,
                publisher=publisher,
            )
            categories = _map_topics_to_categories(merged_topics, source_kind=source_kind)
            avg_quality = stat.avg_quality_score
            authority_score = _compute_source_authority_score(
                now=effective_now,
                avg_quality_score=avg_quality,
                recent_posts_7d=stat.recent_posts_7d,
                recent_posts_30d=stat.recent_posts_30d,
                last_published_at=stat.last_published_at,
                trend_hits_30d=stat.trend_hits_30d,
                active_subscribers=active_subscribers,
                engagement_score=stat.engagement_score,
            )

            sources.append(
                DirectoryAuthoritySourceSchema(
                    feed_url=feed_url,
                    site_url=site_url,
                    site_domain=site_domain,
                    title=title,
                    subtitle=subtitle,
                    icon_url=icon_url,
                    language=language,
                    categories=categories,
                    topics=merged_topics,
                    source_kind=source_kind,
                    transport=_transport_for_feed_url(feed_url),
                    avg_quality_score=avg_quality,
                    recent_posts_7d=stat.recent_posts_7d,
                    recent_posts_30d=stat.recent_posts_30d,
                    last_published_at=_format_iso_utc(stat.last_published_at),
                    trend_hits_30d=stat.trend_hits_30d,
                    active_subscribers=active_subscribers,
                    authority_score=authority_score,
                )
            )

        # Community-discovered FeedSources with >= 2 active subscribers not already in DiscoverySource.
        for feed_key, fs_row in feed_sources_by_key.items():
            if feed_key in eligible_discovery_groups or feed_key in blocked_feed_keys:
                continue
            feed_url = (fs_row["canonical_feed_url"] or "").strip()
            if not _is_safe_public_directory_feed_url(feed_url, check_private_tokens=True):
                continue
            site_url_raw = (fs_row["site_url"] or "").strip()
            site_domain = _extract_domain(site_url_raw, feed_url)
            if (
                discover_owner_paywall_held(feed_url)
                or (site_domain and discover_owner_paywall_held(site_domain))
                or (site_url_raw and discover_owner_paywall_held(site_url_raw))
            ):
                continue

            publisher = publishers_by_domain.get(site_domain) if site_domain else None
            active_subscribers = int(fs_row["active_sub_count"])
            title = (
                _clean_directory_title(fs_row["title"])
                or _clean_directory_title(publisher.display_name if publisher else "")
                or _clean_directory_title(site_domain)
            )
            if not title:
                continue
            subtitle = publisher.brand_description if publisher else ""
            icon_url = publisher.icon_url if publisher else None
            site_url = _resolve_site_url(
                site_url=site_url_raw,
                site_domain=site_domain,
                feed_url=feed_url,
            )
            is_single_author = author_feed_owner.get(feed_key) is not None
            source_kind = _resolve_source_kind(
                discovery_source=None,
                feed_url=feed_url,
                site_domain=site_domain,
                dominant_content_kind="",
                is_single_verified_author_feed=is_single_author,
                publisher=publisher,
            )
            categories = _map_topics_to_categories([], source_kind=source_kind)
            authority_score = _compute_source_authority_score(
                now=effective_now,
                avg_quality_score=None,
                recent_posts_7d=0,
                recent_posts_30d=0,
                last_published_at=None,
                trend_hits_30d=0,
                active_subscribers=active_subscribers,
                engagement_score=0.0,
            )
            sources.append(
                DirectoryAuthoritySourceSchema(
                    feed_url=feed_url,
                    site_url=site_url,
                    site_domain=site_domain,
                    title=title,
                    subtitle=subtitle,
                    icon_url=icon_url,
                    language="",
                    categories=categories,
                    topics=[],
                    source_kind=source_kind,
                    transport=_transport_for_feed_url(feed_url),
                    avg_quality_score=None,
                    recent_posts_7d=0,
                    recent_posts_30d=0,
                    last_published_at=None,
                    trend_hits_30d=0,
                    active_subscribers=active_subscribers,
                    authority_score=authority_score,
                )
            )

        sources.sort(
            key=lambda s: (
                -s.authority_score,
                -s.recent_posts_7d,
                -s.recent_posts_30d,
                s.site_domain,
                s.feed_url,
            )
        )
        sources = sources[:effective_limit]

    # 9. Assemble writers[] from verified AuthorProfile rows.
    writers: list[DirectoryAuthorityWriterSchema] = []
    if effective_writers_limit > 0:
        for author, feed_url, domain, site_url in resolved_writers_raw:
            feed_key = _canonical_feed_key(feed_url)
            if feed_key in blocked_feed_keys:
                continue

            article_agg = writer_article_stats.get(author.id) or {}
            linked_count = int(article_agg.get("linked_article_count") or 0)
            article_count = max(int(author.article_count or 0), linked_count)
            recent_posts_30d = int(article_agg.get("recent_posts_30d") or 0)
            last_published_at: datetime | None = article_agg.get("last_published_at")

            # Enrich from matching exclusive DiscoverySource stats if AuthorArticle has no link yet.
            matched_source_stat = (
                stats_by_feed_key.get(feed_key)
                if author_feed_owner.get(feed_key) == author.id
                else None
            )
            matched_source_rows = (
                eligible_discovery_groups.get(feed_key)
                if author_feed_owner.get(feed_key) == author.id
                else None
            )

            if recent_posts_30d == 0 and matched_source_stat is not None:
                recent_posts_30d = matched_source_stat.recent_posts_30d
            if last_published_at is None and matched_source_stat is not None:
                last_published_at = matched_source_stat.last_published_at

            writer_avg_quality: float | None = None
            if writer_quality_counts[author.id] > 0:
                writer_avg_quality = (
                    writer_quality_sums[author.id] / writer_quality_counts[author.id]
                )
            elif matched_source_stat is not None:
                writer_avg_quality = matched_source_stat.avg_quality_score

            # Language resolution: linked articles -> matching DiscoverySource -> ""
            language = ""
            if writer_lang_counts.get(author.id):
                language = min(
                    writer_lang_counts[author.id].items(),
                    key=lambda kv: (-kv[1], kv[0]),
                )[0]
            elif matched_source_stat is not None and matched_source_stat.dominant_language:
                language = matched_source_stat.dominant_language
            elif matched_source_rows:
                language = _normalize_language_code(matched_source_rows[0].language_hint)

            # Topics & categories resolution
            writer_topics: list[str] = []
            seen_w_topics: set[str] = set()
            for topic, _ in sorted(
                writer_topic_counts.get(author.id, Counter()).items(),
                key=lambda kv: (-kv[1], kv[0]),
            )[:8]:
                if topic not in seen_w_topics:
                    seen_w_topics.add(topic)
                    writer_topics.append(topic)
            if matched_source_rows:
                for row in matched_source_rows:
                    for topic in normalize_topics(
                        row.default_topics if isinstance(row.default_topics, list) else []
                    ):
                        if topic not in seen_w_topics:
                            seen_w_topics.add(topic)
                            writer_topics.append(topic)
            if matched_source_stat is not None:
                for topic, _ in sorted(
                    matched_source_stat.topic_counts.items(),
                    key=lambda kv: (-kv[1], kv[0]),
                )[:8]:
                    if topic not in seen_w_topics:
                        seen_w_topics.add(topic)
                        writer_topics.append(topic)

            writer_categories = _map_topics_to_categories(writer_topics, is_writer=True)

            # Publication attribution from linked PublisherProfile or AuthorArticle metadata.
            pub_info = publishers_by_domain.get(domain) if domain else None
            if pub_info is None and writer_source_domains.get(author.id):
                top_dom = min(
                    writer_source_domains[author.id].items(),
                    key=lambda kv: (-kv[1], kv[0]),
                )[0]
                pub_info = publishers_by_domain.get(top_dom)

            publication = ""
            if pub_info is not None and pub_info.display_name:
                publication = pub_info.display_name
            elif writer_source_names.get(author.id):
                publication = min(
                    writer_source_names[author.id].items(),
                    key=lambda kv: (-kv[1], kv[0]),
                )[0]
            elif domain:
                publication = domain

            authority_score = _compute_writer_authority_score(
                now=effective_now,
                avg_quality_score=writer_avg_quality,
                article_count=article_count,
                recent_posts_30d=recent_posts_30d,
                last_published_at=last_published_at,
                is_verified=author.verified_at is not None,
            )

            clean_writer_name = _clean_directory_title(author.display_name)
            if not clean_writer_name:
                continue

            writers.append(
                DirectoryAuthorityWriterSchema(
                    id=str(author.id),
                    name=clean_writer_name,
                    domain=domain,
                    publication=publication,
                    bio=(author.bio or "").strip(),
                    avatar_url=_resolve_writer_avatar_url(author),
                    feed_url=feed_url,
                    site_url=site_url,
                    language=language,
                    categories=writer_categories,
                    topics=writer_topics,
                    article_count=article_count,
                    recent_posts_30d=recent_posts_30d,
                    last_published_at=_format_iso_utc(last_published_at),
                    authority_score=authority_score,
                )
            )

        writers.sort(
            key=lambda w: (
                -w.authority_score,
                -w.recent_posts_30d,
                -w.article_count,
                w.name.casefold(),
                w.id,
            )
        )
        writers = writers[:effective_writers_limit]

    return DirectoryAuthorityResponseSchema(
        generated_at=_format_iso_utc(effective_now) or "",
        sources=sources,
        writers=writers,
    )
