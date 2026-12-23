"""Audited, idempotent, explicit-slug Discover source enrollment CLI (zero migrations).

Usage:
    python manage.py enroll_discover_sources --slugs index-reuters,index-ap --dry-run
    python manage.py enroll_discover_sources --slugs index-reuters,index-ap --apply \\
        --actor ops:alex --change-id CHG-2026-12-23-DISCOVER-ENROLL-01

Safety & governance invariants:
- Explicit slug selection only (never bulk-enrolls unreviewed rosters).
- Strictly refuses any slug whose domain or feed URL is held by the owner paywall list
  (`discover_owner_paywall.json`) or the administrative extraction blocklist.
- Strictly refuses inactive registry entries (e.g. HTTP 429 feeds) or unknown slugs.
- Strictly refuses to mutate any existing `DiscoverySource` row with `is_active=False`
  or `is_withdrawn=True` (paused sources must go through `discover_operating_policy`).
- Idempotent on already-active rows (zero duplicate rows, zero unnecessary writes).
- Records a zero-migration durable audit entry in `DiscoverRecommendationSnapshot`
  (`user=None`, `policy_version="discover_source_enrollment_v1"`) on `--apply`.
"""

from __future__ import annotations

import json
import re
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any
from uuid import uuid4

from django.core.management.base import BaseCommand, CommandError
from django.db import transaction
from django.utils import timezone

from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.discovery.models import DiscoverRecommendationSnapshot, DiscoverySource
from apps.discovery.public_metadata import directory_feed_key
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import UnsafeURLError, assert_safe_public_url

ENROLLMENT_POLICY_VERSION = "discover_source_enrollment_v1"
ENROLLMENT_AUDIT_ENGINE = "source_enrollment_audit"
ENROLLMENT_AUDIT_PREFIX = "source_enrollment:discover:audit:"
_NON_EXPIRING_AT = datetime(9999, 12, 31, 0, 0, 0, tzinfo=UTC)
_ACTOR_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9:._/@-]{1,95}$")
_CHANGE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{2,95}$")


@dataclass(frozen=True)
class EnrollableDiscoverSource:
    slug: str
    name: str
    site_domain: str
    feed_url: str
    source_kind: str
    source_category: str
    default_topics: tuple[str, ...]
    daily_candidate_budget: int = 10
    is_active_default: bool = True


def _bluesky_index(slug: str, name: str, domain: str, topic: str) -> EnrollableDiscoverSource:
    return EnrollableDiscoverSource(
        slug=f"index-{slug}",
        name=name,
        site_domain=domain,
        feed_url=f"https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor={domain}&limit=50",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED,
        default_topics=(topic,),
        daily_candidate_budget=10,
    )


def _bing_index(slug: str, name: str, domain: str, topic: str) -> EnrollableDiscoverSource:
    return EnrollableDiscoverSource(
        slug=f"index-{slug}",
        name=name,
        site_domain=domain,
        feed_url=f"https://www.bing.com/news/search?q=site%3A{domain}&format=rss",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED,
        default_topics=(topic,),
        daily_candidate_budget=10,
    )


def _publisher_feed(
    slug: str,
    name: str,
    domain: str,
    feed_url: str,
    topics: tuple[str, ...],
    *,
    is_active_default: bool = True,
) -> EnrollableDiscoverSource:
    return EnrollableDiscoverSource(
        slug=slug,
        name=name,
        site_domain=domain,
        feed_url=feed_url,
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        default_topics=topics,
        daily_candidate_budget=10,
        is_active_default=is_active_default,
    )


# Single-source parity registry mirroring infra/workers/publication-index.ts and
# infra/workers/publisher-feeds.ts (verified by unit parity test).
_REGISTRY_ITEMS: tuple[EnrollableDiscoverSource, ...] = (
    # PUBLICATION_INDEXES (11)
    _bluesky_index("reuters", "Reuters", "reuters.com", "world"),
    _bluesky_index("ap", "Associated Press", "apnews.com", "news"),
    _bluesky_index("cnbc", "CNBC", "cnbc.com", "business"),
    _bluesky_index("barrons", "Barron's", "barrons.com", "business"),
    _bing_index("cnn", "CNN", "cnn.com", "news"),
    _bluesky_index("foreign-policy", "Foreign Policy", "foreignpolicy.com", "world"),
    _bluesky_index("politico", "POLITICO", "politico.com", "politics"),
    _bing_index("national-geographic", "National Geographic", "nationalgeographic.com", "science"),
    _bing_index("caixin-global", "Caixin Global", "caixinglobal.com", "business"),
    _bluesky_index("la-times", "Los Angeles Times", "latimes.com", "news"),
    _bluesky_index("globe-mail", "The Globe and Mail", "theglobeandmail.com", "news"),
    # PUBLISHER_FEEDS (37)
    _publisher_feed("fortune", "Fortune", "fortune.com", "https://fortune.com/feed/", ("business",)),
    _publisher_feed(
        "forbes-innovation",
        "Forbes Innovation",
        "forbes.com",
        "https://www.forbes.com/innovation/feed/",
        ("business", "tech"),
    ),
    _publisher_feed(
        "business-insider",
        "Business Insider",
        "businessinsider.com",
        "https://www.businessinsider.com/rss",
        ("business",),
    ),
    _publisher_feed(
        "fast-company",
        "Fast Company",
        "fastcompany.com",
        "https://www.fastcompany.com/latest/rss",
        ("business", "tech"),
    ),
    _publisher_feed(
        "inc-magazine", "Inc.", "inc.com", "https://www.inc.com/rss/", ("business", "startups")
    ),
    _publisher_feed(
        "marketwatch",
        "MarketWatch",
        "marketwatch.com",
        "https://feeds.content.dowjones.io/public/rss/mw_topstories",
        ("business", "economics"),
    ),
    _publisher_feed(
        "techcrunch", "TechCrunch", "techcrunch.com", "https://techcrunch.com/feed/", ("tech", "startups")
    ),
    _publisher_feed(
        "venturebeat",
        "VentureBeat",
        "venturebeat.com",
        "https://venturebeat.com/feed/",
        ("tech",),
        is_active_default=False,
    ),
    _publisher_feed(
        "scientific-american",
        "Scientific American",
        "scientificamerican.com",
        "https://www.scientificamerican.com/platform/syndication/rss/",
        ("science",),
    ),
    _publisher_feed(
        "new-scientist",
        "New Scientist",
        "newscientist.com",
        "https://www.newscientist.com/feed/home/",
        ("science",),
    ),
    _publisher_feed(
        "washington-post-business",
        "The Washington Post Business",
        "washingtonpost.com",
        "https://feeds.washingtonpost.com/rss/business",
        ("business",),
    ),
    _publisher_feed(
        "project-syndicate",
        "Project Syndicate",
        "project-syndicate.org",
        "https://www.project-syndicate.org/rss",
        ("world", "economics"),
    ),
    _publisher_feed("axios", "Axios", "axios.com", "https://api.axios.com/feed/", ("news",)),
    _publisher_feed("time-magazine", "TIME", "time.com", "https://time.com/feed/", ("news",)),
    _publisher_feed(
        "al-jazeera", "Al Jazeera", "aljazeera.com", "https://www.aljazeera.com/xml/rss/all.xml", ("world",)
    ),
    _publisher_feed(
        "nikkei-asia",
        "Nikkei Asia",
        "asia.nikkei.com",
        "https://asia.nikkei.com/rss/feed/nar",
        ("world", "business"),
    ),
    _publisher_feed(
        "scmp-news",
        "South China Morning Post",
        "scmp.com",
        "https://www.scmp.com/rss/91/feed",
        ("world",),
    ),
    _publisher_feed(
        "the-hindu-world",
        "The Hindu World",
        "thehindu.com",
        "https://www.thehindu.com/news/international/feeder/default.rss",
        ("world",),
    ),
    _publisher_feed(
        "nymag-intelligencer",
        "New York Magazine – Intelligencer",
        "nymag.com",
        "https://feeds.feedburner.com/nymag/intelligencer",
        ("politics",),
    ),
    _publisher_feed(
        "vanity-fair", "Vanity Fair", "vanityfair.com", "https://www.vanityfair.com/feed/rss", ("culture",)
    ),
    _publisher_feed(
        "new-republic", "The New Republic", "newrepublic.com", "https://newrepublic.com/rss.xml", ("politics",)
    ),
    _publisher_feed(
        "new-statesman", "New Statesman", "newstatesman.com", "https://www.newstatesman.com/feed", ("politics",)
    ),
    _publisher_feed(
        "bloomberg-tech",
        "Bloomberg Technology",
        "bloomberg.com",
        "https://feeds.bloomberg.com/technology/news.rss",
        ("tech", "business"),
    ),
    _publisher_feed(
        "bloomberg-economics",
        "Bloomberg Economics",
        "bloomberg.com",
        "https://feeds.bloomberg.com/economics/news.rss",
        ("economics",),
    ),
    _publisher_feed(
        "guardian-technology",
        "The Guardian Technology",
        "theguardian.com",
        "https://www.theguardian.com/technology/rss",
        ("tech",),
    ),
    _publisher_feed(
        "ft-technology",
        "Financial Times Technology",
        "ft.com",
        "https://www.ft.com/technology?format=rss",
        ("tech", "business"),
    ),
    _publisher_feed(
        "wsj-technology",
        "The Wall Street Journal Technology",
        "wsj.com",
        "https://feeds.content.dowjones.io/public/rss/RSSWSJD",
        ("tech",),
    ),
    _publisher_feed(
        "wsj-world",
        "The Wall Street Journal World",
        "wsj.com",
        "https://feeds.content.dowjones.io/public/rss/RSSWorldNews",
        ("world",),
    ),
    _publisher_feed(
        "wsj-markets",
        "The Wall Street Journal Markets",
        "wsj.com",
        "https://feeds.content.dowjones.io/public/rss/RSSMarketsMain",
        ("economics", "business"),
    ),
    _publisher_feed(
        "the-economist",
        "The Economist",
        "economist.com",
        "https://www.economist.com/finance-and-economics/rss.xml",
        ("economics", "business"),
    ),
    _publisher_feed(
        "the-information",
        "The Information",
        "theinformation.com",
        "https://www.theinformation.com/feed",
        ("business", "tech", "startups"),
    ),
    _publisher_feed(
        "bloomberg-markets",
        "Bloomberg Markets",
        "bloomberg.com",
        "https://feeds.bloomberg.com/markets/news.rss",
        ("business", "economics"),
    ),
    _publisher_feed(
        "nature", "Nature", "nature.com", "https://www.nature.com/nature.rss", ("science",)
    ),
    _publisher_feed(
        "ars-technica",
        "Ars Technica",
        "arstechnica.com",
        "https://feeds.arstechnica.com/arstechnica/index",
        ("tech", "science"),
    ),
    _publisher_feed(
        "the-verge", "The Verge", "theverge.com", "https://www.theverge.com/rss/index.xml", ("tech", "culture")
    ),
    _publisher_feed(
        "stat-news", "STAT News", "statnews.com", "https://www.statnews.com/feed/", ("science", "business")
    ),
    _publisher_feed(
        "smithsonian",
        "Smithsonian Magazine",
        "smithsonianmag.com",
        "https://www.smithsonianmag.com/rss/latest_articles/",
        ("science", "culture"),
    ),
)

ENROLLABLE_DISCOVER_SOURCES: dict[str, EnrollableDiscoverSource] = {
    entry.slug: entry for entry in _REGISTRY_ITEMS
}


class EnrollmentValidationError(ValueError):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def parse_explicit_slugs(raw_values: Sequence[str]) -> list[str]:
    slugs: list[str] = []
    seen: set[str] = set()
    for raw in raw_values:
        for part in (raw or "").split(","):
            slug = part.strip().lower()
            if not slug or slug in seen:
                continue
            seen.add(slug)
            slugs.append(slug)
    if not slugs:
        raise EnrollmentValidationError("missing_slugs", "At least one explicit --slugs value is required.")
    return slugs


def _validate_enrollment_candidates(slugs: Sequence[str]) -> list[EnrollableDiscoverSource]:
    entries: list[EnrollableDiscoverSource] = []
    for slug in slugs:
        entry = ENROLLABLE_DISCOVER_SOURCES.get(slug)
        if entry is None:
            raise EnrollmentValidationError(
                "unknown_slug",
                f"Slug {slug!r} is not in the validated Discover enrollment registry.",
            )
        if discover_owner_paywall_held(entry.site_domain) or discover_owner_paywall_held(entry.feed_url):
            raise EnrollmentValidationError(
                "owner_paywall_held",
                f"Refusing to enroll {slug!r} ({entry.site_domain}): domain is held by discover_owner_paywall.json.",
            )
        if (
            evaluate_extraction_policy(entry.feed_url).is_blocklisted
            or evaluate_extraction_policy(f"https://{entry.site_domain}/").is_blocklisted
        ):
            raise EnrollmentValidationError(
                "extraction_blocklisted",
                f"Refusing to enroll {slug!r} ({entry.site_domain}): domain is on EXTRACTION_DOMAIN_BLOCKLIST.",
            )
        if not entry.is_active_default:
            raise EnrollmentValidationError(
                "source_inactive_in_registry",
                f"Refusing to enroll {slug!r}: source is marked inactive in the validated registry.",
            )
        try:
            assert_safe_public_url(entry.feed_url)
        except UnsafeURLError as exc:
            raise EnrollmentValidationError(
                "unsafe_feed_url",
                f"Refusing to enroll {slug!r}: unsafe feed URL ({exc}).",
            ) from None
        entries.append(entry)
    return entries


def _load_existing_sources(
    entries: Sequence[EnrollableDiscoverSource],
) -> dict[str, DiscoverySource]:
    feed_urls = [entry.feed_url for entry in entries]
    domains = {entry.site_domain.lower() for entry in entries}
    rows = list(
        DiscoverySource.objects.filter(feed_url__in=feed_urls)
        | DiscoverySource.objects.filter(site_domain__in=domains)
    )
    by_exact: dict[str, DiscoverySource] = {row.feed_url: row for row in rows}
    by_dir_key: dict[str, DiscoverySource] = {}
    for row in rows:
        key = directory_feed_key(row.feed_url)
        if key and key not in by_dir_key:
            by_dir_key[key] = row
    matched: dict[str, DiscoverySource] = {}
    for entry in entries:
        existing = by_exact.get(entry.feed_url)
        if existing is None:
            target_key = directory_feed_key(entry.feed_url)
            if target_key:
                candidate = by_dir_key.get(target_key)
                if candidate is not None and candidate.site_domain.lower() == entry.site_domain.lower():
                    existing = candidate
        if existing is not None:
            matched[entry.slug] = existing
    return matched


def enroll_discover_sources(
    *,
    slugs: Sequence[str],
    apply: bool = False,
    actor: str | None = None,
    change_id: str | None = None,
    reason: str = "Explicit-slug Discover source enrollment",
) -> dict[str, Any]:
    parsed_slugs = parse_explicit_slugs(slugs)
    entries = _validate_enrollment_candidates(parsed_slugs)

    clean_actor = (actor or "").strip()
    clean_change_id = (change_id or "").strip()
    clean_reason = (reason or "").strip() or "Explicit-slug Discover source enrollment"

    if apply:
        if not clean_actor or not _ACTOR_RE.fullmatch(clean_actor):
            raise EnrollmentValidationError(
                "invalid_actor",
                "--apply requires a valid --actor identifier (2-96 safe characters).",
            )
        if not clean_change_id or not _CHANGE_ID_RE.fullmatch(clean_change_id):
            raise EnrollmentValidationError(
                "invalid_change_id",
                "--apply requires a valid --change-id (e.g. CHG-2026-12-23-DISCOVER-ENROLL-01).",
            )

    now = timezone.now()
    plan_rows: list[dict[str, Any]] = []
    counts = {
        "created": 0,
        "would_create": 0,
        "already_active": 0,
        "refused_inactive": 0,
        "refused_withdrawn": 0,
    }

    if not apply:
        existing_by_slug = _load_existing_sources(entries)
        for entry in entries:
            existing = existing_by_slug.get(entry.slug)
            if existing is None:
                counts["would_create"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_kind": entry.source_kind,
                        "source_category": entry.source_category,
                        "action": "would_create",
                        "mutated": False,
                    }
                )
            elif existing.is_withdrawn:
                counts["refused_withdrawn"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "refused_withdrawn",
                        "mutated": False,
                    }
                )
            elif not existing.is_active:
                counts["refused_inactive"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "refused_inactive",
                        "mutated": False,
                    }
                )
            else:
                counts["already_active"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "already_active",
                        "mutated": False,
                    }
                )
        return {
            "mode": "dry_run",
            "actor": clean_actor or None,
            "change_id": clean_change_id or None,
            "reason": clean_reason,
            "requested_slugs": parsed_slugs,
            "counts": counts,
            "results": plan_rows,
            "audit_snapshot_id": None,
        }

    with transaction.atomic():
        existing_by_slug = _load_existing_sources(entries)
        to_create_entries: list[EnrollableDiscoverSource] = []
        to_create_models: list[DiscoverySource] = []
        for entry in entries:
            existing = existing_by_slug.get(entry.slug)
            if existing is None:
                model = DiscoverySource(
                    name=entry.name,
                    feed_url=entry.feed_url,
                    site_domain=entry.site_domain,
                    source_kind=entry.source_kind,
                    source_category=entry.source_category,
                    default_topics=list(entry.default_topics),
                    language_hint="en",
                    is_active=True,
                    is_withdrawn=False,
                    display_scope=DiscoverySource.DisplayScope.METADATA_AND_EXCERPT,
                    discovery_method="curated_directory",
                    feed_verified_at=now,
                    daily_candidate_budget=entry.daily_candidate_budget,
                )
                to_create_entries.append(entry)
                to_create_models.append(model)
            elif existing.is_withdrawn:
                counts["refused_withdrawn"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "refused_withdrawn",
                        "mutated": False,
                    }
                )
            elif not existing.is_active:
                counts["refused_inactive"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "refused_inactive",
                        "mutated": False,
                    }
                )
            else:
                counts["already_active"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_id": str(existing.pk),
                        "action": "already_active",
                        "mutated": False,
                    }
                )

        if to_create_models:
            created_rows = DiscoverySource.objects.bulk_create(to_create_models)
            for entry, created in zip(to_create_entries, created_rows, strict=True):
                counts["created"] += 1
                plan_rows.append(
                    {
                        "slug": entry.slug,
                        "site_domain": entry.site_domain,
                        "feed_url": entry.feed_url,
                        "source_kind": created.source_kind,
                        "source_category": created.source_category,
                        "source_id": str(created.pk),
                        "action": "created",
                        "mutated": True,
                    }
                )

        audit_id = uuid4()
        audit_payload = {
            "event": "enroll_discover_sources",
            "recorded_at": now.isoformat(),
            "actor": clean_actor,
            "change_id": clean_change_id,
            "reason": clean_reason,
            "requested_slugs": parsed_slugs,
            "counts": counts,
            "results": plan_rows,
        }
        audit_row = DiscoverRecommendationSnapshot.objects.create(
            user=None,
            snapshot_scope_key=f"{ENROLLMENT_AUDIT_PREFIX}{clean_change_id}:{audit_id}"[:160],
            interest_version="v1",
            policy_version=ENROLLMENT_POLICY_VERSION,
            catalog_version="v1",
            ranking_engine=ENROLLMENT_AUDIT_ENGINE,
            payload_json=audit_payload,
            is_invalidated=False,
            generated_at=now,
            expires_at=_NON_EXPIRING_AT,
        )

    return {
        "mode": "apply",
        "actor": clean_actor,
        "change_id": clean_change_id,
        "reason": clean_reason,
        "requested_slugs": parsed_slugs,
        "counts": counts,
        "results": plan_rows,
        "audit_snapshot_id": str(audit_row.pk),
    }


class Command(BaseCommand):
    help = (
        "Idempotently enroll explicit validated PUBLICATION_INDEXES or PUBLISHER_FEEDS slugs "
        "into DiscoverySource without mutating paused/withdrawn rows or owner-paywalled domains."
    )

    def add_arguments(self, parser) -> None:
        parser.add_argument(
            "--slugs",
            required=True,
            nargs="+",
            help="Explicit slug(s) to enroll (comma-separated or space-separated).",
        )
        mode_group = parser.add_mutually_exclusive_group()
        mode_group.add_argument(
            "--dry-run",
            action="store_true",
            default=False,
            help="Preview planned enrollment actions without mutating the database (default).",
        )
        mode_group.add_argument(
            "--apply",
            action="store_true",
            default=False,
            help="Persist new DiscoverySource rows and an audit record (requires --actor and --change-id).",
        )
        parser.add_argument("--actor", default=None, help="Operator identity (required with --apply).")
        parser.add_argument(
            "--change-id",
            dest="change_id",
            default=None,
            help="Approved Change ID (required with --apply).",
        )
        parser.add_argument(
            "--reason",
            default="Explicit-slug Discover source enrollment",
            help="Short non-sensitive rationale recorded in the audit entry.",
        )

    def handle(self, *args, **options) -> None:
        try:
            report = enroll_discover_sources(
                slugs=options["slugs"],
                apply=bool(options["apply"]),
                actor=options.get("actor"),
                change_id=options.get("change_id"),
                reason=options.get("reason") or "",
            )
        except EnrollmentValidationError as exc:
            raise CommandError(f"{exc.code}: {exc.message}") from None
        self.stdout.write(json.dumps(report, indent=2, sort_keys=True))
