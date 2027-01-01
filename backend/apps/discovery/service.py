from __future__ import annotations

import hashlib
import json
import logging
import math
import re
import threading
import time
from collections.abc import Callable, Collection
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import TYPE_CHECKING, Any
from urllib.parse import urlsplit
from uuid import UUID

import httpx
from django.db import DatabaseError, connection, transaction
from django.db.models import BooleanField, Count, Exists, OuterRef, Q, QuerySet
from django.db.models.expressions import RawSQL
from django.db.models.functions import Coalesce
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.jev.scoring import compute_discover_rank_score

if TYPE_CHECKING:
    from apps.discovery.jev.client import JevDecisionClient
from apps.discovery.metadata_policy import exclude_owner_paywall_domains
from apps.discovery.models import (
    ArticlePairRelation,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverRecommendationSnapshot,
    DiscoverySource,
    EditorialPick,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    UserDiscoveryFeedback,
    UserPreference,
    UserSignal,
)
from apps.discovery.registry import (
    normalize_author_name,
    normalize_domain,
    resolve_author_avatar_url,
)
from apps.discovery.reranker import apply_publisher_diversity_cap
from apps.discovery.slugs import author_slug, author_slug_aliases
from apps.discovery.supply import is_non_essay_discover_candidate
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.reading import completed_items
from apps.library.storage import effective_article_metadata

logger = logging.getLogger(__name__)

# Engagement & anti-manipulation constants
MIN_VALID_DWELL_SECONDS = 15
BOT_BURST_WINDOW_SECONDS = 60
BOT_BURST_MAX_EVENTS = 25
MIN_TRENDING_UNIQUE_USERS = 5
MAX_PER_DOMAIN_OR_AUTHOR = 2
READING_WPM = 225

EVENT_WEIGHTS: dict[str, float] = {
    UserSignal.EventType.VALID_READ: 1.0,
    UserSignal.EventType.VALID_LISTEN: 1.2,
    UserSignal.EventType.HIGHLIGHT: 2.0,
    UserSignal.EventType.COMPLETION: 2.5,
    UserSignal.EventType.FAVORITE: 3.0,
    UserSignal.EventType.SHARE: 3.5,
}

PROVIDER_DISPLAY_NAMES: dict[str, str] = {
    "hacker_news": "Hacker News",
}

SECTION_META: dict[str, tuple[str, str | None, str]] = {
    "for_you": ("For You", "Tailored to your reading interests", "carousel_standard"),
    "because_you_read": ("Because You Read", None, "carousel_standard"),
    "trending": ("Trending", "Widely read right now", "carousel_standard"),
    "favorite_authors": ("Favorite Authors", "Recent writing from authors you read", "carousel_compact"),
}

VALID_SECTION_KEYS = tuple(SECTION_META.keys())


def slugify_token(value: str) -> str:
    cleaned = re.sub(r"[^a-z0-9]+", "-", value.strip().lower()).strip("-")
    return cleaned or "unknown"


def normalize_authors(raw_authors: list[Any] | None) -> list[dict[str, str]]:
    result: list[dict[str, str]] = []
    seen: set[str] = set()
    for entry in raw_authors or []:
        if isinstance(entry, dict):
            name = str(entry.get("name") or "").strip()
        else:
            name = str(entry).strip()
        slug = author_slug(name)
        if name and slug not in seen:
            seen.add(slug)
            result.append({"name": name, "slug": slug})
    return result


def _shared_subtopics(anchor: CatalogItem, candidate: CatalogItem) -> int:
    """Bound the influence of literal matches. Never promote on a named entity alone."""
    def subtopics(row: CatalogItem) -> set[str]:
        facets = (row.ranking_features or {}).get("editorial_facets")
        values = facets.get("subtopics") if isinstance(facets, dict) else None
        return {v for v in values if isinstance(v, str) and v} if isinstance(values, list) else set()

    return min(2, len(subtopics(anchor) & subtopics(candidate)))


def normalize_topics(raw_topics: list[str] | None) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for t in raw_topics or []:
        slug = slugify_token(str(t))
        if slug and slug != "unknown" and slug not in seen:
            seen.add(slug)
            result.append(slug)
    return result


def cosine_similarity(vec_a: list[float] | None, vec_b: list[float] | None) -> float:
    if not vec_a or not vec_b or len(vec_a) != len(vec_b):
        return 0.0
    dot = sum(a * b for a, b in zip(vec_a, vec_b, strict=False))
    norm_a = math.sqrt(sum(a * a for a in vec_a))
    norm_b = math.sqrt(sum(b * b for b in vec_b))
    if norm_a == 0.0 or norm_b == 0.0:
        return 0.0
    return dot / (norm_a * norm_b)


def _freshness_decay(published_at: datetime, now: datetime, half_life_hours: float = 168.0) -> float:
    age_hours = max(0.0, (now - published_at).total_seconds() / 3600.0)
    return math.exp(-math.log(2.0) * age_hours / half_life_hours)


def _default_http_get(url: str) -> str:
    resp = httpx.get(url, timeout=10.0, follow_redirects=True)
    resp.raise_for_status()
    return resp.text


def _upsert_public_catalog_item(
    *,
    raw_url: str,
    title: str,
    summary: str = "",
    authors: list[Any] | None = None,
    source: DiscoverySource | None = None,
    source_name: str | None = None,
    topics: list[str] | None = None,
    detected_language: str = "en",
    published_at: datetime | None = None,
    word_count: int = 0,
    cover_image_url: str | None = None,
    quality_score: float | None = None,
    is_timeless_classic: bool = False,
    content_kind: str = CatalogItem.ContentKind.ARTICLE,
    audio_enclosure_url: str = "",
    article_access_state: str = CanonicalArticle.AccessState.PUBLIC_FULL,
    fill_missing_metadata: bool = True,
    initial_rights_basis: str = "",
    initial_triage: str = CatalogItem.TriageAction.PASS,
    existing_article: CanonicalArticle | None = None,
) -> CatalogItem:
    """Create or update a Zone A public CanonicalArticle + CatalogItem with SSRF & dedup guards.

    Discover V2 honesty rules (Issue #11 §3B):
    - `published_at` stays `None` when unknown (never fabricated with ingestion time; `discovered_at` is separate).
    - `quality_score` stays `None` when unassessed (never hardcoded to 0.92).
    """
    safe_url = assert_safe_public_url(raw_url)
    canonical_url, url_hash = canonicalize_url(safe_url)
    domain = (urlsplit(canonical_url).hostname or "").lower()
    norm_authors = normalize_authors(authors)
    norm_topics = normalize_topics(
        topics if topics is not None else (source.default_topics if source else [])
    )
    reading_minutes = math.ceil(word_count / READING_WPM) if word_count else 0
    clean_summary = re.sub(r"<[^>]+>", " ", summary or "")
    clean_summary = re.sub(r"\s+", " ", clean_summary).strip()[:320]

    with transaction.atomic():
        if existing_article is not None:
            article = existing_article
        else:
            article, _ = CanonicalArticle.objects.get_or_create(
                url_hash=url_hash,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                defaults={
                    "source_type": detect_source_type(canonical_url),
                    "canonical_url": canonical_url,
                    "source_domain": domain,
                    "title": title.strip()[:500],
                    "authors": [a["name"] for a in norm_authors],
                    "published_at": published_at,
                    "detected_language": detected_language or "en",
                    "access_state": article_access_state,
                    "word_count": word_count,
                },
            )
        metadata_recoverable_states = {
            CanonicalArticle.AccessState.FETCH_FAILED,
            CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
        }
        if (
            article.access_state in metadata_recoverable_states
            and article_access_state == CanonicalArticle.AccessState.METADATA_ONLY
        ):
            previous = effective_article_metadata(article)
            # A first publication can reuse the same version as the bodyless failure.
            # Recover only the exact observed public row, then use the winning state.
            CanonicalArticle.objects.filter(
                pk=article.pk, visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, owner_user__isnull=True,
                content_version=article.content_version, access_state=article.access_state, updated_at=article.updated_at,
            ).update(
                access_state=CanonicalArticle.AccessState.METADATA_ONLY,
                title=title.strip()[:500] or previous.title,
                authors=[a["name"] for a in norm_authors] or previous.authors,
                published_at=published_at or previous.published_at, detected_language=detected_language or "en",
                word_count=word_count or previous.word_count, updated_at=timezone.now(),
            )
            article.refresh_from_db()
        if article.access_state not in {
            CanonicalArticle.AccessState.PUBLIC_FULL,
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.METADATA_ONLY,
        }:
            raise ValueError(
                f"Cannot ingest non-public article ({article.access_state}) into Zone A catalog."
            )

        item, created = CatalogItem.objects.get_or_create(
            url_hash=url_hash,
            defaults={
                "article": article,
                "source": source,
                "canonical_url": canonical_url,
                "title": title.strip()[:500],
                "summary": clean_summary,
                "cover_image_url": cover_image_url,
                "authors": norm_authors,
                "source_name": source_name or (source.name if source else domain),
                "source_domain": domain,
                "detected_language": detected_language or (source.language_hint if source else "en"),
                "topics": norm_topics,
                "reading_time_minutes": reading_minutes,
                "published_at": published_at,
                "discovered_at": timezone.now(),
                "quality_score": quality_score,
                "quality_score_source": "explicit" if quality_score is not None else "",
                "content_kind": content_kind,
                "rights_state": (
                    CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
                    if article.access_state == article_access_state == CanonicalArticle.AccessState.PUBLIC_FULL
                    else CatalogItem.RightsState.METADATA_ONLY
                ),
                # An observation can seed metadata for a new URL. It cannot
                # import a public-text grant from a cached article, or replace
                # a private, withdrawn or separately authorized catalog row.
                "rights_basis": initial_rights_basis,
                "triage_action": initial_triage,
                "content_hash": url_hash,
                "audio_enclosure_url": audio_enclosure_url,
                "is_timeless_classic": is_timeless_classic,
            },
        )
        if not created and fill_missing_metadata:
            updated_fields: list[str] = []
            if clean_summary and not item.summary:
                item.summary = clean_summary
                updated_fields.append("summary")
            if norm_topics and not item.topics:
                item.topics = norm_topics
                updated_fields.append("topics")
            if is_timeless_classic and not item.is_timeless_classic:
                item.is_timeless_classic = True
                updated_fields.append("is_timeless_classic")
            if updated_fields:
                item.save(update_fields=updated_fields)
        return item


def ingest_rss_source(
    source: DiscoverySource,
    *,
    feed_xml: str | None = None,
    http_get: Callable[[str], str] = _default_http_get,
    max_entries: int = 20,
) -> list[CatalogItem]:
    """Zero-user cold-start ingestion from a compliant, public RSS/Atom feed."""
    if not source.is_active or source.is_withdrawn:
        return []
    assert_safe_public_url(source.feed_url)

    try:
        raw_xml = feed_xml if feed_xml is not None else http_get(source.feed_url)
    except Exception:
        source.consecutive_failures += 1
        source.last_polled_at = timezone.now()
        source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
        raise

    import feedparser

    parsed = feedparser.parse(raw_xml)
    ingested: list[CatalogItem] = []
    for entry in (parsed.entries or [])[:max_entries]:
        link = entry.get("link")
        title = (entry.get("title") or "").strip()
        if not link or not title:
            continue
        summary = entry.get("summary") or entry.get("description") or ""
        author = entry.get("author")
        authors = [author] if author else []
        pub_dt: datetime | None = None
        if entry.get("published_parsed"):
            t = entry.published_parsed
            pub_dt = datetime(t.tm_year, t.tm_mon, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec, tzinfo=UTC)
        try:
            item = _upsert_public_catalog_item(
                raw_url=link,
                title=title,
                summary=summary,
                authors=authors,
                source=source,
                detected_language=source.language_hint or "en",
                published_at=pub_dt,
            )
            ingested.append(item)
        except (UnsafeURLError, ValueError):
            continue

    source.consecutive_failures = 0
    source.last_polled_at = timezone.now()
    source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
    return ingested


def ingest_hn_stories(
    source: DiscoverySource,
    stories: list[dict[str, Any]],
) -> list[ExternalTrendSignal]:
    """Zero-user cold-start ingestion from Hacker News public API story payloads."""
    if not source.is_active:
        return []
    signals: list[ExternalTrendSignal] = []
    now = timezone.now()
    for rank, story in enumerate(stories, start=1):
        raw_url = story.get("url")
        title = (story.get("title") or "").strip()
        ext_id = str(story.get("id") or "").strip()
        if not raw_url or not title or not ext_id:
            continue
        pub_ts = story.get("time")
        pub_dt = datetime.fromtimestamp(pub_ts, tz=UTC) if isinstance(pub_ts, (int, float)) else now
        try:
            item = _upsert_public_catalog_item(
                raw_url=raw_url,
                title=title,
                summary=story.get("summary") or "",
                authors=[story["by"]] if story.get("by") else [],
                source=source,
                topics=story.get("topics") or source.default_topics,
                detected_language=story.get("language") or source.language_hint or "en",
                published_at=pub_dt,
            )
        except (UnsafeURLError, ValueError):
            continue

        sig, _ = ExternalTrendSignal.objects.update_or_create(
            provider="hacker_news",
            external_item_id=ext_id,
            defaults={
                "catalog_item": item,
                "external_rank": int(story.get("rank", rank)),
                "external_score": int(story.get("score", 0)),
                "captured_at": now,
            },
        )
        signals.append(sig)

    source.consecutive_failures = 0
    source.last_polled_at = now
    source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
    return signals


def ingest_editorial_seed(
    source: DiscoverySource,
    entries: list[dict[str, Any]],
) -> list[EditorialPick]:
    """Seed day-0 Editorial Picks and Timeless Classics with zero users."""
    picks: list[EditorialPick] = []
    now = timezone.now()
    for idx, entry in enumerate(entries):
        section_key = entry.get("section_key", EditorialPick.SectionKey.TOP_PICKS)
        is_classic = section_key == EditorialPick.SectionKey.TIMELESS_CLASSICS or bool(
            entry.get("is_timeless_classic", False)
        )
        item = _upsert_public_catalog_item(
            raw_url=entry["url"],
            title=entry["title"],
            summary=entry.get("summary", ""),
            authors=entry.get("authors", []),
            source=source,
            source_name=entry.get("source_name") or source.name,
            topics=entry.get("topics", source.default_topics),
            detected_language=entry.get("language", source.language_hint or "en"),
            published_at=entry.get("published_at") or now,
            word_count=int(entry.get("word_count") or 0),
            quality_score=float(entry.get("quality_score", 0.9)),
            is_timeless_classic=is_classic,
        )
        pick, _ = EditorialPick.objects.update_or_create(
            catalog_item=item,
            section_key=section_key,
            defaults={
                "curator_note": entry.get("curator_note", ""),
                "priority": int(entry.get("priority", idx + 1)),
                "starts_at": entry.get("starts_at") or now - timedelta(minutes=1),
                "ends_at": entry.get("ends_at"),
                "is_active": True,
            },
        )
        picks.append(pick)
    return picks


_READ_EVENTS = (UserSignal.EventType.VALID_READ, UserSignal.EventType.COMPLETION)
_WRITTEN_CONTENT = (CatalogItem.ContentKind.ARTICLE, CatalogItem.ContentKind.X_ARTICLE, CatalogItem.ContentKind.X_POST)
# A metadata row alone never certifies a reading. Full public text may
# instead be proven, at read time, by the reviewed first-party publication.
_COMPLETION_METADATA_RIGHTS = (CatalogItem.RightsState.METADATA_ONLY, CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL)


def _qualified_signals() -> QuerySet[UserSignal]:
    """Exclude legacy bare opens before limits, aggregation or ranking.

    Old URL opens and real reads shared the same dedup key. A missing dwell
    value proves neither reading nor disinterest and must not decide exposure.
    """
    written_completion = Q(
        event_type=UserSignal.EventType.COMPLETION, catalog_item__content_kind__in=_WRITTEN_CONTENT,
    )
    confirmed_body = Q(catalog_item__article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL) | Q(
        catalog_item__article__access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        published_body_verified=True,
        dwell_seconds__gte=MIN_VALID_DWELL_SECONDS,
    )
    return UserSignal.objects.filter(
        ~Q(event_type=UserSignal.EventType.VALID_READ) | Q(dwell_seconds__gte=MIN_VALID_DWELL_SECONDS),
        ~written_completion | confirmed_body,
        is_anomaly_flagged=False,
    )


def _recompute_platform_engagement(
    catalog_item: CatalogItem,
    *,
    now: datetime | None = None,
    min_unique_users: int = MIN_TRENDING_UNIQUE_USERS,
) -> None:
    """Recompute time-decayed Zone A engagement aggregates excluding anomaly-flagged bursts."""
    ts = now or timezone.now()
    cutoff_24h = ts - timedelta(hours=24)
    cutoff_7d = ts - timedelta(days=7)

    # Fetch the 7d window once as lightweight tuples; every 24h signal is a strict subset.
    signal_rows = list(
        _qualified_signals()
        .filter(catalog_item=catalog_item, created_at__gt=cutoff_7d, created_at__lte=ts)
        .values_list("user_id", "event_type", "created_at")
    )

    counts_24h: dict[str, set[UUID]] = {et: set() for et in EVENT_WEIGHTS}
    users_24h: set[UUID] = set()
    decayed_24h = 0.0

    counts_7d: dict[str, set[UUID]] = {et: set() for et in EVENT_WEIGHTS}
    users_7d: set[UUID] = set()
    decayed_7d = 0.0

    ln2 = math.log(2.0)
    for user_id, event_type, created_at in signal_rows:
        weight = EVENT_WEIGHTS.get(event_type, 1.0)
        age_hours = max(0.0, (ts - created_at).total_seconds() / 3600.0)

        users_7d.add(user_id)
        if event_type in counts_7d:
            counts_7d[event_type].add(user_id)
        decayed_7d += weight * math.exp(-ln2 * age_hours / 72.0)

        if created_at > cutoff_24h:
            users_24h.add(user_id)
            if event_type in counts_24h:
                counts_24h[event_type].add(user_id)
            decayed_24h += weight * math.exp(-ln2 * age_hours / 12.0)

    bucket_aggregates = (
        (PlatformEngagementSignal.WindowBucket.HOURS_24, counts_24h, users_24h, decayed_24h),
        (PlatformEngagementSignal.WindowBucket.DAYS_7, counts_7d, users_7d, decayed_7d),
    )
    for bucket, counts, unique_users, decayed_score in bucket_aggregates:
        PlatformEngagementSignal.objects.update_or_create(
            catalog_item=catalog_item,
            window_bucket=bucket,
            defaults={
                "unique_valid_reads": len(counts[UserSignal.EventType.VALID_READ]),
                "unique_completions": len(counts[UserSignal.EventType.COMPLETION]),
                "unique_favorites": len(counts[UserSignal.EventType.FAVORITE]),
                "unique_highlights": len(counts[UserSignal.EventType.HIGHLIGHT]),
                "unique_shares": len(counts[UserSignal.EventType.SHARE]),
                "unique_valid_listens": len(counts[UserSignal.EventType.VALID_LISTEN]),
                "decayed_score": round(decayed_score, 6),
                "meets_min_threshold": len(unique_users) >= min_unique_users,
                "computed_at": ts,
            },
        )


def _invalidate_user_snapshots(user: UserProfile | None) -> None:
    if user is None:
        return
    user_id_str = str(user.id)
    with _recent_snapshots_lock:
        stale_keys = [
            key
            for key, entry in _recent_snapshots.items()
            if entry[2] == user_id_str
        ]
        for key in stale_keys:
            _recent_snapshots.pop(key, None)
    DiscoverRecommendationSnapshot.objects.filter(user=user, is_invalidated=False).update(
        is_invalidated=True,
        updated_at=timezone.now(),
    )



@transaction.atomic
def record_published_reading_event(
    *, user: UserProfile, digest: str, event_type: str, dwell_seconds: int,
    session_id: UUID | None = None, occurred_at: datetime | None = None,
) -> bool:
    """Bind a single Worker-approved article to its canonical DB identity, not to the display id."""
    from apps.sync.service import append_published_session, lock_change_stream

    if (session_id is None) != (occurred_at is None):
        return False
    if (
        not re.fullmatch(r"[0-9a-f]{64}", digest)
        or event_type not in {UserSignal.EventType.VALID_READ, UserSignal.EventType.COMPLETION}
        or type(dwell_seconds) is not int
        or not MIN_VALID_DWELL_SECONDS <= dwell_seconds <= 86400
    ):
        return False
    if session_id is not None:
        lock_change_stream(user)
    try:
        # Lock only CatalogItem (never library_canonical_article) so popular
        # articles do not contend with catalog sync, extraction or library saves.
        item = _active_discover_base_qs().select_for_update(of=("self",)).get(
            url_hash=digest, article__url_hash=digest,
            article__access_state__in=[
                CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.METADATA_ONLY,
            ],
            content_kind__in=_WRITTEN_CONTENT, rights_state__in=_COMPLETION_METADATA_RIGHTS,
        )
    except CatalogItem.DoesNotExist:
        return False

    # A preview may have been saved or explicitly reset in the meantime.
    # Its Library status must then go through the normal revisioned command.
    if LibraryItem.objects.filter(user=user, article_id=item.article_id).exists():
        return False
    accepted = _record_engagement_event(
        user=user, catalog_item_id=item.id, event_type=event_type, dwell_seconds=dwell_seconds,
        published_body_verified=True, catalog_item=item,
    )
    if not accepted or session_id is None or occurred_at is None:
        return accepted
    if not append_published_session(
        user=user, article=item.article, session_id=session_id, occurred_at=occurred_at, duration=dwell_seconds,
        completed=event_type == UserSignal.EventType.COMPLETION,
    ):
        # Neither timeline nor engagement can get ahead of the other on failure.
        transaction.set_rollback(True)
        return False
    return True


def record_engagement_event(
    *,
    user: UserProfile,
    catalog_item_id: UUID,
    event_type: str,
    dwell_seconds: int | None = None,
    now: datetime | None = None,
    min_unique_users: int = MIN_TRENDING_UNIQUE_USERS,
) -> bool:
    """Record a deduplicated, bot-filtered Zone A engagement signal."""
    return _record_engagement_event(
        user=user, catalog_item_id=catalog_item_id, event_type=event_type, dwell_seconds=dwell_seconds,
        now=now, min_unique_users=min_unique_users, published_body_verified=False,
    )


def _record_engagement_event(
    *,
    published_body_verified: bool,
    user: UserProfile,
    catalog_item_id: UUID,
    event_type: str,
    dwell_seconds: int | None = None,
    now: datetime | None = None,
    min_unique_users: int = MIN_TRENDING_UNIQUE_USERS,
    catalog_item: CatalogItem | None = None,
) -> bool:
    """Only the internal, paired Worker receipt may certify a metadata-only row."""
    ts = now or timezone.now()
    if event_type not in EVENT_WEIGHTS:
        return False

    # "valid_read" is measured engagement, not a compatibility URL open.
    if event_type == UserSignal.EventType.VALID_READ and dwell_seconds is None:
        return False
    if (
        event_type in {UserSignal.EventType.VALID_READ, UserSignal.EventType.VALID_LISTEN}
        and dwell_seconds is not None
        and dwell_seconds < MIN_VALID_DWELL_SECONDS
    ):
        return False

    if catalog_item is not None:
        item = catalog_item
    else:
        try:
            item = CatalogItem.objects.select_related("article").get(
                id=catalog_item_id,
                is_dead_link=False,
                is_suppressed=False,
            )
        except CatalogItem.DoesNotExist:
            return False

    allowed_access_states = {
        CanonicalArticle.AccessState.PUBLIC_FULL,
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.METADATA_ONLY,
    }
    if (
        item.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
        or item.article.access_state not in allowed_access_states
    ):
        return False
    if event_type == UserSignal.EventType.COMPLETION and item.content_kind in _WRITTEN_CONTENT:
        if (
            item.article.owner_user_id is not None
            or not (
                item.article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
                or (published_body_verified and item.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY)
            )
            or item.rights_state not in _COMPLETION_METADATA_RIGHTS
        ):
            return False

    # Bot / burst anomaly detection
    burst_cutoff = ts - timedelta(seconds=BOT_BURST_WINDOW_SECONDS)
    recent_count = UserSignal.objects.filter(user=user, created_at__gte=burst_cutoff).count()
    is_anomaly = recent_count >= BOT_BURST_MAX_EVENTS

    with transaction.atomic():
        signal, created = UserSignal.objects.get_or_create(
            user=user,
            catalog_item=item,
            event_type=event_type,
            defaults={
                "dwell_seconds": dwell_seconds,
                "is_anomaly_flagged": is_anomaly,
                "published_body_verified": True if published_body_verified and not is_anomaly else None,
                "created_at": ts,
            },
        )
        changed = created
        if not created and not is_anomaly and event_type == UserSignal.EventType.VALID_READ:
            # Compare-and-set on the exact existing key. Only one measured
            # delivery may upgrade a legacy tap; later retries do not refresh it.
            changed = bool(UserSignal.objects.filter(
                Q(dwell_seconds__isnull=True) | Q(dwell_seconds__lt=MIN_VALID_DWELL_SECONDS),
                pk=signal.pk, user=user, catalog_item=item, event_type=event_type,
                created_at__lte=ts, is_anomaly_flagged=False,
            ).update(dwell_seconds=dwell_seconds, created_at=ts))
        if not created and not is_anomaly and published_body_verified and not signal.is_anomaly_flagged:
            # New positive proof, never the age or shape of a historical
            # signal, may certify this key. Do not bump time on a replay.
            certified = UserSignal.objects.filter(
                pk=signal.pk, user=user, catalog_item=item, event_type=event_type,
                published_body_verified__isnull=True, is_anomaly_flagged=False, created_at__lte=ts,
            ).update(published_body_verified=True, dwell_seconds=dwell_seconds)
            changed = changed or bool(certified)
        if changed and not is_anomaly:
            _recompute_platform_engagement(item, now=ts, min_unique_users=min_unique_users)
            UserPreference.objects.get_or_create(user=user)
            _invalidate_user_snapshots(user)

    return not is_anomaly and not signal.is_anomaly_flagged


_POSITIVE_URL_SIGNAL_EVENT_TYPES: dict[str, str] = {
    "save": UserSignal.EventType.FAVORITE,
    "thumbs_up": UserSignal.EventType.FAVORITE,
}
_NEGATIVE_URL_SIGNALS = {"thumbs_down", "dismiss"}
_UNDO_URL_SIGNALS = {"undo_not_interested"}


def record_discover_url_signal(
    *,
    user: UserProfile,
    item_url: str,
    signal: str,
    dwell_seconds: int | None = None,
    now: datetime | None = None,
    occurred_at: datetime | None = None,
) -> bool:
    """Record an Edge Discover URL signal against the canonical PostgreSQL catalog item."""
    normalized_signal = signal.strip().lower()
    if (
        normalized_signal != "open"
        and normalized_signal not in _POSITIVE_URL_SIGNAL_EVENT_TYPES
        and normalized_signal not in _NEGATIVE_URL_SIGNALS
        and normalized_signal not in _UNDO_URL_SIGNALS
    ):
        return False
    try:
        canonical_url = assert_safe_public_url(item_url, resolve_dns=False)
        _, url_hash = canonicalize_url(canonical_url)
    except UnsafeURLError:
        return False

    item = (
        CatalogItem.objects.select_related("article")
        .filter(
            article__url_hash=url_hash,
            is_dead_link=False,
            is_suppressed=False,
        )
        .first()
    )
    if item is None:
        return False

    if normalized_signal == "open":
        # Acknowledge known public URLs to drain old replication queues. The
        # signal is still a weak Edge tap: this endpoint has no dwell evidence.
        return (
            item.article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
            and item.article.owner_user_id is None
        )

    if normalized_signal in _NEGATIVE_URL_SIGNALS:
        return submit_feedback(
            user=user,
            action="not_interested",
            target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
            target_value=str(item.id),
            event_at=occurred_at or now,
        )
    if normalized_signal in _UNDO_URL_SIGNALS:
        return submit_feedback(
            user=user,
            action="undo_not_interested",
            target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
            target_value=str(item.id),
            event_at=occurred_at or now,
        )

    return record_engagement_event(
        user=user,
        catalog_item_id=item.id,
        event_type=_POSITIVE_URL_SIGNAL_EVENT_TYPES[normalized_signal],
        dwell_seconds=dwell_seconds,
        now=now,
    )


def get_or_create_preferences(user: UserProfile) -> UserPreference:
    pref, _ = UserPreference.objects.get_or_create(user=user)
    return pref


def get_dismissed_article_urls(
    user: UserProfile | None,
    *,
    dismissed_article_ids: Collection[str] | None = None,
) -> list[str]:
    """Resolve canonical URLs for article-level Discover dismissals stored as catalog/article UUIDs."""
    if user is None:
        return []
    if dismissed_article_ids is None:
        raw_values = list(
            UserDiscoveryFeedback.objects.filter(
                user=user,
                target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
                feedback_kind="not_interested",
            ).values_list("target_value", flat=True)
        )
    else:
        raw_values = list(dismissed_article_ids)
    uuid_values: list[UUID] = []
    for raw in raw_values:
        try:
            uuid_values.append(UUID(str(raw)))
        except (TypeError, ValueError):
            continue
    if not uuid_values:
        return []
    return list(
        CatalogItem.objects.filter(Q(id__in=uuid_values) | Q(article_id__in=uuid_values)).values_list(
            "canonical_url", flat=True
        )
    )


def get_dismissed_counts(user: UserProfile) -> dict[str, int]:
    counts = {"articles": 0, "authors": 0, "sources": 0, "topics": 0}
    mapping = {
        UserDiscoveryFeedback.TargetType.ARTICLE: "articles",
        UserDiscoveryFeedback.TargetType.AUTHOR: "authors",
        UserDiscoveryFeedback.TargetType.SOURCE: "sources",
        UserDiscoveryFeedback.TargetType.TOPIC: "topics",
    }
    for fb in UserDiscoveryFeedback.objects.filter(user=user, feedback_kind="not_interested"):
        key = mapping.get(fb.target_type)
        if key:
            counts[key] += 1
    return counts


def update_preferences(
    user: UserProfile,
    *,
    personalization_enabled: bool | None = None,
    preferred_topics: list[str] | None = None,
) -> UserPreference:
    pref = get_or_create_preferences(user)
    updated: list[str] = []
    if personalization_enabled is not None:
        pref.personalization_enabled = personalization_enabled
        updated.append("personalization_enabled")
    if preferred_topics is not None:
        pref.preferred_topics = normalize_topics(preferred_topics)[:20]
        updated.append("preferred_topics")
    if updated:
        pref.save(update_fields=[*updated, "updated_at"])
        _invalidate_user_snapshots(user)
    return pref


def submit_feedback(
    *,
    user: UserProfile,
    action: str,
    target_type: str,
    target_value: str,
    event_at: datetime | None = None,
) -> bool:
    """Apply ordered 'Not Interested' feedback idempotently, preserving undo tombstones."""
    clean_value = target_value.strip()
    if target_type == UserDiscoveryFeedback.TargetType.AUTHOR:
        clean_value = author_slug(clean_value)
    elif target_type == UserDiscoveryFeedback.TargetType.TOPIC:
        clean_value = slugify_token(clean_value)
    elif target_type == UserDiscoveryFeedback.TargetType.SOURCE:
        clean_value = clean_value.lower()

    if action not in {"not_interested", "undo_not_interested"}:
        raise ValueError(f"Unsupported feedback action: {action}")

    occurred_at = event_at or timezone.now()
    with transaction.atomic():
        feedback, created = UserDiscoveryFeedback.objects.get_or_create(
            user=user,
            target_type=target_type,
            target_value=clean_value,
            defaults={"feedback_kind": action, "event_at": occurred_at},
        )
        if not created:
            # Serialize check-and-update on the canonical row. Without the row lock, two
            # at-least-once deliveries can both pass the timestamp check against the old row
            # and then write back in the wrong commit order.
            feedback = UserDiscoveryFeedback.objects.select_for_update().get(pk=feedback.pk)
            if feedback.event_at is not None:
                stale = occurred_at < feedback.event_at
                if (
                    occurred_at == feedback.event_at
                    and action == "not_interested"
                    and feedback.feedback_kind == "undo_not_interested"
                ):
                    # iOS timestamps may only have second precision. A corrective undo wins an
                    # otherwise ambiguous tie over a dismissal retry rather than re-hiding the card.
                    stale = True
                if stale:
                    return True
            if feedback.feedback_kind != action or feedback.event_at != occurred_at:
                feedback.feedback_kind = action
                feedback.event_at = occurred_at
                feedback.save(update_fields=["feedback_kind", "event_at", "updated_at"])
    _invalidate_user_snapshots(user)
    return True


def reset_personalization(user: UserProfile, scope: str) -> UserPreference:
    """Clear personalization history and/or dismissals without touching LibraryItems."""
    pref = get_or_create_preferences(user)
    now = timezone.now()
    with transaction.atomic():
        if scope in {"history", "all"}:
            pref.last_reset_at = now
            pref.save(update_fields=["last_reset_at", "updated_at"])
        if scope in {"dismissals", "all"}:
            UserDiscoveryFeedback.objects.filter(user=user).delete()
        _invalidate_user_snapshots(user)
    return pref


@dataclass
class _SuppressionFilter:
    articles: set[str]
    authors: set[str]
    sources: set[str]
    topics: set[str]

    def is_suppressed(self, item: CatalogItem) -> bool:
        if (
            item.is_dead_link
            or item.is_suppressed
            or item.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
            or item.canonical_duplicate_of_id is not None
            or item.rights_state == CatalogItem.RightsState.WITHDRAWN
            or is_non_essay_discover_candidate(
                title=item.title,
                summary=item.summary,
                canonical_url=item.canonical_url,
                content_kind=item.content_kind,
            )
        ):
            return True
        if str(item.id) in self.articles or str(item.article_id) in self.articles:
            return True
        if item.source_domain.lower() in self.sources:
            return True
        for author in normalize_authors(item.authors):
            if author_slug_aliases(author["name"]) & self.authors:
                return True
        for topic in item.topics or []:
            if slugify_token(str(topic)) in self.topics:
                return True
        return False


def _load_suppression_filter(user: UserProfile | None) -> _SuppressionFilter:
    if user is None:
        return _SuppressionFilter(set(), set(), set(), set())
    articles: set[str] = set()
    authors: set[str] = set()
    sources: set[str] = set()
    topics: set[str] = set()
    for target_type, target_value in UserDiscoveryFeedback.objects.filter(
        user=user, feedback_kind="not_interested"
    ).values_list("target_type", "target_value"):
        if target_type == UserDiscoveryFeedback.TargetType.ARTICLE:
            articles.add(target_value)
        elif target_type == UserDiscoveryFeedback.TargetType.AUTHOR:
            authors.add(target_value)
        elif target_type == UserDiscoveryFeedback.TargetType.SOURCE:
            sources.add(target_value)
        elif target_type == UserDiscoveryFeedback.TargetType.TOPIC:
            topics.add(target_value)
    return _SuppressionFilter(articles, authors, sources, topics)


def _diversified_windows(
    candidates: list[tuple[CatalogItem, dict[str, Any]]],
    limit: int,
) -> list[list[tuple[CatalogItem, dict[str, Any]]]]:
    """Place each story in its earliest available window, never drop overflow."""
    windows: list[list[tuple[CatalogItem, dict[str, Any]]]] = []
    latest: dict[tuple[str, str], tuple[int, int]] = {}
    seen: set[UUID] = set()
    first_open = 0
    for item, reason in candidates:
        if item.article_id in seen:
            continue
        seen.add(item.article_id)
        buckets = [("source", item.source_domain.lower())]
        if item.authors:
            first = item.authors[0]
            author = first.get("slug") if isinstance(first, dict) else slugify_token(str(first))
            if author:
                buckets.append(("author", author))
        index = first_open
        for bucket in buckets:
            previous, count = latest.get(bucket, (0, 0))
            index = max(index, previous + int(count == MAX_PER_DOMAIN_OR_AUTHOR))
        while index < len(windows) and len(windows[index]) == limit:
            index += 1
        if index == len(windows):
            windows.append([])
        windows[index].append((item, reason))
        for bucket in buckets:
            previous, count = latest.get(bucket, (0, 0))
            latest[bucket] = index, 1 + (count if previous == index else 0)
        while first_open < len(windows) and len(windows[first_open]) == limit:
            first_open += 1
    return windows


def _lookup_card_translations(
    item_ids: list[UUID], preferred_lang: str | None
) -> dict[UUID, dict[str, str | None]]:
    """Optionally attach cached DiscoverCardTranslation metadata without hard coupling."""
    if not preferred_lang or not item_ids:
        return {}
    try:
        from apps.translation.models import DiscoverCardTranslation

        rows = DiscoverCardTranslation.objects.filter(
            catalog_item_id__in=item_ids,
            target_lang=preferred_lang,
        ).order_by("-content_version")
        result: dict[UUID, dict[str, str | None]] = {}
        for row in rows:
            if row.catalog_item_id not in result:
                result[row.catalog_item_id] = {
                    "translated_title": row.translated_title,
                    "translated_summary": row.translated_summary,
                    "translation_disclosure": row.disclosure_label,
                }
        return result
    except (ImportError, LookupError, ValueError):
        return {}


def _lookup_card_authors(
    items: list[CatalogItem],
) -> dict[tuple[str, str], tuple[UUID, str | None]]:
    """Batch-hydrate (normalized_author_name, source_domain) -> (author_id, avatar_url).

    Strictly enforces cross-author isolation: matches exact `(normalized_name, primary_domain)`,
    verified `AuthorIdentity(domain, author__normalized_name)`, personal website host match, or
    an unambiguous non-conflicting domainless `AuthorProfile`. NEVER falls back to bare domain!
    """
    if not items:
        return {}

    pairs: set[tuple[str, str]] = set()
    names: set[str] = set()
    domains: set[str] = set()
    for item in items:
        card_domain = normalize_domain(item.source_domain)
        for entry in normalize_authors(item.authors):
            norm_name = normalize_author_name(entry["name"])
            if norm_name:
                pairs.add((norm_name, card_domain))
                names.add(norm_name)
                if card_domain:
                    domains.add(card_domain)

    if not pairs:
        return {}

    profiles = list(
        AuthorProfile.objects.filter(normalized_name__in=names).only(
            "id",
            "normalized_name",
            "primary_domain",
            "personal_website",
            "avatar_r2_key",
            "avatar_source_url",
            "identity_conflict",
        )
    )
    if not profiles:
        return {}

    profiles_by_id: dict[UUID, AuthorProfile] = {}
    by_name_domain: dict[tuple[str, str], AuthorProfile] = {}
    by_name_personal: dict[tuple[str, str], AuthorProfile] = {}
    by_name_all: dict[str, list[AuthorProfile]] = {}

    for prof in profiles:
        profiles_by_id[prof.id] = prof
        by_name_all.setdefault(prof.normalized_name, []).append(prof)
        if prof.primary_domain:
            by_name_domain.setdefault((prof.normalized_name, prof.primary_domain), prof)
        personal_host = normalize_domain(prof.personal_website)
        if personal_host:
            by_name_personal.setdefault((prof.normalized_name, personal_host), prof)

    by_identity: dict[tuple[str, str], AuthorProfile] = {}
    if domains:
        unmatched_identity_names: set[str] = set()
        unmatched_identity_domains: set[str] = set()
        for norm_name, card_domain in pairs:
            if (
                card_domain
                and norm_name in by_name_all
                and (norm_name, card_domain) not in by_name_domain
            ):
                unmatched_identity_names.add(norm_name)
                unmatched_identity_domains.add(card_domain)
        if unmatched_identity_names:
            candidate_author_ids = [
                prof.id
                for norm_name in unmatched_identity_names
                for prof in by_name_all[norm_name]
            ]
            for author_id, ident_domain in AuthorIdentity.objects.filter(
                author_id__in=candidate_author_ids,
                domain__in=unmatched_identity_domains,
            ).values_list("author_id", "domain"):
                prof = profiles_by_id.get(author_id)
                if prof is not None:
                    by_identity.setdefault((prof.normalized_name, ident_domain), prof)

    resolved: dict[tuple[str, str], tuple[UUID, str | None]] = {}
    for norm_name, card_domain in pairs:
        matched: AuthorProfile | None = None
        if card_domain:
            matched = (
                by_name_domain.get((norm_name, card_domain))
                or by_identity.get((norm_name, card_domain))
                or by_name_personal.get((norm_name, card_domain))
            )
        if matched is None:
            candidates = by_name_all.get(norm_name, [])
            if (
                len(candidates) == 1
                and not candidates[0].identity_conflict
                and not candidates[0].primary_domain
            ):
                matched = candidates[0]
        if matched is not None:
            resolved[(norm_name, card_domain)] = (matched.id, resolve_author_avatar_url(matched))

    return resolved


def _serialize_card(
    item: CatalogItem,
    reason: dict[str, Any],
    *,
    saved_article_ids: set[UUID],
    translations: dict[UUID, dict[str, str | None]],
    preferred_lang: str | None,
    author_lookup: dict[tuple[str, str], tuple[UUID, str | None]] | None = None,
) -> dict[str, Any]:
    trans = translations.get(item.id)
    should_attach_trans = (
        trans is not None
        and preferred_lang is not None
        and item.detected_language.lower() != preferred_lang.lower()
    )
    card_domain = normalize_domain(item.source_domain)
    hydrated_authors: list[dict[str, Any]] = []
    primary_author_id: UUID | None = None
    author_avatar_url: str | None = None
    for idx, author_entry in enumerate(normalize_authors(item.authors)):
        matched = (
            author_lookup.get((normalize_author_name(author_entry["name"]), card_domain))
            if author_lookup
            else None
        )
        a_id = matched[0] if matched is not None else None
        a_avatar = matched[1] if matched is not None else None
        hydrated_authors.append(
            {
                "name": author_entry["name"],
                "slug": author_entry["slug"],
                "author_id": a_id,
                "avatar_url": a_avatar,
            }
        )
        if idx == 0:
            primary_author_id = a_id
            author_avatar_url = a_avatar
        else:
            if primary_author_id is None and a_id is not None:
                primary_author_id = a_id
            if author_avatar_url is None and a_avatar is not None:
                author_avatar_url = a_avatar

    return {
        "catalog_item_id": item.id,
        "article_id": item.article_id,
        "canonical_url": item.canonical_url,
        "title": item.title,
        "summary": item.summary,
        "translated_title": trans["translated_title"] if should_attach_trans else None,
        "translated_summary": trans["translated_summary"] if should_attach_trans else None,
        "translation_disclosure": trans["translation_disclosure"] if should_attach_trans else None,
        "authors": hydrated_authors,
        "primary_author_id": primary_author_id,
        "author_avatar_url": author_avatar_url,
        "source_name": item.source_name,
        "source_domain": item.source_domain,
        "cover_image_url": item.cover_image_url,
        "detected_language": item.detected_language,
        "topics": list(item.topics or []),
        "reading_time_minutes": item.reading_time_minutes,
        "published_at": item.published_at,
        "content_kind": item.content_kind,
        "audio_enclosure_url": item.audio_enclosure_url or None,
        "duration_seconds": item.duration_seconds,
        "reason": reason,
        "is_saved": item.article_id in saved_article_ids,
    }


def _reader_signals(user: UserProfile) -> QuerySet[UserSignal]:
    # Explicit Mark Unread takes precedence over old read-derived ranking
    # suppression. Keep aggregate observations and explicit dismissals intact.
    reset = LibraryItem.objects.filter(
        user=user,
        article_id=OuterRef("catalog_item__article_id"),
        read_revision__gt=0,
        read_completed=False,
    )
    return _qualified_signals().filter(user=user).exclude(
        Exists(reset), event_type__in=_READ_EVENTS,
    )


_DEFERRED_CATALOG_CARD_FIELDS: tuple[str, ...] = (
    "url_hash",
    "source_id",
    "quality_score_source",
    "rights_basis",
    "content_hash",
    "content_version",
    "external_guid",
    "event_cluster_id",
    "is_timeless_classic",
    "last_checked_at",
    "created_at",
    "updated_at",
)


def _get_user_recent_signals(user: UserProfile, pref: UserPreference) -> list[UserSignal]:
    if not pref.personalization_enabled:
        return []
    qs = (
        _reader_signals(user)
        .select_related("catalog_item")
        .defer(*(f"catalog_item__{field}" for field in _DEFERRED_CATALOG_CARD_FIELDS))
        .filter(
            Exists(_active_discover_base_qs().select_related(None).filter(pk=OuterRef("catalog_item_id"))),
        )
    )
    if pref.last_reset_at is not None:
        qs = qs.filter(created_at__gt=pref.last_reset_at)
    return list(qs.order_by("-created_at", "-pk")[:50])


STAGE1_RECALL_LIMIT = 100
SQL_BOUNDED_RECALL_LIMIT = 150
_LEXICAL_TOKEN_RE = re.compile(r"[a-z0-9\u4e00-\u9fff]{2,}")
_LEXICAL_STOPWORDS = frozenset(
    {
        "the", "and", "for", "that", "with", "from", "this", "into", "about", "what",
        "how", "why", "are", "you", "your", "its", "our", "their", "was", "were",
        "will", "would", "can", "could", "has", "have", "had", "not", "or", "but",
        "all", "new",
    }
)


def _tokenize_text(text: str) -> set[str]:
    return {t for t in _LEXICAL_TOKEN_RE.findall((text or "").lower()) if t not in _LEXICAL_STOPWORDS}


@dataclass(frozen=True)
class BM25RecallHit:
    """Bounded managed-BM25 lexical recall hit with normalized relevance evidence."""

    item: CatalogItem
    relative_score: float
    evidence: str


def _ordered_lexical_query_terms(texts: list[str], max_terms: int = 8) -> list[str]:
    """Build a bounded, TINQL-safe OR term list from internal interest/anchor evidence."""
    terms: list[str] = []
    seen: set[str] = set()
    for text in texts:
        for token in _LEXICAL_TOKEN_RE.findall((text or "").lower()):
            if token in _LEXICAL_STOPWORDS or token in seen:
                continue
            seen.add(token)
            terms.append(token)
            if len(terms) >= max_terms:
                return terms
    return terms


def _build_tinql_query(terms: list[str]) -> str:
    """Build a precision-conscious TINQL query from pre-sanitized lowercase terms."""
    # Explicit ^1.0 boosts preserve dense-but-valid query terms in TIN scoring without changing
    # their relative weights; unboosted dense terms are elided from tin.score by design.
    boosted_terms = [f"{term}^1.0" for term in terms]
    if len(boosted_terms) >= 3:
        return f"AT LEAST 2 OF [{' '.join(boosted_terms)}]"
    return " OR ".join(boosted_terms)


def _tin_index_rows_ready(rows: list[tuple[str, bool, bool]]) -> bool:
    states = {name: (valid, ready) for name, valid, ready in rows}
    return all(
        states.get(name) == (True, True)
        for name in ("discovery_catalog_title_tin", "discovery_catalog_summary_tin")
    )


_TIN_INDEXES_CACHE_TTL_SECONDS = 300.0
_tin_indexes_cache_lock = threading.Lock()
_tin_indexes_cache: dict[tuple[str, str], tuple[float, bool]] = {}

_SNAPSHOT_FRESH_TTL_SECONDS = 300.0
_SNAPSHOT_CACHE_MAX_ENTRIES = 2048
_recent_snapshots_lock = threading.Lock()
_recent_snapshots: dict[tuple[str, str], tuple[float, datetime, str | None, tuple[Any, ...]]] = {}


def _clear_discover_perf_caches() -> None:
    """Clear process-local Discover query caches (used by tests and explicit resets)."""
    with _tin_indexes_cache_lock:
        _tin_indexes_cache.clear()
    with _recent_snapshots_lock:
        _recent_snapshots.clear()


def _tin_indexes_available() -> bool:
    vendor = connection.vendor
    if vendor != "postgresql":
        return False
    cache_key = (connection.alias, vendor)
    now_mono = time.monotonic()
    with _tin_indexes_cache_lock:
        cached = _tin_indexes_cache.get(cache_key)
        if cached is not None and now_mono < cached[0]:
            return cached[1]
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT cls.relname, idx.indisvalid, idx.indisready "
                "FROM pg_class cls "
                "JOIN pg_namespace ns ON ns.oid = cls.relnamespace "
                "JOIN pg_index idx ON idx.indexrelid = cls.oid "
                "WHERE ns.nspname = 'public' "
                "AND cls.relname IN ('discovery_catalog_title_tin', 'discovery_catalog_summary_tin')"
            )
            rows = cursor.fetchall()
    except DatabaseError:
        return False
    available = _tin_index_rows_ready(rows)
    with _tin_indexes_cache_lock:
        _tin_indexes_cache[cache_key] = (
            time.monotonic() + _TIN_INDEXES_CACHE_TTL_SECONDS,
            available,
        )
    return available


def _bm25_candidate_recall(
    *,
    base_qs: QuerySet[CatalogItem],
    query_texts: list[str],
    exclude_ids: set[UUID],
    suppression: _SuppressionFilter,
    limit: int = SQL_BOUNDED_RECALL_LIMIT,
    reader: UserProfile | None = None,
    known_items: dict[UUID, CatalogItem] | None = None,
    hydrate_qs: QuerySet[CatalogItem] | None = None,
) -> list[BM25RecallHit]:
    """Recall qualified historical catalog rows through PlanetScale TIN BM25 (managed inverted index).

    TIN is intentionally unavailable in plain local PostgreSQL/SQLite test databases unless the
    TIN-compatible Lead extension is installed. In those environments Discover degrades to the
    indexed SQL recall channels, exactly as it must if the managed index is unavailable.
    """
    terms = _ordered_lexical_query_terms(query_texts)
    if not terms or not _tin_indexes_available():
        return []
    tinql = _build_tinql_query(terms)
    raw_limit = max(1, min(250, limit * 2))
    sql_parts = [
        """
        SELECT c.id,
               tin.score(c.ctid) AS bm25_score,
               tin.score(c.ctid) / NULLIF(tin.max_score(c.ctid), 0) AS bm25_relative
        FROM discovery_catalog_item c
        JOIN library_canonical_article a ON a.id = c.article_id
        WHERE ((c.title ==> %s) OR (c.summary ==> %s))
          AND c.is_dead_link = FALSE
          AND c.is_suppressed = FALSE
          AND c.canonical_duplicate_of_id IS NULL
          AND c.triage_action = 'pass'
          AND c.rights_state IN ('metadata_only', 'public_or_licensed_full', 'partial_preview')
          AND (c.source_id IS NULL OR EXISTS (
              SELECT 1 FROM discovery_source src
              WHERE src.id = c.source_id AND src.is_active AND NOT src.is_withdrawn
          ))
          AND a.owner_user_id IS NULL
          AND a.visibility_zone = 'public'
          AND a.access_state IN ('public_full', 'paywall_preview', 'metadata_only')
        """
    ]
    params: list[Any] = [tinql, tinql]
    if reader is not None:
        sql_parts.append(
            """
          AND NOT EXISTS (
              SELECT 1 FROM library_item li
              WHERE li.user_id = %s AND li.article_id = c.article_id
                AND COALESCE(li.read_completed, li.progress_ratio = 1.0)
          )
          AND NOT EXISTS (
              SELECT 1 FROM discovery_engagement_dedup e
              WHERE e.user_id = %s AND e.catalog_item_id = c.id
                AND e.event_type = 'completion' AND NOT e.is_anomaly_flagged
                AND c.content_kind IN ('article', 'x_article', 'x_post')
                AND c.rights_state IN ('metadata_only', 'public_or_licensed_full')
                AND (
                    a.access_state = 'public_full'
                    OR (
                        a.access_state = 'metadata_only'
                        AND e.published_body_verified = TRUE
                        AND e.dwell_seconds >= %s
                    )
                )
                AND NOT EXISTS (
                    SELECT 1 FROM library_item reset_item
                    WHERE reset_item.user_id = e.user_id AND reset_item.article_id = c.article_id
                      AND reset_item.read_revision > 0 AND reset_item.read_completed = FALSE
                )
          )
            """
        )
        params.extend([reader.id, reader.id, MIN_VALID_DWELL_SECONDS])
    sql_parts.append("ORDER BY bm25_score DESC, c.id LIMIT %s")
    params.append(raw_limit)
    try:
        with connection.cursor() as cursor:
            cursor.execute("\n".join(sql_parts), params)
            rows = cursor.fetchall()
    except DatabaseError as exc:
        logger.warning(
            "Discover BM25 recall unavailable; falling back to indexed SQL recall: %s", type(exc).__name__
        )
        return []

    ids = [row[0] for row in rows if row[0] not in exclude_ids]
    if not ids:
        return []
    items_by_id: dict[UUID, CatalogItem] = {}
    missing_ids: list[UUID] = []
    for item_id in ids:
        existing = known_items.get(item_id) if known_items is not None else None
        if existing is not None:
            items_by_id[item_id] = existing
        else:
            missing_ids.append(item_id)
    if missing_ids:
        hydration_source = hydrate_qs if hydrate_qs is not None else base_qs
        for item in hydration_source.filter(id__in=missing_ids)[:250]:
            items_by_id[item.id] = item
            if known_items is not None:
                known_items[item.id] = item
    hits: list[BM25RecallHit] = []
    for item_id, _raw_score, relative_score in rows:
        item = items_by_id.get(item_id)
        if item is None or item.id in exclude_ids or suppression.is_suppressed(item):
            continue
        hits.append(
            BM25RecallHit(
                item=item,
                relative_score=max(0.0, min(1.0, float(relative_score or 0.0))),
                evidence="bm25_title_summary",
            )
        )
        if len(hits) >= max(1, min(limit, 150)):
            break
    return hits


def _merge_recall_items(
    bounded_pool: list[CatalogItem], bm25_hits: list[BM25RecallHit]
) -> list[CatalogItem]:
    """Union bounded SQL and BM25 recall channels without unbounded scans or duplicate candidates."""
    merged: list[CatalogItem] = []
    seen: set[UUID] = set()
    for item in bounded_pool:
        if item.id not in seen:
            seen.add(item.id)
            merged.append(item)
    for hit in bm25_hits:
        if hit.item.id not in seen:
            seen.add(hit.item.id)
            merged.append(hit.item)
    return merged


def _completion_keys(user: UserProfile, *, url_hashes: list[str] | None = None) -> QuerySet:
    """One actor's written completions plus saved-item facts, never all users or all stories.

    A measured open may inform ranking but is NOT a completion. Restrict
    each side to the requested public window before projecting URL keys.
    SQL membership and the caller's set both tolerate duplicate facts.
    """
    saved = LibraryItem.objects.filter(
        completed_items(), user=user, article__owner_user__isnull=True,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    ).order_by()
    finished = _reader_signals(user).filter(
        event_type=UserSignal.EventType.COMPLETION,
        catalog_item__content_kind__in=_WRITTEN_CONTENT,
        catalog_item__rights_state__in=_COMPLETION_METADATA_RIGHTS,
        catalog_item__article__owner_user__isnull=True,
        catalog_item__article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    ).order_by()
    if url_hashes is not None:
        saved = saved.filter(article__url_hash__in=url_hashes)
        finished = finished.filter(catalog_item__article__url_hash__in=url_hashes)
        return saved.values_list("article__url_hash", flat=True).union(
            finished.values_list("catalog_item__article__url_hash", flat=True), all=True,
        )
    return saved.values_list("article_id", flat=True).union(
        finished.values_list("catalog_item__article_id", flat=True), all=True,
    )


def completed_window_positions(user: UserProfile, window: str) -> str | None:
    """Return only the overlap with this request's bounded public shortlist."""
    if not window or len(window) > 96 * 65 - 1:
        return None
    keys = window.split(",")
    if len(set(keys)) != len(keys) or not all(re.fullmatch(r"[0-9a-f]{64}", key) for key in keys):
        return None
    matches = set(
        _completion_keys(user, url_hashes=keys)
    )
    return ",".join(str(index) for index, key in enumerate(keys) if key in matches)


def _public_discover_base_without_triage() -> QuerySet[CatalogItem]:
    """Shared Zone A public catalog base prior to triage action narrowing."""
    rows = CatalogItem.objects.select_related("article").filter(
        Q(source__isnull=True) | Q(source__is_active=True, source__is_withdrawn=False),
        article__owner_user__isnull=True,
        rights_state__in=[
            CatalogItem.RightsState.METADATA_ONLY,
            CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
            CatalogItem.RightsState.PARTIAL_PREVIEW,
        ],
        is_dead_link=False,
        is_suppressed=False,
        canonical_duplicate_of__isnull=True,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        article__access_state__in=[
            CanonicalArticle.AccessState.PUBLIC_FULL,
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.METADATA_ONLY,
        ],
    )
    return exclude_owner_paywall_domains(rows)


def _public_discover_inventory_qs() -> QuerySet[CatalogItem]:
    """Public metadata for review. Pending review is NOT permission to display a card."""
    return _public_discover_base_without_triage().filter(
        triage_action__in=[
            CatalogItem.TriageAction.PASS,
            CatalogItem.TriageAction.DOWNRANK,
            CatalogItem.TriageAction.UNCERTAIN,
        ],
    )


def _active_discover_base_qs() -> QuerySet[CatalogItem]:
    """Only affirmative triage participates in serving, including thin and historical rails.

    This is the public metadata boundary. The reading publication still requires
    current editorial evidence, body authorization and expiry checks.
    """
    return _public_discover_base_without_triage().filter(triage_action=CatalogItem.TriageAction.PASS)


def _exclude_completed_for_user(
    qs: QuerySet[CatalogItem],
    user: UserProfile,
) -> QuerySet[CatalogItem]:
    """Exclude this reader's completed stories via index-backed NOT EXISTS anti-joins.

    Equivalent to `exclude(article_id__in=_completion_keys(user))` on any `CatalogItem`
    queryset already filtered to public ownerless Zone A articles (since `CatalogItem.article`
    is a OneToOneField), while avoiding a nested 5-table `NOT IN (UNION ALL)` subplan.
    """
    saved_completed = LibraryItem.objects.filter(
        completed_items(),
        user=user,
        article_id=OuterRef("article_id"),
    )
    finished_signal = _reader_signals(user).filter(
        event_type=UserSignal.EventType.COMPLETION,
        catalog_item_id=OuterRef("pk"),
        catalog_item__content_kind__in=_WRITTEN_CONTENT,
        catalog_item__rights_state__in=_COMPLETION_METADATA_RIGHTS,
    )
    return qs.filter(~Exists(saved_completed), ~Exists(finished_signal))


_JSON_METADATA_RECENT_WINDOW_DAYS = 21


def _build_bounded_dated_undated_pg_sql(
    qs: QuerySet[CatalogItem],
    *,
    bounded_limit: int,
    compiler_conn: Any = None,
) -> tuple[str, list[Any]]:
    """Compile a single PostgreSQL CTE + UNION ALL query for top-N dated + undated rows.

    When `dated` already reaches `bounded_limit` rows, any undated row with `discovered_at`
    older than `MIN(published_at)` from `dated` cannot survive the top-N merge, so the
    `undated` branch stops its `discovered_at` backward index scan at that cutoff instead
    of walking the entire catalog table.
    """
    conn = compiler_conn or connection
    raw_qs = qs.select_related(None)
    dated_qs = raw_qs.filter(published_at__isnull=False).order_by("-published_at", "-discovered_at")[
        :bounded_limit
    ]
    undated_qs = (
        raw_qs.filter(published_at__isnull=True)
        .filter(
            discovered_at__gte=RawSQL(
                "(SELECT CASE WHEN COUNT(*) < %s OR MIN(published_at) IS NULL THEN '-infinity'::timestamptz ELSE MIN(published_at) END FROM dated)",
                [bounded_limit],
            )
        )
        .order_by("-discovered_at")[:bounded_limit]
    )
    dated_sql, dated_params = conn.ops.compiler("SQLCompiler")(dated_qs.query, conn, None).as_sql()
    undated_sql, undated_params = conn.ops.compiler("SQLCompiler")(undated_qs.query, conn, None).as_sql()
    sql = f"WITH dated AS MATERIALIZED ({dated_sql}) (SELECT * FROM dated) UNION ALL ({undated_sql})"
    return sql, [*dated_params, *undated_params]


def _build_progressive_cutoff_pg_sql(
    qs: QuerySet[CatalogItem],
    *,
    bounded_limit: int,
    window_raw_limit: int,
    cutoff: datetime,
    compiler_conn: Any = None,
) -> tuple[str, list[Any]]:
    """Compile a single-round-trip PostgreSQL 21-day fast-window + InitPlan historical fallback query.

    When `recent_dated` + `recent_undated` reaches `window_raw_limit` items within the recent
    window, PostgreSQL short-circuits `older_dated` and `older_undated` via InitPlan
    (`COUNT < window_raw_limit` = false) with zero historical scans. Otherwise both recent and
    historical partitions return in the same single SQL query (preserving query budget & ADR-0291).
    """
    conn = compiler_conn or connection
    raw_qs = qs.select_related(None)
    recent_dated_qs = raw_qs.filter(published_at__isnull=False, published_at__gte=cutoff).order_by(
        "-published_at", "-discovered_at"
    )[:window_raw_limit]
    recent_undated_qs = (
        raw_qs.filter(published_at__isnull=True, discovered_at__gte=cutoff)
        .filter(
            discovered_at__gte=RawSQL(
                "(SELECT CASE WHEN COUNT(*) < %s OR MIN(published_at) IS NULL THEN '-infinity'::timestamptz ELSE MIN(published_at) END FROM recent_dated)",
                [window_raw_limit],
            )
        )
        .order_by("-discovered_at")[:window_raw_limit]
    )
    recent_sparse_sql = "((SELECT COUNT(*) FROM recent_dated) + (SELECT COUNT(*) FROM recent_undated)) < %s"
    older_dated_qs = (
        raw_qs.filter(published_at__isnull=False, published_at__lt=cutoff)
        .alias(_pg_recent_sparse=RawSQL(recent_sparse_sql, [window_raw_limit], output_field=BooleanField()))
        .filter(_pg_recent_sparse=True)
        .order_by("-published_at", "-discovered_at")[:bounded_limit]
    )
    older_undated_qs = (
        raw_qs.filter(published_at__isnull=True, discovered_at__lt=cutoff)
        .alias(_pg_recent_sparse=RawSQL(recent_sparse_sql, [window_raw_limit], output_field=BooleanField()))
        .filter(_pg_recent_sparse=True)
        .filter(
            discovered_at__gte=RawSQL(
                "(SELECT CASE WHEN ((SELECT COUNT(*) FROM recent_dated) + (SELECT COUNT(*) FROM recent_undated) + COUNT(*)) < %s OR MIN(published_at) IS NULL THEN '-infinity'::timestamptz ELSE MIN(published_at) END FROM older_dated)",
                [bounded_limit],
            )
        )
        .order_by("-discovered_at")[:bounded_limit]
    )
    compiler = lambda q: conn.ops.compiler("SQLCompiler")(q.query, conn, None).as_sql()  # noqa: E731
    rd_sql, rd_params = compiler(recent_dated_qs)
    ru_sql, ru_params = compiler(recent_undated_qs)
    od_sql, od_params = compiler(older_dated_qs)
    ou_sql, ou_params = compiler(older_undated_qs)
    sql = (
        f"WITH recent_dated AS MATERIALIZED ({rd_sql}), "
        f"recent_undated AS MATERIALIZED ({ru_sql}), "
        f"older_dated AS MATERIALIZED ({od_sql}) "
        f"(SELECT * FROM recent_dated) UNION ALL (SELECT * FROM recent_undated) "
        f"UNION ALL (SELECT * FROM older_dated) UNION ALL ({ou_sql})"
    )
    return sql, [*rd_params, *ru_params, *od_params, *ou_params]


def _is_postgresql() -> bool:
    return connection.vendor == "postgresql"


def _fetch_bounded_dated_undated_rows(
    qs: QuerySet[CatalogItem],
    *,
    bounded_limit: int,
    cutoff: datetime | None = None,
) -> list[CatalogItem]:
    """Fetch sorted top-`bounded_limit` dated + undated rows cleanly across PostgreSQL and SQLite."""
    if cutoff is not None and connection.features.supports_slicing_ordering_in_compound:
        dated_qs = qs.filter(published_at__isnull=False, published_at__gte=cutoff).order_by(
            "-published_at", "-discovered_at"
        )[:bounded_limit]
        undated_qs = qs.filter(published_at__isnull=True, discovered_at__gte=cutoff).order_by(
            "-discovered_at"
        )[:bounded_limit]
        merged_rows = list(dated_qs.union(undated_qs, all=True))
    elif _is_postgresql() and connection.features.supports_slicing_ordering_in_compound:
        sql, params = _build_bounded_dated_undated_pg_sql(qs, bounded_limit=bounded_limit)
        merged_rows = list(CatalogItem.objects.raw(sql, params))
    elif connection.features.supports_slicing_ordering_in_compound:
        dated_qs = qs.filter(published_at__isnull=False).order_by("-published_at", "-discovered_at")[
            :bounded_limit
        ]
        undated_qs = qs.filter(published_at__isnull=True).order_by("-discovered_at")[:bounded_limit]
        merged_rows = list(dated_qs.union(undated_qs, all=True))
    else:
        filtered = (
            qs.filter(Q(published_at__gte=cutoff) | Q(published_at__isnull=True, discovered_at__gte=cutoff))
            if cutoff is not None
            else qs
        )
        return list(
            filtered.annotate(_catalog_recency_at=Coalesce("published_at", "discovered_at")).order_by(
                "-_catalog_recency_at", "-discovered_at"
            )[:bounded_limit]
        )

    merged_rows.sort(
        key=lambda item: (item.published_at or item.discovered_at, item.discovered_at),
        reverse=True,
    )
    return merged_rows[:bounded_limit]


def _sql_bounded_candidate_recall(
    *,
    base_qs: QuerySet[CatalogItem],
    exclude_ids: set[UUID],
    suppression: _SuppressionFilter,
    limit: int = SQL_BOUNDED_RECALL_LIMIT,
    max_age_days: int | None = None,
    now: datetime | None = None,
    out_raw: list[CatalogItem] | None = None,
) -> list[CatalogItem]:
    """Bounded SQL candidate recall using indexed recency ordering and SQL LIMIT (ZERO full-table Python scan)."""
    qs = base_qs
    if exclude_ids:
        qs = qs.exclude(id__in=list(exclude_ids))
    bounded_limit = max(1, min(limit, 250))
    cutoff = (now or timezone.now()) - timedelta(days=max_age_days) if max_age_days is not None else None
    bounded_rows = _fetch_bounded_dated_undated_rows(
        qs,
        bounded_limit=bounded_limit,
        cutoff=cutoff,
    )
    if out_raw is not None:
        out_raw.extend(bounded_rows)
    return [item for item in bounded_rows if not suppression.is_suppressed(item)]



def _json_metadata_candidate_recall(
    *,
    base_qs: QuerySet[CatalogItem],
    topic_slugs: list[str] | None = None,
    author_slugs: list[str] | None = None,
    exclude_ids: set[UUID],
    suppression: _SuppressionFilter,
    limit: int = SQL_BOUNDED_RECALL_LIMIT,
    now: datetime | None = None,
) -> list[CatalogItem]:
    """Bounded PostgreSQL JSONB recall for exact long-term topic/author affinity evidence.

    SQLite and non-PostgreSQL test databases intentionally return an empty channel because Django's
    JSON `contains` lookup is PostgreSQL-specific there; production uses the GIN indexes added in
    migration 0010 rather than scanning the catalog in Python.
    """
    if not _is_postgresql():
        return []
    condition = Q()
    has_condition = False
    for slug in list(dict.fromkeys(topic_slugs or []))[:12]:
        condition |= Q(topics__contains=[slug])
        has_condition = True
    for slug in list(dict.fromkeys(author_slugs or []))[:12]:
        condition |= Q(authors__contains=[{"slug": slug}])
        has_condition = True
    if not has_condition:
        return []
    qs = base_qs.filter(condition)
    if exclude_ids:
        qs = qs.exclude(id__in=list(exclude_ids))
    bounded_limit = max(1, min(limit, 250))

    # Progressive single-query recent-window recall: for broad topics, intersecting GIN with a
    # 21-day window yields top-N rows in `recent_*` and InitPlan short-circuits `older_*` in
    # Postgres without sorting 20k+ historical rows. Sparse topics/tests execute both partitions
    # in the same single SQL round-trip; only heavy client suppression falls back to a second query.
    recent_cutoff = (now or timezone.now()) - timedelta(days=_JSON_METADATA_RECENT_WINDOW_DAYS)
    window_raw_limit = min(250, bounded_limit + 25)
    if connection.features.supports_slicing_ordering_in_compound:
        sql, params = _build_progressive_cutoff_pg_sql(
            qs,
            bounded_limit=bounded_limit,
            window_raw_limit=window_raw_limit,
            cutoff=recent_cutoff,
        )
        raw_rows = list(CatalogItem.objects.raw(sql, params))
        raw_rows.sort(
            key=lambda item: (item.published_at or item.discovered_at, item.discovered_at),
            reverse=True,
        )
        filtered = [item for item in raw_rows if not suppression.is_suppressed(item)]
        if len(filtered) >= bounded_limit or len(raw_rows) < window_raw_limit:
            return filtered[:bounded_limit]
    else:
        recent_raw = _fetch_bounded_dated_undated_rows(
            qs,
            bounded_limit=window_raw_limit,
            cutoff=recent_cutoff,
        )
        recent_filtered = [item for item in recent_raw if not suppression.is_suppressed(item)]
        if len(recent_filtered) >= bounded_limit:
            return recent_filtered[:bounded_limit]

    unbounded_raw = _fetch_bounded_dated_undated_rows(
        qs,
        bounded_limit=bounded_limit,
        cutoff=None,
    )
    return [item for item in unbounded_raw if not suppression.is_suppressed(item)][:bounded_limit]


def _merge_plain_recall_items(existing: list[CatalogItem], additional: list[CatalogItem]) -> list[CatalogItem]:
    """Union another bounded recall channel without duplicate candidates."""
    seen = {item.id for item in existing}
    merged = list(existing)
    for item in additional:
        if item.id not in seen:
            seen.add(item.id)
            merged.append(item)
    return merged


def _assemble_section_candidates(
    section_key: str,
    *,
    user: UserProfile | None,
    pref: UserPreference | None,
    recent_signals: list[UserSignal],
    suppression: _SuppressionFilter,
    now: datetime,
    jev_client: JevDecisionClient | None = None,
    preferred_topics_override: list[str] | None = None,
    recency_cache: dict[frozenset[UUID], list[CatalogItem]] | None = None,
    recency_raw_cache: dict[frozenset[UUID], tuple[int, frozenset[UUID]]] | None = None,
    known_items_cache: dict[UUID, CatalogItem] | None = None,
    stable_scoring_clock: bool = False,
) -> tuple[list[tuple[CatalogItem, dict[str, Any]]], str | None]:
    """Discover V2 SQL-bounded + TypeSafe Jev section assembler (ZERO Google Ranking / Embedding calls)."""
    # Keep the canonical visibility/access predicates, but do not fetch article
    # bodies or unused catalog metadata columns for every ranking candidate.
    uncompleted_base_qs = (
        _active_discover_base_qs()
        .select_related(None)
        .defer(*_DEFERRED_CATALOG_CARD_FIELDS)
    )
    base_qs = _exclude_completed_for_user(uncompleted_base_qs, user) if user is not None else uncompleted_base_qs

    raw_meta_cache: dict[frozenset[UUID], tuple[int, frozenset[UUID]]] = (
        recency_raw_cache if recency_raw_cache is not None else {}
    )

    def recency(excluded: set[UUID]) -> list[CatalogItem]:
        # Bound to a single build, same user, suppression, timestamp and SQL limit.
        # BM25, structured channels and ranking remain per-section.
        key = frozenset(excluded)
        if recency_cache is not None:
            if key in recency_cache:
                return recency_cache[key]
            # Exact SQL subset reuse (suppression-safe): validate against the PRE-SUPPRESSION
            # raw SQL window (`raw_meta_cache`), never post-suppression `cached_rows`. If a
            # cached scan exhausted SQL (`raw_count < limit`) OR none of `extra_excluded` appeared
            # anywhere inside its raw top-`limit` SQL rows (including rows later filtered out
            # by `suppression`), excluding `extra_excluded` in SQL yields the exact same rows.
            for cached_key, cached_rows in recency_cache.items():
                raw_meta = raw_meta_cache.get(cached_key)
                if raw_meta is None or not cached_key.issubset(key):
                    continue
                raw_count, raw_ids = raw_meta
                extra_excluded = key - cached_key
                if raw_count < SQL_BOUNDED_RECALL_LIMIT or extra_excluded.isdisjoint(raw_ids):
                    filtered = [row for row in cached_rows if row.id not in extra_excluded]
                    recency_cache[key] = filtered
                    remaining_raw_ids = raw_ids - extra_excluded
                    raw_meta_cache[key] = (
                        len(remaining_raw_ids) if raw_count < SQL_BOUNDED_RECALL_LIMIT else raw_count,
                        remaining_raw_ids,
                    )
                    return filtered
        raw_rows: list[CatalogItem] = []
        rows = _sql_bounded_candidate_recall(
            base_qs=base_qs,
            exclude_ids=excluded,
            suppression=suppression,
            limit=SQL_BOUNDED_RECALL_LIMIT,
            now=now,
            out_raw=raw_rows,
        )
        if recency_cache is not None:
            recency_cache[key] = rows
            raw_meta_cache[key] = (len(raw_rows), frozenset(row.id for row in raw_rows))
        if known_items_cache is not None:
            for row in rows:
                known_items_cache[row.id] = row
        return rows

    if section_key == "trending":
        # Stored rollups can predate this evidence policy, outlive a 24-hour
        # window or lose a reader. SQL verifies distinct readers privately:
        # never expose their IDs or rewrite a rollup from a GET.
        since = now - timedelta(hours=24)
        current_quorum = (
            _qualified_signals()
            .filter(catalog_item_id=OuterRef("catalog_item_id"), created_at__gt=since, created_at__lte=now)
            .values("catalog_item_id")
            .annotate(reader_count=Count("user_id", distinct=True))
            .filter(reader_count__gte=MIN_TRENDING_UNIQUE_USERS)
        )
        platform_rows = (
            PlatformEngagementSignal.objects.select_related("catalog_item")
            .filter(Exists(base_qs.filter(pk=OuterRef("catalog_item_id"))))
            .filter(
                Exists(current_quorum),
                window_bucket=PlatformEngagementSignal.WindowBucket.HOURS_24,
                computed_at__gt=since,
                computed_at__lte=now,
                meets_min_threshold=True,
            )
            .order_by("-decayed_score", "catalog_item_id")[:40]
        )
        candidates = []
        seen = set()
        for row in platform_rows:
            if not suppression.is_suppressed(row.catalog_item):
                seen.add(row.catalog_item.id)
                candidates.append(
                    (
                        row.catalog_item,
                        {
                            "reason_type": "platform_trending",
                            "label": "Trending on ReaderPod",
                            "is_external_signal": False,
                            "anchor_article_id": None,
                        },
                    )
                )

        ext_rows = (
            ExternalTrendSignal.objects.select_related("catalog_item")
            .filter(Exists(base_qs.filter(pk=OuterRef("catalog_item_id"))))
            .filter(captured_at__gt=since, captured_at__lte=now)
            .order_by("external_rank", "-external_score", "-captured_at", "catalog_item_id")[:50]
        )
        for ext in ext_rows:
            if ext.catalog_item.id not in seen and not suppression.is_suppressed(ext.catalog_item):
                seen.add(ext.catalog_item.id)
                provider_label = PROVIDER_DISPLAY_NAMES.get(
                    ext.provider, ext.provider.replace("_", " ").title()
                )
                candidates.append(
                    (
                        ext.catalog_item,
                        {
                            "reason_type": "external_trending",
                            "label": f"External Trending · {provider_label}",
                            "is_external_signal": True,
                            "anchor_article_id": None,
                        },
                    )
                )
        return candidates, None

    # Personalized history sections require an authenticated user, while explicit query topics
    # may seed For You for cold-start/anonymous callers just as the Edge serving layer did.
    personalization_allowed = pref is None or pref.personalization_enabled
    explicit_topics = set(normalize_topics(preferred_topics_override)) if personalization_allowed else set()
    if (user is None or pref is None or not pref.personalization_enabled) and not explicit_topics:
        return [], None

    reads = [
        sig.catalog_item for sig in recent_signals
        if sig.event_type in _READ_EVENTS and sig.catalog_item.content_kind in _WRITTEN_CONTENT
    ]
    read_item_ids = {item.pk for item in reads}

    if section_key == "for_you":
        preferred_topics = explicit_topics or set(normalize_topics(pref.preferred_topics if pref else []))
        if not recent_signals and not preferred_topics:
            return [], None

        signal_ref_now = (
            max((sig.created_at for sig in recent_signals), default=None)
            if stable_scoring_clock
            else now
        )
        # Time-decayed topic & author affinity from real events + explicit topics
        topic_affinity: dict[str, float] = {t: 1.5 for t in preferred_topics}
        author_affinity: dict[str, float] = {}
        sig_clock = signal_ref_now or now
        for sig in recent_signals:
            age_days = max(0.0, (sig_clock - sig.created_at).total_seconds() / 86400.0)
            decay = math.exp(-math.log(2.0) * age_days / 14.0)
            w = EVENT_WEIGHTS.get(sig.event_type, 1.0) * decay
            for t in sig.catalog_item.topics or []:
                slug = slugify_token(str(t))
                topic_affinity[slug] = topic_affinity.get(slug, 0.0) + w
            for a in normalize_authors(sig.catalog_item.authors):
                author_affinity[a["slug"]] = author_affinity.get(a["slug"], 0.0) + w

        # Resolve historical interests for matching only. Keep saved slugs intact.
        for old, new in (("software-engineering", "engineering"), ("health-life", "health"), ("startups", "business")):
            if old in topic_affinity:
                topic_affinity.setdefault(new, topic_affinity[old])

        # Multi-channel recall across the qualified long-term catalog: indexed SQL recency plus
        # managed PlanetScale TIN BM25 lexical evidence. Neither channel is truncated to Top Picks.
        bounded_pool = recency(read_item_ids)
        interest_texts = list(preferred_topics)
        for sig in recent_signals[:5]:
            interest_texts.extend([sig.catalog_item.title, sig.catalog_item.summary[:400]])
        bm25_hits = _bm25_candidate_recall(
            reader=user,
            base_qs=base_qs,
            query_texts=interest_texts,
            exclude_ids=read_item_ids,
            suppression=suppression,
            limit=SQL_BOUNDED_RECALL_LIMIT,
            known_items=known_items_cache,
            hydrate_qs=uncompleted_base_qs.select_related(None).defer(*_DEFERRED_CATALOG_CARD_FIELDS),
        )
        bm25_by_id = {hit.item.id: hit.relative_score for hit in bm25_hits}
        recall_pool = _merge_recall_items(bounded_pool, bm25_hits)
        structured_hits = (
            _json_metadata_candidate_recall(
                base_qs=base_qs,
                topic_slugs=sorted(topic_affinity, key=topic_affinity.get, reverse=True),
                author_slugs=sorted(author_affinity, key=author_affinity.get, reverse=True),
                exclude_ids=read_item_ids,
                suppression=suppression,
                limit=SQL_BOUNDED_RECALL_LIMIT,
                now=now,
            )
            if (topic_affinity or author_affinity)
            else []
        )
        if known_items_cache is not None:
            for item in structured_hits:
                known_items_cache[item.id] = item
        recall_pool = _merge_plain_recall_items(recall_pool, structured_hits)
        if stable_scoring_clock and recall_pool:
            anchor_times = [
                item.discovered_at for item in recall_pool if item.discovered_at is not None
            ]
            if signal_ref_now is not None:
                anchor_times.append(signal_ref_now)
            score_now = max(anchor_times) if anchor_times else now
        else:
            score_now = now

        pre_ranked: list[tuple[float, CatalogItem, dict[str, Any]]] = []
        for item in recall_pool:
            matched_topics = [
                slugify_token(str(t))
                for t in (item.topics or [])
                if slugify_token(str(t)) in topic_affinity
            ]
            topic_score = sum(topic_affinity[t] for t in matched_topics)
            matched_authors = [
                a for a in normalize_authors(item.authors) if a["slug"] in author_affinity
            ]
            author_score = sum(author_affinity[a["slug"]] for a in matched_authors)
            lexical_score = bm25_by_id.get(item.id, 0.0)

            rf = item.ranking_features or {}
            score = compute_discover_rank_score(
                published_at=item.published_at,
                discovered_at=item.discovered_at,
                now=score_now,
                timeliness_type=str(rf.get("timeliness_type") or "timely_discussion"),
                jev_composite_score=item.quality_score,
                triage_action=item.triage_action,
                topic_affinity=topic_score,
                author_affinity=author_score,
                lexical_relevance=lexical_score,
                source_prior=float(rf.get("source_prior") or 0.5),
            )
            if matched_authors and author_score >= topic_score:
                reason = {
                    "reason_type": "favorite_author",
                    "label": f"From {matched_authors[0]['name']}",
                    "is_external_signal": False,
                    "anchor_article_id": None,
                }
            elif matched_topics:
                reason = {
                    "reason_type": "topic_match",
                    "label": f"Matches your interest in {matched_topics[0]}",
                    "is_external_signal": False,
                    "anchor_article_id": None,
                }
            elif lexical_score > 0:
                reason = {
                    "reason_type": "lexical_interest_match",
                    "label": "Matches your long-term reading interests",
                    "is_external_signal": False,
                    "anchor_article_id": None,
                }
            else:
                reason = {
                    "reason_type": "editorial_pick",
                    "label": "Discover pick",
                    "is_external_signal": False,
                    "anchor_article_id": None,
                }
            pre_ranked.append((score, item, reason))

        pre_ranked.sort(key=lambda row: (-row[0], row[1].id))

        # Optional selective Jev personalized rerank on top candidates (anonymized topics only, budget-capped)
        if jev_client is not None and jev_client.is_configured and pre_ranked:
            top_topics = [
                t for t, _ in sorted(topic_affinity.items(), key=lambda kv: kv[1], reverse=True)[:6]
            ]
            rerank_scores = jev_client.rerank_for_anonymized_profile(
                preferred_topics=top_topics,
                preferred_depth="practitioner",
                candidates=[row[1] for row in pre_ranked[:10]],
                max_candidates=10,
            )
            if rerank_scores:
                pre_ranked = [
                    (score + rerank_scores.get(item.id, 0.0) * 1.5, item, reason)
                    for score, item, reason in pre_ranked
                ]
                pre_ranked.sort(key=lambda row: (-row[0], row[1].id))

        # Reserve one near-top interest result even when a very fresh source
        # would consume both slots for its author before a BM25 long read.
        # No affinity is strong enough to force a substantially weaker item.
        if pre_ranked and pre_ranked[0][2]["reason_type"] == "editorial_pick":
            floor = pre_ranked[0][0] * 0.9
            for index, (score, _, reason) in enumerate(pre_ranked):
                if score < floor:
                    break
                if reason["reason_type"] != "editorial_pick":
                    pre_ranked.insert(0, pre_ranked.pop(index))
                    break

        # Make room for one strong discovery after three affinity results.
        # A single preferred topic contributes 1.5 * 0.45 to this ranker;
        # remove that boost, not the underlying quality/freshness requirement.
        if len(pre_ranked) > 4 and all(row[2]["reason_type"] == "topic_match" for row in pre_ranked[:4]):
            floor = pre_ranked[3][0] - 1.5 * 0.45
            for index, (score, _, reason) in enumerate(pre_ranked[4:32], start=4):
                if score < floor:
                    break
                if reason["reason_type"] == "editorial_pick":
                    pre_ranked.insert(3, pre_ranked.pop(index))
                    break

        # Keep off-topic work from the same qualified, bounded pool, rather
        # than turning affinity into a mandatory admission test.
        return [(item, reason) for _, item, reason in pre_ranked], None

    if section_key == "because_you_read":
        anchor = next((item for item in reads if not suppression.is_suppressed(item)), None)
        if anchor is None:
            return [], None
        anchor_topics = set(normalize_topics(anchor.topics))
        anchor_tokens = _tokenize_text(f"{anchor.title} {anchor.summary}")
        exclude_ids = read_item_ids | {anchor.id}

        # Reuse persisted Zone A directed related relations when present + SQL-bounded recall
        persisted_related = {
            rel.target_item_id: rel
            for rel in ArticlePairRelation.objects.filter(
                source_item=anchor,
                direction_mode=ArticlePairRelation.DirectionMode.DIRECTED_RELATED,
                validated_duplicate=False,
            )
            .only("target_item_id", "related_score", "validated_duplicate")
            .order_by("-related_score")[:30]
        }
        bounded_pool = recency(exclude_ids)
        bm25_hits = _bm25_candidate_recall(
            reader=user,
            base_qs=base_qs,
            query_texts=[anchor.title, anchor.summary[:600]],
            exclude_ids=exclude_ids,
            suppression=suppression,
            limit=SQL_BOUNDED_RECALL_LIMIT,
            known_items=known_items_cache,
            hydrate_qs=uncompleted_base_qs.select_related(None).defer(*_DEFERRED_CATALOG_CARD_FIELDS),
        )
        bm25_by_id = {hit.item.id: hit.relative_score for hit in bm25_hits}
        recall_pool = _merge_recall_items(bounded_pool, bm25_hits)
        related_score_now = (
            max((item.discovered_at for item in recall_pool if item.discovered_at is not None), default=now)
            if stable_scoring_clock and recall_pool
            else now
        )

        scored_related: list[tuple[float, CatalogItem, dict[str, Any]]] = []
        for item in recall_pool:
            rel_row = persisted_related.get(item.id)
            if rel_row is not None and rel_row.validated_duplicate:
                continue
            overlap = len(anchor_topics.intersection(normalize_topics(item.topics)))
            item_tokens = _tokenize_text(f"{item.title} {item.summary}")
            lex_overlap = len(anchor_tokens & item_tokens)
            jev_rel_score = rel_row.related_score if rel_row is not None else 0.0
            bm25_score = bm25_by_id.get(item.id, 0.0)
            if overlap == 0 and lex_overlap < 2 and jev_rel_score < 0.45 and bm25_score < 0.25:
                continue

            rf = item.ranking_features or {}
            score = (
                (jev_rel_score * 3.5)
                + (bm25_score * 2.4)
                + (overlap * 1.3)
                + 0.35 * _shared_subtopics(anchor, item)
                + (min(lex_overlap, 6) * 0.45)
                + compute_discover_rank_score(
                    published_at=item.published_at,
                    discovered_at=item.discovered_at,
                    now=related_score_now,
                    timeliness_type=str(rf.get("timeliness_type") or "timely_discussion"),
                    jev_composite_score=item.quality_score,
                    triage_action=item.triage_action,
                    source_prior=float(rf.get("source_prior") or 0.5),
                )
            )
            scored_related.append(
                (
                    score,
                    item,
                    {
                        "reason_type": "because_you_read",
                        "label": f"Because you read {anchor.title}",
                        "is_external_signal": False,
                        "anchor_article_id": anchor.article_id,
                    },
                )
            )
        scored_related.sort(key=lambda row: (-row[0], row[1].id))
        subtitle = f"Because you read {anchor.title}"
        return [(item, reason) for _, item, reason in scored_related], subtitle

    if section_key == "favorite_authors":
        if not recent_signals:
            return [], None
        read_authors: dict[str, str] = {}
        for sig in recent_signals:
            for a in normalize_authors(sig.catalog_item.authors):
                read_authors.setdefault(a["slug"], a["name"])
        if not read_authors:
            return [], None

        bounded_pool = recency(read_item_ids)
        author_hits = _json_metadata_candidate_recall(
            base_qs=base_qs,
            author_slugs=list(read_authors.keys()),
            exclude_ids=read_item_ids,
            suppression=suppression,
            limit=SQL_BOUNDED_RECALL_LIMIT,
            now=now,
        )
        recall_pool = _merge_plain_recall_items(bounded_pool, author_hits)
        candidates = []
        for item in recall_pool:
            matched = [a for a in normalize_authors(item.authors) if a["slug"] in read_authors]
            if matched:
                candidates.append(
                    (
                        item,
                        {
                            "reason_type": "favorite_author",
                            "label": f"From {matched[0]['name']}",
                            "is_external_signal": False,
                            "anchor_article_id": None,
                        },
                    )
                )
        return candidates, None

    return [], None


def determine_personalization_state(
    user: UserProfile | None,
    pref: UserPreference | None,
    recent_signals: list[UserSignal],
) -> str:
    if user is None:
        return "cold_start_anonymous"
    if pref is not None and not pref.personalization_enabled:
        return "personalization_disabled"
    has_topics = bool(pref and pref.preferred_topics)
    if not recent_signals and not has_topics:
        return "cold_start_new_user"
    return "personalized"


def build_discover_feed(
    *,
    user: UserProfile | None,
    preferred_lang: str | None = None,
    limit_per_section: int = 10,
    now: datetime | None = None,
    jev_client: JevDecisionClient | None = None,
    include_cached_translations: bool = False,
    query_topics: list[str] | None = None,
    personalized_only: bool = False,
) -> dict[str, Any]:
    """Assemble the Discover V2 feed using SQL-bounded recall + TypeSafe Jev (ZERO embeddings / Google Ranking / auto-translation)."""
    ts = now or timezone.now()
    pref = get_or_create_preferences(user) if user is not None else None
    recent_signals = _get_user_recent_signals(user, pref) if (user and pref) else []
    suppression = _load_suppression_filter(user)
    personalization_state = determine_personalization_state(user, pref, recent_signals)
    if query_topics and personalization_state.startswith("cold_start"):
        personalization_state = "personalized"

    recency_cache: dict[frozenset[UUID], list[CatalogItem]] = {}
    recency_raw_cache: dict[frozenset[UUID], tuple[int, frozenset[UUID]]] = {}
    known_items_cache: dict[UUID, CatalogItem] = {}
    assembled_sections: list[tuple[str, str, str | None, str, bool, list[tuple[CatalogItem, dict[str, Any]]]]] = []
    all_item_ids: list[UUID] = []

    section_keys = ("for_you", "because_you_read") if personalized_only else VALID_SECTION_KEYS
    for section_key in section_keys:
        candidates, subtitle_override = _assemble_section_candidates(
            section_key,
            user=user,
            pref=pref,
            recent_signals=recent_signals,
            suppression=suppression,
            now=ts,
            jev_client=jev_client,
            preferred_topics_override=query_topics,
            recency_cache=recency_cache,
            recency_raw_cache=recency_raw_cache,
            known_items_cache=known_items_cache,
        )
        windows = _diversified_windows(candidates, limit_per_section)
        page_items = windows[0] if windows else []
        has_more = len(windows) > 1
        if not page_items:
            continue
        title, default_subtitle, layout = SECTION_META[section_key]
        assembled_sections.append(
            (section_key, title, subtitle_override or default_subtitle, layout, has_more, page_items)
        )
        all_item_ids.extend(item.id for item, _ in page_items)

    # Discover V2 (2026-12-09): original titles/summaries by default; never trigger translation API calls.
    translations = (
        _lookup_card_translations(all_item_ids, preferred_lang)
        if include_cached_translations
        else {}
    )

    all_items_for_hydration = [
        item for _, _, _, _, _, page_items in assembled_sections for item, _ in page_items
    ]
    saved_article_ids: set[UUID] = set()
    if user is not None and all_items_for_hydration:
        visible_ids = {item.article_id for item in all_items_for_hydration}
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user, article_id__in=visible_ids)
            .values_list("article_id", flat=True)
        )
    author_lookup = _lookup_card_authors(all_items_for_hydration)

    sections_payload = []
    for section_key, title, subtitle, layout, has_more, page_items in assembled_sections:
        cards = [
            _serialize_card(
                item,
                reason,
                saved_article_ids=saved_article_ids,
                translations=translations,
                preferred_lang=preferred_lang if include_cached_translations else None,
                author_lookup=author_lookup,
            )
            for item, reason in page_items
        ]
        sections_payload.append(
            {
                "section_key": section_key,
                "title": title,
                "subtitle": subtitle,
                "layout": layout,
                "has_more": has_more,
                "cards": cards,
            }
        )

    result = {
        "personalization_state": personalization_state,
        "generated_at": ts,
        "sections": sections_payload,
        "dismissed_article_urls": get_dismissed_article_urls(
            user,
            dismissed_article_ids=suppression.articles,
        ),
        # Additive (backward-compatible) projection of the reader's active entity-level
        # "Not interested" dismissals so hybrid Edge serving can suppress stale R2 cards by
        # author slug, lowercase source domain, or topic slug. Sorted for deterministic output.
        "dismissed_authors": sorted(suppression.authors),
        "dismissed_sources": sorted(suppression.sources),
        "dismissed_topics": sorted(suppression.topics),
    }

    # Persist snapshot for active users / cold-start (invalidated immediately on feedback/preferences/reset).
    # Skip redundant synchronous upserts on GET when an identical fresh snapshot was already persisted in-process.
    scope_key = f"user:{user.id}:limit:{limit_per_section}" if user is not None else f"anon:limit:{limit_per_section}"
    if personalized_only:
        scope_key += ":personalized"
    interest_version = pref.updated_at.isoformat() if pref else "anon"
    catalog_version = ts.strftime("%Y-%m-%d")
    ranking_engine = "jev_system_one" if (jev_client and jev_client.is_configured) else "sql_rules_hybrid"
    payload_summary = {
        "personalization_state": personalization_state,
        "section_keys": [s["section_key"] for s in sections_payload],
        "card_count": sum(len(s["cards"]) for s in sections_payload),
    }
    snapshot_fingerprint = (
        interest_version,
        "discover_v2",
        catalog_version,
        ranking_engine,
        personalization_state,
        tuple(payload_summary["section_keys"]),
        payload_summary["card_count"],
        frozenset(suppression.articles),
        frozenset(suppression.authors),
        frozenset(suppression.sources),
        frozenset(suppression.topics),
    )
    snapshot_cache_key = (connection.alias, scope_key)
    now_mono = time.monotonic()
    should_persist_snapshot = True
    with _recent_snapshots_lock:
        cached_snap = _recent_snapshots.get(snapshot_cache_key)
        if (
            cached_snap is not None
            and now_mono < cached_snap[0]
            and ts < cached_snap[1]
            and cached_snap[3] == snapshot_fingerprint
        ):
            should_persist_snapshot = False

    if should_persist_snapshot:
        # Atomic upsert: no read/lock round trip or partial overwrite of the full feed.
        expires_at = ts + timedelta(hours=24)
        snapshot_values = {
            "user": user,
            "interest_version": interest_version,
            "policy_version": "discover_v2",
            "catalog_version": catalog_version,
            "ranking_engine": ranking_engine,
            "payload_json": payload_summary,
            "is_invalidated": False,
            "generated_at": ts,
            "expires_at": expires_at,
        }
        try:
            # Use a savepoint ONLY when nested inside an existing atomic block so a failed
            # best-effort snapshot write cannot poison the caller's transaction. On ordinary
            # autocommit HTTP GET requests, a single upsert statement is already atomic and
            # avoids 2 extra BEGIN/COMMIT DB round trips.
            def _write_snapshot() -> None:
                DiscoverRecommendationSnapshot.objects.bulk_create(
                    [DiscoverRecommendationSnapshot(snapshot_scope_key=scope_key, **snapshot_values)],
                    update_conflicts=True,
                    unique_fields=["snapshot_scope_key"],
                    update_fields=[*snapshot_values, "updated_at"],
                )

            if connection.in_atomic_block:
                with transaction.atomic():
                    _write_snapshot()
            else:
                _write_snapshot()
        except DatabaseError as exc:
            logger.warning(
                "discover_snapshot_persist_failed",
                extra={
                    "event": "discover_snapshot_persist_failed",
                    "snapshot_scope_key": scope_key,
                    "user_id": str(user.id) if user is not None else None,
                    "ranking_engine": ranking_engine,
                    "personalization_state": personalization_state,
                    "error_class": type(exc).__name__,
                },
            )
            return result
        with _recent_snapshots_lock:
            if (
                snapshot_cache_key not in _recent_snapshots
                and len(_recent_snapshots) >= _SNAPSHOT_CACHE_MAX_ENTRIES
            ):
                _recent_snapshots.pop(next(iter(_recent_snapshots)), None)
            _recent_snapshots[snapshot_cache_key] = (
                time.monotonic() + _SNAPSHOT_FRESH_TTL_SECONDS,
                expires_at,
                str(user.id) if user is not None else None,
                snapshot_fingerprint,
            )

    return result


def _cursor_consistency_tag(offset: int, scope: str) -> str:
    # Opaque continuity hint only; never a credential. Current access is
    # checked afresh above the page boundary, even for a matching tag.
    return hashlib.sha256(f"{scope}:{offset}".encode()).hexdigest()[:24]


def _encode_cursor(offset: int, scope: str) -> str:
    return f"pg.1.{_cursor_consistency_tag(offset, scope)}.{offset}"


def _decode_cursor(cursor: str | None) -> tuple[int, str | None]:
    # Opaque continuation only. An old offset says nothing about the edition
    # that generated it, so accepting it can silently skip or repeat a story.
    if not cursor or cursor == "0":
        return 0, None
    match = re.fullmatch(r"pg[.]1[.]([0-9a-f]{24})[.]([1-9][0-9]{0,14})", cursor)
    if not match:
        raise ValueError("Invalid pagination cursor; refresh this selection")
    return int(match[2]), match[1]


def get_discover_section_page(
    *,
    section_key: str,
    user: UserProfile | None,
    preferred_lang: str | None = None,
    cursor: str | None = None,
    limit: int = 20,
    now: datetime | None = None,
    jev_client: JevDecisionClient | None = None,
    include_cached_translations: bool = False,
    query_topics: list[str] | None = None,
) -> dict[str, Any]:
    """Return a paginated 'See All' list for a single Discover section with diversity cap."""
    if section_key not in SECTION_META:
        raise KeyError(f"Unknown section_key: {section_key}")
    offset, expected_edition = _decode_cursor(cursor)
    ts = now or timezone.now()
    pref = get_or_create_preferences(user) if user is not None else None
    recent_signals = _get_user_recent_signals(user, pref) if (user and pref) else []
    suppression = _load_suppression_filter(user)

    candidates, _ = _assemble_section_candidates(
        section_key,
        user=user,
        pref=pref,
        recent_signals=recent_signals,
        suppression=suppression,
        now=ts,
        jev_client=jev_client,
        preferred_topics_override=query_topics,
        stable_scoring_clock=(now is None),
    )
    windows = _diversified_windows(candidates, limit)
    ordered_ids = [[str(item.article_id) for item, _ in window] for window in windows]
    scope = [
        "private-section-v2",
        str(user.pk) if user is not None else None,
        section_key,
        limit,
        sorted(normalize_topics(query_topics)),
        (preferred_lang or "").strip().casefold(),
        bool(pref and pref.personalization_enabled),
        sorted(normalize_topics(pref.preferred_topics if pref else [])),
        ordered_ids,
    ]
    edition = hashlib.sha256(json.dumps(scope, separators=(",", ":")).encode()).hexdigest()
    if expected_edition is not None and expected_edition != _cursor_consistency_tag(offset, edition):
        raise ValueError("Outdated pagination cursor; refresh this selection")

    ranked_count = sum(map(len, windows))

    def _for_you_tail_qs() -> QuerySet[CatalogItem]:
        base_qs = (
            _active_discover_base_qs()
            .select_related(None)
            .defer(*_DEFERRED_CATALOG_CARD_FIELDS)
        )
        if user is not None:
            base_qs = _exclude_completed_for_user(base_qs, user)
        read_ids = {
            sig.catalog_item_id
            for sig in recent_signals
            if sig.event_type in _READ_EVENTS and sig.catalog_item.content_kind in _WRITTEN_CONTENT
        }
        phase1_ids = {item.id for item, _ in candidates}
        excluded_pks = phase1_ids | read_ids
        suppressed_uuids: set[UUID] = set()
        for raw_id in suppression.articles:
            try:
                suppressed_uuids.add(UUID(raw_id))
            except ValueError:
                continue
        if excluded_pks or suppressed_uuids:
            base_qs = base_qs.exclude(id__in=list(excluded_pks | suppressed_uuids))
        if suppressed_uuids:
            base_qs = base_qs.exclude(article_id__in=list(suppressed_uuids))
        if suppression.sources:
            base_qs = base_qs.exclude(source_domain__in=list(suppression.sources))
        return base_qs.annotate(
            _catalog_recency_at=Coalesce("published_at", "discovered_at")
        ).order_by("-_catalog_recency_at", "-discovered_at", "pk")

    # All continuations are checked against current membership and ordering.
    page_slice: list[tuple[CatalogItem, dict[str, Any]]] = []
    if offset < ranked_count:
        position = offset
        for window in windows:
            if position < len(window):
                page_slice = window[position:]
                break
            position -= len(window)
        end = offset + len(page_slice)
        if end < ranked_count:
            next_cursor = _encode_cursor(end, edition)
        elif section_key == "for_you" and candidates and _for_you_tail_qs().exists():
            next_cursor = _encode_cursor(end, edition)
        else:
            next_cursor = None
    elif offset > 0 and section_key == "for_you" and candidates:
        # Bounded SQL continuation over the remaining shared qualified pool past
        # Phase 1 recall so long catalogs traverse completely with zero full scans.
        tail_offset = offset - ranked_count
        raw_batch = list(_for_you_tail_qs()[tail_offset : tail_offset + limit + 1])
        has_more_tail = len(raw_batch) > limit
        window_rows = raw_batch[:limit]
        tail_reason = {
            "reason_type": "editorial_pick",
            "label": "Discover pick",
            "is_external_signal": False,
            "anchor_article_id": None,
        }
        page_slice = [(item, tail_reason) for item in window_rows if not suppression.is_suppressed(item)]
        next_offset = offset + len(window_rows)
        next_cursor = _encode_cursor(next_offset, edition) if has_more_tail and window_rows else None
    elif offset > 0:
        raise ValueError("Outdated pagination cursor; refresh this selection")
    else:
        next_cursor = None

    saved_article_ids: set[UUID] = set()
    if user is not None:
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user, article_id__in=[row.article_id for row, _ in page_slice])
            .values_list("article_id", flat=True)
        )
    translations = (
        _lookup_card_translations([item.id for item, _ in page_slice], preferred_lang)
        if include_cached_translations
        else {}
    )
    author_lookup = _lookup_card_authors([item for item, _ in page_slice])
    title = SECTION_META[section_key][0]
    cards = [
        _serialize_card(
            item,
            reason,
            saved_article_ids=saved_article_ids,
            translations=translations,
            preferred_lang=preferred_lang if include_cached_translations else None,
            author_lookup=author_lookup,
        )
        for item, reason in page_slice
    ]
    return {
        "section_key": section_key,
        "title": title,
        "cards": cards,
        "next_cursor": next_cursor,
    }


def get_related_catalog_items(
    *,
    anchor_item: CatalogItem | None = None,
    article_id: UUID | None = None,
    anchor_url: str | None = None,
    user: UserProfile | None = None,
    limit: int = 5,
    preferred_lang: str | None = None,
    jev_client: JevDecisionClient | None = None,
    now: datetime | None = None,
    include_cached_translations: bool = False,
) -> list[dict[str, Any]]:
    """Discover V2 SQL-bounded + Jev related-articles retrieval (ZERO Google Ranking / pgvector calls)."""
    ts = now or timezone.now()
    base_qs = _active_discover_base_qs()
    anchor = anchor_item
    if anchor is None and article_id is not None:
        anchor = base_qs.filter(article_id=article_id).first()
    if anchor is None and anchor_url:
        try:
            safe_url = assert_safe_public_url(anchor_url, resolve_dns=False)
            _canonical_url, url_hash = canonicalize_url(safe_url)
        except (UnsafeURLError, ValueError):
            return []
        anchor = base_qs.filter(article__url_hash=url_hash).first()
    if anchor is None:
        return []
    # Never share/expose Zone B/C private anchors via public related lookup
    if anchor.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC:
        return []

    suppression = _load_suppression_filter(user)
    exclude_ids = {anchor.id}
    if user is not None:
        # An explicit completion can arrive without a ranking event. Apply the
        # same per-account exclusion before either bounded recall as on Home.
        base_qs = _exclude_completed_for_user(base_qs, user)
        # Keep this as a SQL anti-join, not an unbounded list of every past
        # tap, save or reaction. A history reset leaves Library state intact.
        pref = UserPreference.objects.filter(user=user).first()
        if pref is None or pref.personalization_enabled:
            reads = _reader_signals(user).filter(
                event_type__in=_READ_EVENTS,
                catalog_item_id=OuterRef("pk"),
                catalog_item__content_kind__in=_WRITTEN_CONTENT,
            )
            if pref is not None and pref.last_reset_at is not None:
                reads = reads.filter(created_at__gt=pref.last_reset_at)
            base_qs = base_qs.filter(~Exists(reads))

    persisted_related = {
        rel.target_item_id: rel
        for rel in ArticlePairRelation.objects.filter(
            source_item=anchor,
            direction_mode=ArticlePairRelation.DirectionMode.DIRECTED_RELATED,
        )
    }

    recall_base_qs = base_qs.select_related(None)
    bounded_pool = _sql_bounded_candidate_recall(
        base_qs=recall_base_qs,
        exclude_ids=exclude_ids,
        suppression=suppression,
        limit=SQL_BOUNDED_RECALL_LIMIT,
        now=ts,
    )
    bm25_hits = _bm25_candidate_recall(
        base_qs=recall_base_qs,
        query_texts=[anchor.title, anchor.summary],
        reader=user,
        exclude_ids=exclude_ids,
        suppression=suppression,
        limit=SQL_BOUNDED_RECALL_LIMIT,
    )
    bm25_score_by_id = {hit.item.id: hit.relative_score for hit in bm25_hits}
    bounded_pool = _merge_recall_items(bounded_pool, bm25_hits)

    anchor_topics = set(normalize_topics(anchor.topics))
    anchor_authors = {a["slug"] for a in normalize_authors(anchor.authors)}
    anchor_tokens = _tokenize_text(f"{anchor.title} {anchor.summary}")

    scored_candidates: list[tuple[float, CatalogItem, dict[str, Any]]] = []
    for item in bounded_pool:
        rel_row = persisted_related.get(item.id)
        if rel_row is not None and rel_row.validated_duplicate:
            continue
        matched_topics = sorted(anchor_topics.intersection(normalize_topics(item.topics)))
        matched_authors = [
            a for a in normalize_authors(item.authors) if a["slug"] in anchor_authors
        ]
        lex_overlap = len(anchor_tokens & _tokenize_text(f"{item.title} {item.summary}"))
        jev_rel_score = rel_row.related_score if rel_row is not None else 0.0
        bm25_score = bm25_score_by_id.get(item.id, 0.0)
        if (
            not matched_topics
            and not matched_authors
            and lex_overlap < 2
            and bm25_score < 0.25
            and jev_rel_score < 0.45
        ):
            continue

        rf = item.ranking_features or {}
        score = (
            (jev_rel_score * 3.5)
            + (len(matched_topics) * 1.3)
            + 0.35 * _shared_subtopics(anchor, item)
            + (len(matched_authors) * 1.6)
            + (min(lex_overlap, 6) * 0.45)
            + (bm25_score * 1.8)
            + compute_discover_rank_score(
                published_at=item.published_at,
                discovered_at=item.discovered_at,
                now=ts,
                timeliness_type=str(rf.get("timeliness_type") or "timely_discussion"),
                jev_composite_score=item.quality_score,
                triage_action=item.triage_action,
                source_prior=float(rf.get("source_prior") or 0.5),
            )
        )
        if matched_authors:
            reason = {
                "reason_type": "favorite_author",
                "label": f"From {matched_authors[0]['name']}",
                "is_external_signal": False,
                "anchor_article_id": anchor.article_id,
            }
        else:
            reason = {
                "reason_type": "topic_match" if matched_topics else "lexical_interest_match",
                "label": f"Related to {anchor.title}",
                "is_external_signal": False,
                "anchor_article_id": anchor.article_id,
            }
        scored_candidates.append((score, item, reason))

    if not scored_candidates:
        return []

    scored_candidates.sort(key=lambda row: row[0], reverse=True)

    # Optionally score top un-evaluated Zone A related pairs via Jev and persist for cross-user reuse
    if jev_client is not None and jev_client.is_configured:
        rescored: list[tuple[float, CatalogItem, dict[str, Any]]] = []
        for score, item, reason in scored_candidates[: max(limit * 2, 8)]:
            if item.id not in persisted_related:
                _, ev, _ = jev_client.evaluate_and_persist_related_pair(anchor, item)
                if ev is not None:
                    if ev.is_duplicate:
                        continue
                    score += ev.related_score * 3.5
            rescored.append((score, item, reason))
        rescored.sort(key=lambda row: row[0], reverse=True)
        scored_candidates = rescored + scored_candidates[max(limit * 2, 8) :]

    diversified = apply_publisher_diversity_cap(
        [(item, reason) for _, item, reason in scored_candidates],
        limit=max(1, limit),
        max_per_publisher=MAX_PER_DOMAIN_OR_AUTHOR,
    )

    saved_article_ids: set[UUID] = set()
    if user is not None:
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user).values_list("article_id", flat=True)
        )
    translations = (
        _lookup_card_translations([item.id for item, _ in diversified], preferred_lang)
        if include_cached_translations
        else {}
    )
    author_lookup = _lookup_card_authors([item for item, _ in diversified[:limit]])
    return [
        _serialize_card(
            item,
            reason,
            saved_article_ids=saved_article_ids,
            translations=translations,
            preferred_lang=preferred_lang if include_cached_translations else None,
            author_lookup=author_lookup,
        )
        for item, reason in diversified[:limit]
    ]
