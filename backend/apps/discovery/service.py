import base64
import json
import logging
import math
import re
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any
from urllib.parse import urlsplit
from uuid import UUID

import feedparser
import httpx
from django.db import connection, transaction
from django.db.models import Q, QuerySet
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.embeddings import EMBEDDING_DIMENSIONS, format_pgvector_literal
from apps.discovery.models import (
    CatalogItem,
    DiscoverySource,
    EditorialPick,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    UserDiscoveryFeedback,
    UserPreference,
    UserSignal,
)
from apps.discovery.reranker import (
    GoogleRankingAPIClient,
    RerankCandidate,
)
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.models import CanonicalArticle, LibraryItem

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
    "top_picks": ("Top Picks", "Curated long-form essays and reports", "carousel_hero"),
    "for_you": ("For You", "Tailored to your reading interests", "carousel_standard"),
    "because_you_read": ("Because You Read", None, "carousel_standard"),
    "trending": ("Trending", "Widely read right now", "carousel_standard"),
    "favorite_authors": ("Favorite Authors", "Recent writing from authors you read", "carousel_compact"),
    "timeless_classics": ("Timeless Classics", "Enduring essays worth revisiting", "carousel_compact"),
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
            slug = str(entry.get("slug") or "").strip() or slugify_token(name)
        else:
            name = str(entry).strip()
            slug = slugify_token(name)
        if name and slug not in seen:
            seen.add(slug)
            result.append({"name": name, "slug": slug})
    return result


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
    word_count: int = 1125,
    cover_image_url: str | None = None,
    quality_score: float = 0.8,
    is_timeless_classic: bool = False,
    embedding: list[float] | None = None,
) -> CatalogItem:
    """Create or update a Zone A public_full CanonicalArticle + CatalogItem with SSRF & dedup guards."""
    safe_url = assert_safe_public_url(raw_url)
    canonical_url, url_hash = canonicalize_url(safe_url)
    domain = (urlsplit(canonical_url).hostname or "").lower()
    norm_authors = normalize_authors(authors)
    norm_topics = normalize_topics(
        topics if topics is not None else (source.default_topics if source else [])
    )
    pub_dt = published_at or timezone.now()
    reading_minutes = max(1, round(word_count / READING_WPM)) if word_count else 5
    clean_summary = re.sub(r"<[^>]+>", " ", summary or "")
    clean_summary = re.sub(r"\s+", " ", clean_summary).strip()[:320]

    with transaction.atomic():
        article, _ = CanonicalArticle.objects.get_or_create(
            url_hash=url_hash,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            defaults={
                "source_type": detect_source_type(canonical_url),
                "canonical_url": canonical_url,
                "source_domain": domain,
                "title": title.strip()[:500],
                "authors": [a["name"] for a in norm_authors],
                "published_at": pub_dt,
                "detected_language": detected_language or "en",
                "access_state": CanonicalArticle.AccessState.PUBLIC_FULL,
                "word_count": word_count,
            },
        )
        if article.access_state != CanonicalArticle.AccessState.PUBLIC_FULL:
            raise ValueError(
                f"Cannot ingest non-public_full article ({article.access_state}) into Zone A catalog."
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
                "published_at": pub_dt,
                "quality_score": quality_score,
                "is_timeless_classic": is_timeless_classic,
                "embedding": embedding,
            },
        )
        if not created:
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
            if embedding is not None and item.embedding is None:
                item.embedding = embedding
                updated_fields.append("embedding")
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
    """Zero-user cold-start ingestion from a compliant public RSS/Atom feed."""
    if not source.is_active:
        return []
    assert_safe_public_url(source.feed_url)

    try:
        raw_xml = feed_xml if feed_xml is not None else http_get(source.feed_url)
    except Exception:
        source.consecutive_failures += 1
        source.last_polled_at = timezone.now()
        source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
        raise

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
        pub_dt = timezone.now()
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
                embedding=story.get("embedding"),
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
            word_count=int(entry.get("word_count", 1350)),
            quality_score=float(entry.get("quality_score", 0.9)),
            is_timeless_classic=is_classic,
            embedding=entry.get("embedding"),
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


def _recompute_platform_engagement(
    catalog_item: CatalogItem,
    *,
    now: datetime | None = None,
    min_unique_users: int = MIN_TRENDING_UNIQUE_USERS,
) -> None:
    """Recompute time-decayed Zone A engagement aggregates excluding anomaly-flagged bursts."""
    ts = now or timezone.now()
    windows = [
        (PlatformEngagementSignal.WindowBucket.HOURS_24, timedelta(hours=24), 12.0),
        (PlatformEngagementSignal.WindowBucket.DAYS_7, timedelta(days=7), 72.0),
    ]
    for bucket, delta, half_life_hours in windows:
        cutoff = ts - delta
        signals = list(
            UserSignal.objects.filter(
                catalog_item=catalog_item,
                is_anomaly_flagged=False,
                created_at__gte=cutoff,
            )
        )
        counts: dict[str, set[UUID]] = {et: set() for et in EVENT_WEIGHTS}
        unique_users: set[UUID] = set()
        decayed_score = 0.0

        for sig in signals:
            unique_users.add(sig.user_id)
            if sig.event_type in counts:
                counts[sig.event_type].add(sig.user_id)
            weight = EVENT_WEIGHTS.get(sig.event_type, 1.0)
            age_hours = max(0.0, (ts - sig.created_at).total_seconds() / 3600.0)
            decay = math.exp(-math.log(2.0) * age_hours / half_life_hours)
            decayed_score += weight * decay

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


def _update_user_interest_embedding(user: UserProfile, pref: UserPreference) -> None:
    if not pref.personalization_enabled:
        return
    qs = UserSignal.objects.select_related("catalog_item").filter(
        user=user,
        is_anomaly_flagged=False,
    )
    if pref.last_reset_at is not None:
        qs = qs.filter(created_at__gt=pref.last_reset_at)
    recent_signals = list(qs.order_by("-created_at")[:25])

    vectors: list[tuple[list[float], float]] = []
    for sig in recent_signals:
        emb = sig.catalog_item.embedding
        if isinstance(emb, list) and emb:
            weight = EVENT_WEIGHTS.get(sig.event_type, 1.0)
            vectors.append((emb, weight))

    if not vectors:
        return
    dim = len(vectors[0][0])
    total_w = 0.0
    centroid = [0.0] * dim
    for vec, w in vectors:
        if len(vec) != dim:
            continue
        for i in range(dim):
            centroid[i] += float(vec[i]) * w
        total_w += w
    if total_w > 0.0:
        pref.interest_embedding = [round(v / total_w, 6) for v in centroid]
        pref.save(update_fields=["interest_embedding", "updated_at"])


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
    ts = now or timezone.now()
    if event_type not in EVENT_WEIGHTS:
        return False

    # Dwell threshold guard for valid_read / valid_listen
    if (
        event_type in {UserSignal.EventType.VALID_READ, UserSignal.EventType.VALID_LISTEN}
        and dwell_seconds is not None
        and dwell_seconds < MIN_VALID_DWELL_SECONDS
    ):
        return False

    try:
        item = CatalogItem.objects.select_related("article").get(
            id=catalog_item_id,
            is_dead_link=False,
            is_suppressed=False,
        )
    except CatalogItem.DoesNotExist:
        return False

    if (
        item.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
        or item.article.access_state != CanonicalArticle.AccessState.PUBLIC_FULL
    ):
        return False

    # Bot / burst anomaly detection
    burst_cutoff = ts - timedelta(seconds=BOT_BURST_WINDOW_SECONDS)
    recent_count = UserSignal.objects.filter(user=user, created_at__gte=burst_cutoff).count()
    is_anomaly = recent_count >= BOT_BURST_MAX_EVENTS

    with transaction.atomic():
        _, created = UserSignal.objects.get_or_create(
            user=user,
            catalog_item=item,
            event_type=event_type,
            defaults={
                "dwell_seconds": dwell_seconds,
                "is_anomaly_flagged": is_anomaly,
                "created_at": ts,
            },
        )
        if created and not is_anomaly:
            _recompute_platform_engagement(item, now=ts, min_unique_users=min_unique_users)
            pref, _ = UserPreference.objects.get_or_create(user=user)
            _update_user_interest_embedding(user, pref)

    return not is_anomaly


def get_or_create_preferences(user: UserProfile) -> UserPreference:
    pref, _ = UserPreference.objects.get_or_create(user=user)
    return pref


def get_dismissed_counts(user: UserProfile) -> dict[str, int]:
    counts = {"articles": 0, "authors": 0, "sources": 0, "topics": 0}
    mapping = {
        UserDiscoveryFeedback.TargetType.ARTICLE: "articles",
        UserDiscoveryFeedback.TargetType.AUTHOR: "authors",
        UserDiscoveryFeedback.TargetType.SOURCE: "sources",
        UserDiscoveryFeedback.TargetType.TOPIC: "topics",
    }
    for fb in UserDiscoveryFeedback.objects.filter(user=user):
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
    return pref


def submit_feedback(
    *,
    user: UserProfile,
    action: str,
    target_type: str,
    target_value: str,
) -> bool:
    """Apply or undo 'Not Interested' feedback idempotently."""
    clean_value = target_value.strip()
    if target_type in {
        UserDiscoveryFeedback.TargetType.AUTHOR,
        UserDiscoveryFeedback.TargetType.TOPIC,
    }:
        clean_value = slugify_token(clean_value)
    elif target_type == UserDiscoveryFeedback.TargetType.SOURCE:
        clean_value = clean_value.lower()

    if action == "not_interested":
        UserDiscoveryFeedback.objects.get_or_create(
            user=user,
            target_type=target_type,
            target_value=clean_value,
            defaults={"feedback_kind": "not_interested"},
        )
        return True
    if action == "undo_not_interested":
        UserDiscoveryFeedback.objects.filter(
            user=user,
            target_type=target_type,
            target_value=clean_value,
        ).delete()
        return True
    raise ValueError(f"Unsupported feedback action: {action}")


def reset_personalization(user: UserProfile, scope: str) -> UserPreference:
    """Clear personalization history and/or dismissals without touching LibraryItems."""
    pref = get_or_create_preferences(user)
    now = timezone.now()
    with transaction.atomic():
        if scope in {"history", "all"}:
            pref.interest_embedding = None
            pref.last_reset_at = now
            pref.save(update_fields=["interest_embedding", "last_reset_at", "updated_at"])
        if scope in {"dismissals", "all"}:
            UserDiscoveryFeedback.objects.filter(user=user).delete()
    return pref


@dataclass
class _SuppressionFilter:
    articles: set[str]
    authors: set[str]
    sources: set[str]
    topics: set[str]

    def is_suppressed(self, item: CatalogItem) -> bool:
        if item.is_dead_link or item.is_suppressed:
            return True
        if str(item.id) in self.articles or str(item.article_id) in self.articles:
            return True
        if item.source_domain.lower() in self.sources:
            return True
        for author in item.authors or []:
            slug = author.get("slug") if isinstance(author, dict) else slugify_token(str(author))
            if slug and slug in self.authors:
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
    for fb in UserDiscoveryFeedback.objects.filter(user=user):
        if fb.target_type == UserDiscoveryFeedback.TargetType.ARTICLE:
            articles.add(fb.target_value)
        elif fb.target_type == UserDiscoveryFeedback.TargetType.AUTHOR:
            authors.add(fb.target_value)
        elif fb.target_type == UserDiscoveryFeedback.TargetType.SOURCE:
            sources.add(fb.target_value)
        elif fb.target_type == UserDiscoveryFeedback.TargetType.TOPIC:
            topics.add(fb.target_value)
    return _SuppressionFilter(articles, authors, sources, topics)


def _apply_diversity_cap(
    candidates: list[tuple[CatalogItem, dict[str, Any]]],
    limit: int,
    max_per_bucket: int = MAX_PER_DOMAIN_OR_AUTHOR,
) -> list[tuple[CatalogItem, dict[str, Any]]]:
    """Cap cards per source_domain and primary author within a single carousel."""
    domain_counts: dict[str, int] = {}
    author_counts: dict[str, int] = {}
    selected: list[tuple[CatalogItem, dict[str, Any]]] = []
    seen_ids: set[UUID] = set()

    for item, reason in candidates:
        if item.id in seen_ids:
            continue
        domain = item.source_domain.lower()
        primary_author = None
        if item.authors:
            first = item.authors[0]
            primary_author = first.get("slug") if isinstance(first, dict) else slugify_token(str(first))

        if domain_counts.get(domain, 0) >= max_per_bucket:
            continue
        if primary_author and author_counts.get(primary_author, 0) >= max_per_bucket:
            continue

        seen_ids.add(item.id)
        domain_counts[domain] = domain_counts.get(domain, 0) + 1
        if primary_author:
            author_counts[primary_author] = author_counts.get(primary_author, 0) + 1
        selected.append((item, reason))
        if len(selected) >= limit:
            break
    return selected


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


def _serialize_card(
    item: CatalogItem,
    reason: dict[str, Any],
    *,
    saved_article_ids: set[UUID],
    translations: dict[UUID, dict[str, str | None]],
    preferred_lang: str | None,
) -> dict[str, Any]:
    trans = translations.get(item.id)
    should_attach_trans = (
        trans is not None
        and preferred_lang is not None
        and item.detected_language.lower() != preferred_lang.lower()
    )
    return {
        "catalog_item_id": item.id,
        "article_id": item.article_id,
        "canonical_url": item.canonical_url,
        "title": item.title,
        "summary": item.summary,
        "translated_title": trans["translated_title"] if should_attach_trans else None,
        "translated_summary": trans["translated_summary"] if should_attach_trans else None,
        "translation_disclosure": trans["translation_disclosure"] if should_attach_trans else None,
        "authors": normalize_authors(item.authors),
        "source_name": item.source_name,
        "source_domain": item.source_domain,
        "cover_image_url": item.cover_image_url,
        "detected_language": item.detected_language,
        "topics": list(item.topics or []),
        "reading_time_minutes": max(1, item.reading_time_minutes),
        "published_at": item.published_at,
        "reason": reason,
        "is_saved": item.article_id in saved_article_ids,
    }


def _get_user_recent_signals(user: UserProfile, pref: UserPreference) -> list[UserSignal]:
    qs = UserSignal.objects.select_related("catalog_item").filter(
        user=user,
        is_anomaly_flagged=False,
    )
    if pref.last_reset_at is not None:
        qs = qs.filter(created_at__gt=pref.last_reset_at)
    return list(qs.order_by("-created_at")[:50])


STAGE1_RECALL_LIMIT = 100


def _stage1_vector_recall(
    *,
    query_embedding: list[float] | None,
    base_qs: QuerySet[CatalogItem],
    exclude_ids: set[UUID],
    suppression: _SuppressionFilter,
    limit: int = STAGE1_RECALL_LIMIT,
) -> dict[UUID, tuple[CatalogItem, float]]:
    """Stage 1 recall: PostgreSQL pgvector `<=>` cosine distance when on Postgres, else Python cosine_similarity."""
    if not query_embedding:
        return {}

    if connection.vendor == "postgresql" and len(query_embedding) == EMBEDDING_DIMENSIONS:
        try:
            vec_literal = format_pgvector_literal(query_embedding)
            with connection.cursor() as cursor:
                cursor.execute(
                    """
                    SELECT id, (1.0 - (embedding_vec <=> %s::vector)) AS cosine_sim
                    FROM discovery_catalog_item
                    WHERE embedding_vec IS NOT NULL
                      AND is_dead_link = FALSE
                      AND is_suppressed = FALSE
                    ORDER BY embedding_vec <=> %s::vector ASC
                    LIMIT %s
                    """,
                    [vec_literal, vec_literal, int(limit)],
                )
                rows = cursor.fetchall()
            if rows:
                sim_by_id: dict[UUID, float] = {}
                ordered_ids: list[UUID] = []
                for raw_id, raw_sim in rows:
                    item_uuid = raw_id if isinstance(raw_id, UUID) else UUID(str(raw_id))
                    if item_uuid in exclude_ids:
                        continue
                    sim_by_id[item_uuid] = float(raw_sim or 0.0)
                    ordered_ids.append(item_uuid)

                items_by_id = {
                    item.id: item
                    for item in base_qs.filter(id__in=ordered_ids)
                    if not suppression.is_suppressed(item)
                }
                return {
                    item_id: (items_by_id[item_id], sim_by_id[item_id])
                    for item_id in ordered_ids
                    if item_id in items_by_id
                }
        except Exception as exc:
            logger.warning("pgvector Stage 1 recall failed; falling back to Python cosine: %s", exc)

    # SQLite or non-768-dim fallback: Python cosine similarity
    scored: list[tuple[float, CatalogItem]] = []
    for item in base_qs:
        if item.id in exclude_ids or suppression.is_suppressed(item):
            continue
        if not item.embedding:
            continue
        sim = cosine_similarity(query_embedding, item.embedding)
        scored.append((sim, item))
    scored.sort(key=lambda pair: pair[0], reverse=True)
    return {item.id: (item, sim) for sim, item in scored[:limit]}


def _build_for_you_query(pref: UserPreference, recent_signals: list[UserSignal]) -> str:
    parts: list[str] = []
    topics = normalize_topics(pref.preferred_topics)
    if topics:
        parts.append(f"Topics: {', '.join(topics[:8])}")
    recent_titles = [
        sig.catalog_item.title.strip()
        for sig in recent_signals[:5]
        if sig.catalog_item and sig.catalog_item.title
    ]
    if recent_titles:
        parts.append(f"Recently read: {'; '.join(recent_titles)}")
    return " | ".join(parts).strip()


def _build_anchor_query(anchor: CatalogItem) -> str:
    parts: list[str] = []
    if anchor.title:
        parts.append(anchor.title.strip())
    if anchor.summary:
        parts.append(anchor.summary.strip()[:300])
    topics = normalize_topics(anchor.topics)
    if topics:
        parts.append(f"Topics: {', '.join(topics[:6])}")
    return " | ".join(parts).strip()


def _assemble_section_candidates(
    section_key: str,
    *,
    user: UserProfile | None,
    pref: UserPreference | None,
    recent_signals: list[UserSignal],
    suppression: _SuppressionFilter,
    now: datetime,
    reranker: GoogleRankingAPIClient | None = None,
) -> tuple[list[tuple[CatalogItem, dict[str, Any]]], str | None]:
    """Return ordered (CatalogItem, RecommendationReason dict) candidates and optional subtitle override."""
    base_qs = CatalogItem.objects.select_related("article").filter(
        is_dead_link=False,
        is_suppressed=False,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )

    if section_key == "top_picks":
        picks = (
            EditorialPick.objects.select_related("catalog_item", "catalog_item__article")
            .filter(
                section_key=EditorialPick.SectionKey.TOP_PICKS,
                is_active=True,
                starts_at__lte=now,
            )
            .filter(Q(ends_at__isnull=True) | Q(ends_at__gt=now))
            .order_by("priority", "-starts_at")
        )
        candidates: list[tuple[CatalogItem, dict[str, Any]]] = []
        for pick in picks:
            if not suppression.is_suppressed(pick.catalog_item):
                candidates.append(
                    (
                        pick.catalog_item,
                        {
                            "reason_type": "editorial_pick",
                            "label": "Editorial Pick",
                            "is_external_signal": False,
                            "anchor_article_id": None,
                        },
                    )
                )
        return candidates, None

    if section_key == "timeless_classics":
        picks = (
            EditorialPick.objects.select_related("catalog_item", "catalog_item__article")
            .filter(
                section_key=EditorialPick.SectionKey.TIMELESS_CLASSICS,
                is_active=True,
                starts_at__lte=now,
            )
            .filter(Q(ends_at__isnull=True) | Q(ends_at__gt=now))
            .order_by("priority", "-starts_at")
        )
        seen: set[UUID] = set()
        candidates = []
        for pick in picks:
            if not suppression.is_suppressed(pick.catalog_item):
                seen.add(pick.catalog_item.id)
                candidates.append(
                    (
                        pick.catalog_item,
                        {
                            "reason_type": "timeless_classic",
                            "label": "Timeless Classic",
                            "is_external_signal": False,
                            "anchor_article_id": None,
                        },
                    )
                )
        for item in base_qs.filter(is_timeless_classic=True).order_by("-quality_score", "-published_at"):
            if item.id not in seen and not suppression.is_suppressed(item):
                candidates.append(
                    (
                        item,
                        {
                            "reason_type": "timeless_classic",
                            "label": "Timeless Classic",
                            "is_external_signal": False,
                            "anchor_article_id": None,
                        },
                    )
                )
        return candidates, None

    if section_key == "trending":
        # 1. Platform trending ONLY if meets_min_threshold=True (never fabricate!)
        platform_rows = (
            PlatformEngagementSignal.objects.select_related("catalog_item", "catalog_item__article")
            .filter(
                window_bucket=PlatformEngagementSignal.WindowBucket.HOURS_24,
                meets_min_threshold=True,
            )
            .order_by("-decayed_score")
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

        # 2. Honest External Trending fallback (e.g., Hacker News) when platform volume is below threshold
        ext_rows = (
            ExternalTrendSignal.objects.select_related("catalog_item", "catalog_item__article")
            .order_by("external_rank", "-external_score", "-captured_at")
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

    # Personalized sections require authenticated user with personalization_enabled=True
    if user is None or pref is None or not pref.personalization_enabled:
        return [], None

    read_item_ids = {sig.catalog_item_id for sig in recent_signals}

    if section_key == "for_you":
        preferred_topics = set(normalize_topics(pref.preferred_topics))
        if not recent_signals and not preferred_topics:
            return [], None

        # Collect topic & author affinity from recent signals
        topic_affinity: dict[str, float] = {t: 1.5 for t in preferred_topics}
        author_affinity: dict[str, float] = {}
        for sig in recent_signals:
            w = EVENT_WEIGHTS.get(sig.event_type, 1.0)
            for t in sig.catalog_item.topics or []:
                slug = slugify_token(str(t))
                topic_affinity[slug] = topic_affinity.get(slug, 0.0) + w
            for a in normalize_authors(sig.catalog_item.authors):
                author_affinity[a["slug"]] = author_affinity.get(a["slug"], 0.0) + w

        # Stage 1: Vector recall (pgvector <=> on Postgres, Python cosine on SQLite)
        vector_recall = _stage1_vector_recall(
            query_embedding=pref.interest_embedding,
            base_qs=base_qs,
            exclude_ids=read_item_ids,
            suppression=suppression,
        )

        # Merge vector recall with topic/author affinity recall
        candidate_pool: dict[UUID, CatalogItem] = {
            item_id: item for item_id, (item, _) in vector_recall.items()
        }
        for item in base_qs:
            if item.id in read_item_ids or item.id in candidate_pool or suppression.is_suppressed(item):
                continue
            candidate_pool[item.id] = item

        stage1_candidates: list[RerankCandidate] = []
        for item in candidate_pool.values():
            sim = (
                vector_recall[item.id][1]
                if item.id in vector_recall
                else cosine_similarity(pref.interest_embedding, item.embedding)
            )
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

            if sim <= 0.1 and topic_score <= 0.0 and author_score <= 0.0:
                continue

            freshness = _freshness_decay(item.published_at, now)
            total_score = (sim * 3.0) + (topic_score * 0.6) + (author_score * 0.8) + (
                item.quality_score * 0.5
            ) + (freshness * 0.4)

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
            else:
                anchor = recent_signals[0].catalog_item
                reason = {
                    "reason_type": "because_you_read",
                    "label": f"Because you read {anchor.title}",
                    "is_external_signal": False,
                    "anchor_article_id": anchor.article_id,
                }
            stage1_candidates.append(
                RerankCandidate(item=item, reason=reason, stage1_score=total_score)
            )

        stage1_candidates.sort(key=lambda c: c.stage1_score, reverse=True)
        active_reranker = reranker or GoogleRankingAPIClient()
        rerank_result = active_reranker.rerank(
            stage1_candidates,
            query=_build_for_you_query(pref, recent_signals),
            section_key="for_you",
            query_embedding=pref.interest_embedding,
            max_per_publisher=MAX_PER_DOMAIN_OR_AUTHOR,
            now=now,
            distinct_id=str(user.id),
        )
        return rerank_result.candidates, None

    if section_key == "because_you_read":
        if not recent_signals:
            return [], None
        anchor = recent_signals[0].catalog_item
        anchor_topics = set(normalize_topics(anchor.topics))
        exclude_ids = read_item_ids | {anchor.id}

        # Stage 1: Vector recall (pgvector <=> on Postgres, Python cosine on SQLite)
        vector_recall = _stage1_vector_recall(
            query_embedding=anchor.embedding,
            base_qs=base_qs,
            exclude_ids=exclude_ids,
            suppression=suppression,
        )

        candidate_pool = {item_id: item for item_id, (item, _) in vector_recall.items()}
        for item in base_qs:
            if item.id in exclude_ids or item.id in candidate_pool or suppression.is_suppressed(item):
                continue
            candidate_pool[item.id] = item

        stage1_candidates = []
        for item in candidate_pool.values():
            sim = (
                vector_recall[item.id][1]
                if item.id in vector_recall
                else cosine_similarity(anchor.embedding, item.embedding)
            )
            overlap = len(anchor_topics.intersection(normalize_topics(item.topics)))
            if sim <= 0.15 and overlap == 0:
                continue
            score = (sim * 4.0) + (overlap * 1.2) + (item.quality_score * 0.3)
            stage1_candidates.append(
                RerankCandidate(
                    item=item,
                    reason={
                        "reason_type": "because_you_read",
                        "label": f"Because you read {anchor.title}",
                        "is_external_signal": False,
                        "anchor_article_id": anchor.article_id,
                    },
                    stage1_score=score,
                )
            )
        stage1_candidates.sort(key=lambda c: c.stage1_score, reverse=True)
        active_reranker = reranker or GoogleRankingAPIClient()
        rerank_result = active_reranker.rerank(
            stage1_candidates,
            query=_build_anchor_query(anchor),
            section_key="because_you_read",
            query_embedding=anchor.embedding,
            max_per_publisher=MAX_PER_DOMAIN_OR_AUTHOR,
            now=now,
            distinct_id=str(user.id),
        )
        subtitle = f"Because you read {anchor.title}"
        return rerank_result.candidates, subtitle

    if section_key == "favorite_authors":
        if not recent_signals:
            return [], None
        read_authors: dict[str, str] = {}
        for sig in recent_signals:
            for a in normalize_authors(sig.catalog_item.authors):
                read_authors.setdefault(a["slug"], a["name"])
        if not read_authors:
            return [], None

        candidates = []
        for item in base_qs.order_by("-published_at"):
            if item.id in read_item_ids or suppression.is_suppressed(item):
                continue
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
    reranker: GoogleRankingAPIClient | None = None,
) -> dict[str, Any]:
    """Assemble the Section-based Editorial Discover feed with two-stage recall & reranking."""
    ts = now or timezone.now()
    pref = get_or_create_preferences(user) if user is not None else None
    recent_signals = _get_user_recent_signals(user, pref) if (user and pref) else []
    suppression = _load_suppression_filter(user)
    personalization_state = determine_personalization_state(user, pref, recent_signals)
    active_reranker = reranker or GoogleRankingAPIClient()

    saved_article_ids: set[UUID] = set()
    if user is not None:
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user).values_list("article_id", flat=True)
        )

    assembled_sections: list[tuple[str, str, str | None, str, bool, list[tuple[CatalogItem, dict[str, Any]]]]] = []
    all_item_ids: list[UUID] = []

    for section_key in VALID_SECTION_KEYS:
        candidates, subtitle_override = _assemble_section_candidates(
            section_key,
            user=user,
            pref=pref,
            recent_signals=recent_signals,
            suppression=suppression,
            now=ts,
            reranker=active_reranker,
        )
        capped = _apply_diversity_cap(
            candidates,
            limit=limit_per_section + 1,
            max_per_bucket=MAX_PER_DOMAIN_OR_AUTHOR,
        )
        has_more = len(capped) > limit_per_section
        page_items = capped[:limit_per_section]
        if not page_items:
            continue
        title, default_subtitle, layout = SECTION_META[section_key]
        assembled_sections.append(
            (section_key, title, subtitle_override or default_subtitle, layout, has_more, page_items)
        )
        all_item_ids.extend(item.id for item, _ in page_items)

    translations = _lookup_card_translations(all_item_ids, preferred_lang)

    sections_payload = []
    for section_key, title, subtitle, layout, has_more, page_items in assembled_sections:
        cards = [
            _serialize_card(
                item,
                reason,
                saved_article_ids=saved_article_ids,
                translations=translations,
                preferred_lang=preferred_lang,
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

    return {
        "personalization_state": personalization_state,
        "generated_at": ts,
        "sections": sections_payload,
    }


def _encode_cursor(offset: int) -> str:
    raw = json.dumps({"offset": offset}).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii")


def _decode_cursor(cursor: str | None) -> int:
    if not cursor:
        return 0
    try:
        payload = json.loads(base64.urlsafe_b64decode(cursor.encode("ascii")).decode("utf-8"))
        offset = int(payload["offset"])
        if offset < 0:
            raise ValueError("negative offset")
        return offset
    except Exception as exc:
        raise ValueError("Invalid pagination cursor") from exc


def get_discover_section_page(
    *,
    section_key: str,
    user: UserProfile | None,
    preferred_lang: str | None = None,
    cursor: str | None = None,
    limit: int = 20,
    now: datetime | None = None,
    reranker: GoogleRankingAPIClient | None = None,
) -> dict[str, Any]:
    """Return a paginated 'See All' list for a single Discover section with diversity cap."""
    if section_key not in SECTION_META:
        raise KeyError(f"Unknown section_key: {section_key}")
    offset = _decode_cursor(cursor)
    ts = now or timezone.now()
    pref = get_or_create_preferences(user) if user is not None else None
    recent_signals = _get_user_recent_signals(user, pref) if (user and pref) else []
    suppression = _load_suppression_filter(user)
    active_reranker = reranker or GoogleRankingAPIClient()

    candidates, _ = _assemble_section_candidates(
        section_key,
        user=user,
        pref=pref,
        recent_signals=recent_signals,
        suppression=suppression,
        now=ts,
        reranker=active_reranker,
    )
    capped_candidates = _apply_diversity_cap(
        candidates,
        limit=max(len(candidates), offset + limit + 1),
        max_per_bucket=MAX_PER_DOMAIN_OR_AUTHOR,
    )
    page_slice = capped_candidates[offset : offset + limit]
    next_cursor = (
        _encode_cursor(offset + limit) if (offset + limit) < len(capped_candidates) else None
    )

    saved_article_ids: set[UUID] = set()
    if user is not None:
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user).values_list("article_id", flat=True)
        )
    translations = _lookup_card_translations([item.id for item, _ in page_slice], preferred_lang)
    title = SECTION_META[section_key][0]
    cards = [
        _serialize_card(
            item,
            reason,
            saved_article_ids=saved_article_ids,
            translations=translations,
            preferred_lang=preferred_lang,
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
    user: UserProfile | None = None,
    limit: int = 5,
    preferred_lang: str | None = None,
    reranker: GoogleRankingAPIClient | None = None,
    now: datetime | None = None,
) -> list[dict[str, Any]]:
    """Two-stage related-articles retrieval: Stage 1 pgvector/cosine recall -> Stage 2 Ranking API + diversity cap."""
    ts = now or timezone.now()
    anchor = anchor_item
    if anchor is None and article_id is not None:
        anchor = (
            CatalogItem.objects.select_related("article")
            .filter(
                article_id=article_id,
                is_dead_link=False,
                is_suppressed=False,
                article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            )
            .first()
        )
    if anchor is None:
        return []

    suppression = _load_suppression_filter(user)
    base_qs = CatalogItem.objects.select_related("article").filter(
        is_dead_link=False,
        is_suppressed=False,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    exclude_ids = {anchor.id}

    # Stage 1: Vector recall (pgvector <=> on Postgres, Python cosine on SQLite)
    vector_recall = _stage1_vector_recall(
        query_embedding=anchor.embedding,
        base_qs=base_qs,
        exclude_ids=exclude_ids,
        suppression=suppression,
    )

    candidate_pool: dict[UUID, CatalogItem] = {
        item_id: item for item_id, (item, _) in vector_recall.items()
    }
    for item in base_qs:
        if item.id in exclude_ids or item.id in candidate_pool or suppression.is_suppressed(item):
            continue
        candidate_pool[item.id] = item

    anchor_topics = set(normalize_topics(anchor.topics))
    anchor_authors = {a["slug"] for a in normalize_authors(anchor.authors)}

    stage1_candidates: list[RerankCandidate] = []
    for item in candidate_pool.values():
        sim = (
            vector_recall[item.id][1]
            if item.id in vector_recall
            else cosine_similarity(anchor.embedding, item.embedding)
        )
        matched_topics = sorted(anchor_topics.intersection(normalize_topics(item.topics)))
        matched_authors = [
            a for a in normalize_authors(item.authors) if a["slug"] in anchor_authors
        ]
        if sim <= 0.15 and not matched_topics and not matched_authors:
            continue

        freshness = _freshness_decay(item.published_at, ts)
        score = (
            (sim * 4.0)
            + (len(matched_topics) * 1.2)
            + (len(matched_authors) * 1.5)
            + (item.quality_score * 0.3)
            + (freshness * 0.2)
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
                "reason_type": "because_you_read",
                "label": f"Because you read {anchor.title}",
                "is_external_signal": False,
                "anchor_article_id": anchor.article_id,
            }
        stage1_candidates.append(RerankCandidate(item=item, reason=reason, stage1_score=score))

    if not stage1_candidates:
        return []

    stage1_candidates.sort(key=lambda c: c.stage1_score, reverse=True)
    active_reranker = reranker or GoogleRankingAPIClient()
    rerank_result = active_reranker.rerank(
        stage1_candidates,
        query=_build_anchor_query(anchor),
        section_key="related_articles",
        query_embedding=anchor.embedding,
        top_n=max(1, limit),
        max_per_publisher=MAX_PER_DOMAIN_OR_AUTHOR,
        now=ts,
        distinct_id=str(user.id) if user is not None else "anonymous",
    )

    saved_article_ids: set[UUID] = set()
    if user is not None:
        saved_article_ids = set(
            LibraryItem.objects.filter(user=user).values_list("article_id", flat=True)
        )
    translations = _lookup_card_translations(
        [item.id for item, _ in rerank_result.candidates], preferred_lang
    )
    return [
        _serialize_card(
            item,
            reason,
            saved_article_ids=saved_article_ids,
            translations=translations,
            preferred_lang=preferred_lang,
        )
        for item, reason in rerank_result.candidates[:limit]
    ]
