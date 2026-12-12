"""Management command & service helpers to seed curated Discovery sources and ingest RSS/Atom feeds.

Usage:
    python manage.py sync_discovery_supply [--seed-only] [--limit N] [--max-entries-per-feed M]
"""

from __future__ import annotations

import html
import re
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any
from urllib.parse import urlsplit

import feedparser
import httpx
from django.core.management.base import BaseCommand, CommandParser
from django.db import transaction
from django.utils import timezone

from apps.discovery.catalog_seed import CURATED_SOURCES, CuratedSource
from apps.discovery.models import AuthorIdentity, AuthorProfile, CatalogItem, DiscoverySource
from apps.discovery.registry import (
    normalize_author_name,
    normalize_domain,
    resolve_or_upsert_author,
    resolve_or_upsert_publisher,
    upsert_author_identity,
)
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.models import CanonicalArticle

MAX_FEED_TIMEOUT_SECONDS = 8.0
DEFAULT_MAX_ENTRIES_PER_FEED = 15
READING_WPM = 225
USER_AGENT = "ReaderPodBot/1.0 (+https://readerpod.app)"

_HTML_TAG_RE = re.compile(r"<[^>]+>")
_WHITESPACE_RE = re.compile(r"\s+")
_SLUG_RE = re.compile(r"[^a-z0-9]+")

FeedFetcher = Callable[[str, float], str]


@dataclass
class SyncSupplySummary:
    """Structured counters returned by ``sync_discovery_supply``."""

    sources_seeded: int = 0
    sources_created: int = 0
    publishers_upserted: int = 0
    publishers_created: int = 0
    authors_upserted: int = 0
    authors_created: int = 0
    feeds_fetched: int = 0
    feeds_failed: int = 0
    feeds_skipped_policy: int = 0
    feeds_skipped_inactive: int = 0
    items_ingested: int = 0
    items_created: int = 0
    items_updated: int = 0
    items_deduplicated: int = 0
    items_skipped_policy: int = 0


def _slugify(value: str) -> str:
    cleaned = _SLUG_RE.sub("-", (value or "").strip().lower()).strip("-")
    return cleaned or "unknown"


def _strip_html(raw: str) -> str:
    if not raw:
        return ""
    unescaped = html.unescape(raw)
    without_tags = _HTML_TAG_RE.sub(" ", unescaped)
    return _WHITESPACE_RE.sub(" ", without_tags).strip()


_NAME_TOKEN_RE = re.compile(r"^[^\W\d_](?:[^\W\d_]|['’\-.])*$", re.UNICODE)
_ROLE_OR_INSTITUTION_RE = re.compile(
    r"\b(?:phd|dr|professor|researcher|research|associate|assistant|fellow|director|editor|manager|"
    r"university|institute|center|centre|department|school|consumer|reports|illustrations?|produced|producer|production|read)\b",
    re.IGNORECASE,
)


def _clean_byline_person_segment(segment: str) -> str:
    clean = " ".join((segment or "").split()).strip()
    clean = re.sub(r"^written\s+by\s+", "", clean, flags=re.IGNORECASE).strip()
    clean = re.sub(r"^read\s+by\s+", "", clean, flags=re.IGNORECASE).strip()
    clean = re.sub(r"^for\s+[A-Z][\w.&'’ -]+$", "", clean, flags=re.IGNORECASE).strip()
    clean = re.sub(r"\s+for\s+[A-Z][\w.&'’ -]+$", "", clean, flags=re.IGNORECASE).strip()
    clean = re.sub(r"\((?:[A-Z]\.)+\)\s*", "", clean).strip()
    return clean.strip(".; ")


def _looks_like_role_or_institution(segment: str) -> bool:
    return bool(_ROLE_OR_INSTITUTION_RE.search(segment or ""))


def _looks_like_natural_person_name(name: str) -> bool:
    clean = " ".join((name or "").split()).strip()
    if len(clean) < 3 or re.search(r"[|@#*_+=\[\]{}<>]", clean):
        return False
    tokens = clean.split(" ")
    return 2 <= len(tokens) <= 5 and all(_NAME_TOKEN_RE.match(token) for token in tokens)


def _split_compound_byline_people(name: str) -> list[str]:
    clean = " ".join((name or "").split()).strip()
    if not clean:
        return []
    written_by = re.match(r"^written\s+by\s+(.+?)(?:\s+and\s+read\s+by\s+|(?<=[a-z])and\s+read\s+by\s+).+$", clean, flags=re.IGNORECASE)
    if written_by:
        clean = written_by.group(1)
    written_and_read = re.match(
        r"^written\s+and\s+read\s+by\s+(.+?)(?:\.\s*produced\b|\s+produced\b|$)",
        clean,
        flags=re.IGNORECASE,
    )
    if written_and_read:
        clean = written_and_read.group(1)

    rough_parts: list[str] = []
    for part in re.split(r"[;,]", re.sub(r"\s*,\s*and\s+", ", ", clean)):
        if _looks_like_role_or_institution(part):
            rough_parts.append(part)
        else:
            rough_parts.extend(re.split(r"\s+\band\s+", part, flags=re.IGNORECASE))

    people: list[str] = []
    seen: set[str] = set()
    for part in rough_parts:
        person = _clean_byline_person_segment(part)
        if not person or person.lower().startswith("the ") or _looks_like_role_or_institution(person):
            continue
        if not _looks_like_natural_person_name(person):
            continue
        key = normalize_author_name(person)
        if key and key not in seen:
            seen.add(key)
            people.append(person)
    return people


def _expand_compound_byline_name(name: str) -> list[str]:
    """Split publisher compound bylines without treating organizations as people."""
    clean = " ".join((name or "").split()).strip()
    if not clean:
        return []
    return _split_compound_byline_people(clean) or [clean]


def _normalize_entry_authors(entry: Any, fallback_author: str = "") -> list[dict[str, str]]:
    raw_names: list[str] = []
    entry_authors = entry.get("authors")
    if isinstance(entry_authors, list):
        for author_obj in entry_authors:
            if isinstance(author_obj, dict):
                name = str(author_obj.get("name") or "").strip()
            else:
                name = str(author_obj or "").strip()
            if name:
                raw_names.append(name)
    single_author = str(entry.get("author") or "").strip()
    if single_author and single_author not in raw_names:
        raw_names.append(single_author)
    if not raw_names and fallback_author.strip():
        raw_names.append(fallback_author.strip())

    expanded_names: list[str] = []
    for raw_name in raw_names:
        for expanded in _expand_compound_byline_name(raw_name):
            if expanded and expanded not in expanded_names:
                expanded_names.append(expanded)

    result: list[dict[str, str]] = []
    seen_slugs: set[str] = set()
    for name in expanded_names:
        slug = _slugify(name)
        if slug not in seen_slugs:
            seen_slugs.add(slug)
            result.append({"name": name, "slug": slug})
    return result


def _extract_entry_published_at(entry: Any) -> datetime | None:
    """Return real parsed publish date or None when missing (Issue #11 §3B: never fabricate now())."""
    for field in ("published_parsed", "updated_parsed"):
        parsed_time = entry.get(field)
        if parsed_time:
            try:
                dt = datetime(
                    parsed_time.tm_year,
                    parsed_time.tm_mon,
                    parsed_time.tm_mday,
                    parsed_time.tm_hour,
                    parsed_time.tm_min,
                    parsed_time.tm_sec,
                    tzinfo=UTC,
                )
                if 1995 <= dt.year <= 2100:
                    return dt
            except (TypeError, ValueError):
                continue
    return None


def _extract_entry_cover_image(entry: Any) -> str | None:
    for key in ("media_content", "media_thumbnail"):
        media_list = entry.get(key)
        if isinstance(media_list, list):
            for media in media_list:
                if not isinstance(media, dict):
                    continue
                url = str(media.get("url") or "").strip()
                medium = str(media.get("medium") or "").lower()
                mime = str(media.get("type") or "").lower()
                if url.startswith(("http://", "https://")) and (
                    not medium or medium == "image" or mime.startswith("image/")
                ):
                    return url
    enclosures = entry.get("enclosures")
    if isinstance(enclosures, list):
        for enc in enclosures:
            if not isinstance(enc, dict):
                continue
            href = str(enc.get("href") or enc.get("url") or "").strip()
            mime = str(enc.get("type") or "").lower()
            if href.startswith(("http://", "https://")) and mime.startswith("image/"):
                return href
    return None


def _extract_entry_body_text(entry: Any) -> str:
    content_list = entry.get("content")
    if isinstance(content_list, list) and content_list:
        first = content_list[0]
        if isinstance(first, dict) and first.get("value"):
            return _strip_html(str(first["value"]))
    return _strip_html(str(entry.get("summary") or entry.get("description") or ""))


def default_fetch_feed(url: str, timeout: float = MAX_FEED_TIMEOUT_SECONDS) -> str:
    """Fetch a public RSS/Atom XML feed over HTTP with a strict <= 8s timeout."""
    safe_timeout = min(max(float(timeout), 0.5), MAX_FEED_TIMEOUT_SECONDS)
    response = httpx.get(
        url,
        timeout=safe_timeout,
        follow_redirects=True,
        headers={
            "User-Agent": USER_AGENT,
            "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.8",
        },
    )
    response.raise_for_status()
    return response.text


def _curated_discovery_source_category(curated: CuratedSource) -> str:
    if curated.source_category:
        return curated.source_category
    host = normalize_domain(curated.domain)
    feed_host = normalize_domain(urlsplit(curated.feed_url).hostname or "")
    hosts = {host, feed_host}
    if any(candidate == "medium.com" or candidate.endswith(".medium.com") for candidate in hosts):
        return DiscoverySource.SourceCategory.MEDIUM
    if any(candidate == "x.com" or candidate == "twitter.com" for candidate in hosts):
        return DiscoverySource.SourceCategory.X_ARTICLES
    if curated.kind == "newsletter" or any(candidate == "substack.com" or candidate.endswith(".substack.com") for candidate in hosts):
        return DiscoverySource.SourceCategory.SUBSTACK
    if curated.kind == "publisher":
        return DiscoverySource.SourceCategory.TRADITIONAL_MEDIA
    return DiscoverySource.SourceCategory.INDEPENDENT_BLOG


def seed_curated_sources(
    sources: Sequence[CuratedSource] = CURATED_SOURCES,
    *,
    limit: int | None = None,
) -> tuple[list[tuple[CuratedSource, DiscoverySource]], SyncSupplySummary]:
    """Idempotently upsert curated sources into DiscoverySource, PublisherProfile, and AuthorProfile."""
    selected = list(sources[:limit]) if limit is not None else list(sources)
    summary = SyncSupplySummary()
    seeded_pairs: list[tuple[CuratedSource, DiscoverySource]] = []

    for curated in selected:
        norm_domain = normalize_domain(curated.domain)
        replacement_inherits_operator_pause = DiscoverySource.objects.filter(
            feed_url__in=curated.replaces_feed_urls,
            is_active=False,
            is_withdrawn=False,
        ).exists()
        discovery_source, src_created = DiscoverySource.objects.get_or_create(
            feed_url=curated.feed_url,
            defaults={
                "source_kind": DiscoverySource.SourceKind.RSS,
                "source_category": _curated_discovery_source_category(curated),
                "name": curated.name,
                "site_domain": norm_domain,
                "default_topics": list(curated.topics),
                "language_hint": curated.language,
                "is_active": curated.is_active and not replacement_inherits_operator_pause,
            },
        )
        if not src_created and curated.is_active is False and discovery_source.is_active:
            # An embedded validation block is stronger than an accidental earlier active seed.
            # Operators can re-enable the feed only by refreshing the validated curated contract.
            discovery_source.is_active = False
            discovery_source.save(update_fields=["is_active", "updated_at"])
        if not src_created:
            # Curated seed data is startup input, not authority over runtime lifecycle.
            # Refresh descriptive metadata without reactivating withdrawn/paused sources
            # or overwriting operator-controlled polling/license state.
            discovery_source.source_kind = DiscoverySource.SourceKind.RSS
            discovery_source.source_category = _curated_discovery_source_category(curated)
            discovery_source.name = curated.name
            discovery_source.site_domain = norm_domain
            discovery_source.default_topics = list(curated.topics)
            discovery_source.language_hint = curated.language
            discovery_source.save(
                update_fields=[
                    "source_kind",
                    "source_category",
                    "name",
                    "site_domain",
                    "default_topics",
                    "language_hint",
                    "updated_at",
                ]
            )
        for replaced_feed_url in curated.replaces_feed_urls:
            if replaced_feed_url == curated.feed_url:
                continue
            DiscoverySource.objects.filter(feed_url=replaced_feed_url).exclude(pk=discovery_source.pk).update(
                is_active=False,
                is_withdrawn=True,
                updated_at=timezone.now(),
            )

        summary.sources_seeded += 1
        if src_created:
            summary.sources_created += 1

        publisher, pub_created = resolve_or_upsert_publisher(
            domain=norm_domain,
            display_name=curated.name,
        )
        if not publisher.feed_url:
            publisher.feed_url = curated.feed_url
            publisher.save(update_fields=["feed_url", "updated_at"])
        summary.publishers_upserted += 1
        if pub_created:
            summary.publishers_created += 1

        author_display_name = curated.author_name.strip() or (
            curated.name if curated.kind == "author" else ""
        )
        if author_display_name:
            trusted_migration_author = find_trusted_curated_migration_author(
                display_name=author_display_name,
                same_as_urls=curated.author_same_as_urls,
            )
            author_result = resolve_or_upsert_author(
                author_id=trusted_migration_author.id if trusted_migration_author else None,
                display_name=author_display_name,
                primary_domain=norm_domain,
                personal_website=f"https://{norm_domain}",
                same_as_urls=curated.author_same_as_urls,
            )
            existing_author_feed = (author_result.author.feed_url or "").strip()
            migration_hosts = {
                host for host in (normalize_domain(url) for url in curated.author_same_as_urls) if host
            }
            existing_feed_is_migration_alias = normalize_domain(existing_author_feed) in migration_hosts
            existing_author_feed_priority = curated_author_feed_priority(existing_author_feed)
            should_replace_migration_feed = (
                existing_feed_is_migration_alias
                and existing_author_feed_priority > 0
                and existing_author_feed_priority < curated.author_feed_priority
            )
            if not existing_author_feed or should_replace_migration_feed:
                author_result.author.feed_url = curated.feed_url
                author_result.author.save(update_fields=["feed_url", "updated_at"])
            upsert_author_identity(
                author=author_result.author,
                domain=norm_domain,
                platform="web",
                feed_url=curated.feed_url,
                verified_at=timezone.now(),
            )
            summary.authors_upserted += 1
            if author_result.created:
                summary.authors_created += 1
        else:
            # A publication-level feed is not a personal subscription feed merely because a
            # legacy seed once attributed the whole site to one writer. Detach that exact
            # transport while preserving the writer identity itself and any other feeds.
            publication_feed_key = curated_feed_url_key(curated.feed_url)
            for author in AuthorProfile.objects.exclude(feed_url=""):
                if curated_feed_url_key(author.feed_url) == publication_feed_key:
                    author.feed_url = ""
                    author.save(update_fields=["feed_url", "updated_at"])
            for identity in AuthorIdentity.objects.exclude(feed_url=""):
                if curated_feed_url_key(identity.feed_url) == publication_feed_key:
                    identity.feed_url = ""
                    identity.save(update_fields=["feed_url", "updated_at"])

        seeded_pairs.append((curated, discovery_source))

    return seeded_pairs, summary


def curated_feed_url_key(feed_url: str) -> str:
    return (feed_url or "").strip().rstrip("/").lower()


def curated_author_feed_priority(feed_url: str) -> int:
    target = curated_feed_url_key(feed_url)
    for source in CURATED_SOURCES:
        if curated_feed_url_key(source.feed_url) == target:
            return source.author_feed_priority
    return 0


def find_trusted_curated_migration_author(
    *, display_name: str, same_as_urls: Sequence[str]
) -> AuthorProfile | None:
    """Find a same-name profile explicitly targeted by trusted curated migration aliases.

    This scoped seeder rule must not be generalized into author resolution: curated seed
    aliases are reviewed startup input, whereas runtime publisher metadata is untrusted.
    """
    normalized_name = normalize_author_name(display_name)
    alias_hosts = {host for host in (normalize_domain(url) for url in same_as_urls) if host}
    if not normalized_name or not alias_hosts:
        return None
    for candidate in AuthorProfile.objects.filter(normalized_name=normalized_name).order_by("created_at"):
        candidate_hosts = {
            host
            for host in (
                normalize_domain(candidate.primary_domain),
                normalize_domain(candidate.personal_website),
            )
            if host
        }
        if alias_hosts & candidate_hosts:
            return candidate
    return None


def ingest_curated_feed(
    curated: CuratedSource,
    discovery_source: DiscoverySource,
    *,
    http_get: FeedFetcher | None = None,
    timeout: float = MAX_FEED_TIMEOUT_SECONDS,
    max_entries: int = DEFAULT_MAX_ENTRIES_PER_FEED,
    summary: SyncSupplySummary | None = None,
) -> list[CatalogItem]:
    """Fetch, normalize, policy-check, deduplicate, and upsert entries for a single curated feed."""
    stats = summary if summary is not None else SyncSupplySummary()
    fetcher = http_get or default_fetch_feed
    safe_timeout = min(max(float(timeout), 0.5), MAX_FEED_TIMEOUT_SECONDS)

    # 1. Lifecycle state is authoritative before any network polling. A seed row that has
    # been validated inactive/withdrawn must remain visible in the directory, but live sync
    # must not fetch or republish its feed entries.
    if not discovery_source.is_active or discovery_source.is_withdrawn:
        stats.feeds_skipped_inactive += 1
        return []

    # 2. Explicit admin blocklists suppress even public feed metadata. Known-paywalled
    # sources are still ingestible as Zone A metadata/preview rows: reading the publisher's
    # public RSS feed is not article-body extraction or paywall bypassing.
    source_policy = evaluate_extraction_policy(curated.domain)
    if source_policy.decision == "blocklisted":
        stats.feeds_skipped_policy += 1
        return []

    # 3. SSRF guard & bounded-timeout HTTP fetch
    try:
        assert_safe_public_url(discovery_source.feed_url)
        raw_xml = fetcher(discovery_source.feed_url, safe_timeout)
    except Exception:
        discovery_source.consecutive_failures += 1
        discovery_source.last_polled_at = timezone.now()
        discovery_source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
        stats.feeds_failed += 1
        return []

    stats.feeds_fetched += 1
    parsed = feedparser.parse(raw_xml)

    ingested_items: list[CatalogItem] = []
    seen_hashes_in_feed: set[str] = set()
    normalized_topics = list(dict.fromkeys(curated.topics))
    is_classic = "classic-longform" in normalized_topics

    for entry in (parsed.entries or [])[:max_entries]:
        raw_link = str(entry.get("link") or "").strip()
        raw_title = _strip_html(str(entry.get("title") or ""))
        if not raw_link or not raw_title:
            continue

        try:
            safe_link = assert_safe_public_url(raw_link)
            canonical_url, url_hash = canonicalize_url(safe_link)
        except (UnsafeURLError, ValueError):
            continue

        if url_hash in seen_hashes_in_feed:
            stats.items_deduplicated += 1
            continue
        seen_hashes_in_feed.add(url_hash)

        # Entry-level explicit blocklist enforcement. Paywall-handoff publishers remain
        # catalogable as metadata/preview evidence; only full-text extraction is handed off.
        entry_policy = evaluate_extraction_policy(canonical_url)
        if entry_policy.decision == "blocklisted":
            stats.items_skipped_policy += 1
            continue

        entry_domain = normalize_domain(urlsplit(canonical_url).hostname or curated.domain)
        body_text = _extract_entry_body_text(entry)
        clean_summary = body_text[:320]
        words = len(body_text.split()) if body_text else 0
        estimated_words = max(words, 900) if words < 150 else words
        reading_minutes = max(1, round(estimated_words / READING_WPM))
        authors = _normalize_entry_authors(entry, fallback_author=curated.author_name)
        published_at = _extract_entry_published_at(entry)
        cover_image_url = _extract_entry_cover_image(entry)
        article_access_state = (
            CanonicalArticle.AccessState.PAYWALL_PREVIEW
            if entry_policy.decision == "paywall_handoff"
            else CanonicalArticle.AccessState.PUBLIC_FULL
        )

        with transaction.atomic():
            article, _ = CanonicalArticle.objects.get_or_create(
                url_hash=url_hash,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                defaults={
                    "source_type": detect_source_type(canonical_url),
                    "canonical_url": canonical_url,
                    "source_domain": entry_domain,
                    "title": raw_title[:500],
                    "authors": [a["name"] for a in authors],
                    "published_at": published_at,
                    "detected_language": curated.language or "en",
                    "access_state": article_access_state,
                    "word_count": estimated_words,
                },
            )
            if article.access_state not in {
                CanonicalArticle.AccessState.PUBLIC_FULL,
                CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                CanonicalArticle.AccessState.METADATA_ONLY,
            }:
                stats.items_skipped_policy += 1
                continue

            item, created = CatalogItem.objects.get_or_create(
                url_hash=url_hash,
                defaults={
                    "article": article,
                    "source": discovery_source,
                    "canonical_url": canonical_url,
                    "title": raw_title[:500],
                    "summary": clean_summary,
                    "cover_image_url": cover_image_url,
                    "authors": authors,
                    "source_name": curated.name,
                    "source_domain": entry_domain,
                    "detected_language": curated.language or "en",
                    "topics": normalized_topics,
                    "reading_time_minutes": reading_minutes,
                    "published_at": published_at,
                    "discovered_at": timezone.now(),
                    "quality_score": None,
                    "quality_score_source": "",
                    "ranking_features": {"source_prior": curated.quality_weight},
                    "content_hash": url_hash,
                    "is_timeless_classic": is_classic,
                    "is_dead_link": False,
                    "is_suppressed": False,
                    "last_checked_at": timezone.now(),
                },
            )
            if created:
                stats.items_created += 1
            else:
                updated_fields: list[str] = []
                if clean_summary and not item.summary:
                    item.summary = clean_summary
                    updated_fields.append("summary")
                if cover_image_url and not item.cover_image_url:
                    item.cover_image_url = cover_image_url
                    updated_fields.append("cover_image_url")
                if authors and item.authors != authors:
                    item.authors = authors
                    updated_fields.append("authors")
                if normalized_topics and not item.topics:
                    item.topics = normalized_topics
                    updated_fields.append("topics")
                item.last_checked_at = timezone.now()
                updated_fields.append("last_checked_at")
                item.save(update_fields=updated_fields)
                stats.items_updated += 1

        stats.items_ingested += 1
        ingested_items.append(item)

    discovery_source.consecutive_failures = 0
    discovery_source.last_polled_at = timezone.now()
    discovery_source.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
    return ingested_items


def sync_discovery_supply(
    *,
    sources: Sequence[CuratedSource] = CURATED_SOURCES,
    seed_only: bool = False,
    limit: int | None = None,
    max_entries_per_feed: int = DEFAULT_MAX_ENTRIES_PER_FEED,
    timeout: float = MAX_FEED_TIMEOUT_SECONDS,
    http_get: FeedFetcher | None = None,
) -> SyncSupplySummary:
    """Seed curated sources and optionally ingest RSS/Atom feeds into Zone A CatalogItem."""
    seeded_pairs, summary = seed_curated_sources(sources=sources, limit=limit)
    if seed_only:
        return summary

    for curated, discovery_source in seeded_pairs:
        ingest_curated_feed(
            curated,
            discovery_source,
            http_get=http_get,
            timeout=timeout,
            max_entries=max_entries_per_feed,
            summary=summary,
        )
    return summary


class Command(BaseCommand):
    help = (
        "Idempotently seed curated Discovery sources (DiscoverySource, PublisherProfile, "
        "AuthorProfile) and optionally ingest live RSS/Atom feeds into Zone A CatalogItem."
    )

    def add_arguments(self, parser: CommandParser) -> None:
        parser.add_argument(
            "--seed-only",
            action="store_true",
            default=False,
            help="Only upsert curated sources/publishers/authors without fetching live RSS/Atom feeds.",
        )
        parser.add_argument(
            "--limit",
            type=int,
            default=None,
            help="Maximum number of curated sources to process.",
        )
        parser.add_argument(
            "--max-entries-per-feed",
            type=int,
            default=DEFAULT_MAX_ENTRIES_PER_FEED,
            help="Maximum number of entries to ingest per RSS/Atom feed (default: 15).",
        )
        parser.add_argument(
            "--daily-v2",
            action="store_true",
            default=False,
            help="Run the Discover V2 24h free-first daily supply pipeline (with Jev if configured).",
        )

    def handle(self, *args: Any, **options: Any) -> None:
        if options.get("daily_v2"):
            from apps.discovery.supply import (
                run_daily_discover_pipeline,
                seed_discover_v2_multi_category_sources,
            )

            seed_curated_sources(limit=options.get("limit"))
            seed_discover_v2_multi_category_sources()
            ledger = run_daily_discover_pipeline()
            self.stdout.write(
                self.style.SUCCESS(
                    f"Discover V2 daily run ({ledger.run_date}) complete: "
                    f"sources_synced={ledger.sources_synced}, "
                    f"skipped_inactive={ledger.sources_skipped_inactive}, "
                    f"raw_candidates={ledger.raw_candidates}, "
                    f"items_created={ledger.items_created}, "
                    f"jev_calls={ledger.jev_calls}, "
                    f"jev_cost=${ledger.jev_estimated_cost_usd:.5f}, "
                    f"zero_bg_ai=(tr={ledger.translation_calls},sum={ledger.summary_calls},tts={ledger.tts_calls},stt={ledger.stt_calls},emb={ledger.embedding_calls})."
                )
            )
            return

        seed_only: bool = bool(options["seed_only"])
        limit: int | None = options["limit"]
        max_entries: int = int(options["max_entries_per_feed"])

        if limit is not None and limit < 0:
            self.stderr.write(self.style.ERROR("--limit must be >= 0"))
            return

        summary = sync_discovery_supply(
            seed_only=seed_only,
            limit=limit,
            max_entries_per_feed=max_entries,
        )

        self.stdout.write(
            self.style.SUCCESS(
                f"Discovery supply sync complete: "
                f"sources={summary.sources_seeded} (created={summary.sources_created}), "
                f"publishers={summary.publishers_upserted}, "
                f"authors={summary.authors_upserted}, "
                f"feeds_fetched={summary.feeds_fetched}, "
                f"feeds_skipped_policy={summary.feeds_skipped_policy}, "
                f"feeds_skipped_inactive={summary.feeds_skipped_inactive}, "
                f"feeds_failed={summary.feeds_failed}, "
                f"items_ingested={summary.items_ingested} "
                f"(created={summary.items_created}, updated={summary.items_updated}, "
                f"deduped={summary.items_deduplicated}, skipped_policy={summary.items_skipped_policy})."
            )
        )
