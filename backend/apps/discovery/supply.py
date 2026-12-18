"""Discover V2 Free-First Daily Content Supply Pipeline (Issue #11, 2026-12-09).

Key invariants enforced in code:
1. Every operationally active Discover source runs AT MOST ONCE per 24h UTC day
   (`DiscoverDailyRunLedger` idempotency by `run_date`).
2. Collection is controlled only by operational `is_active` / `is_withdrawn` flags; there is no
   license gate or license metadata in Discover supply.
3. Free-first collectors: RSS/Atom (with conditional ETag / Last-Modified -> 304), Kagi Small Web,
   Hacker News official Firebase API, Lobsters, Techmeme, Longreads, Arts & Letters Daily, and
   Apple Podcasts Top Episodes JSON (episode-level only; zero audio download/STT/TTS).
4. Honest metadata: missing `published_at` stays `None` (`discovered_at` recorded separately);
   unassessed items keep `quality_score = None` (never fabricated 0.92); missing descriptions stay `""`.
5. Retains ALL qualified metadata in PostgreSQL (never truncates catalog to 20-30 curated picks).
6. Idempotent Jev Article Intelligence (once per version; duplicates NEVER re-classified) +
   bounded SQL semantic dedup (5-20 recent candidates per new item; NEVER O(N^2)).
7. Zero background generative AI: records explicit 0 counters for translation, summary, TTS, STT,
   embedding, Google Ranking API, paid search, and paid X APIs.
"""

from __future__ import annotations

import html
import json
import re
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from typing import TYPE_CHECKING, Any
from urllib.parse import urlsplit

import httpx
from django.db import transaction
from django.db.models import Q
from django.utils import timezone

from apps.discovery.metadata_policy import discover_owner_paywall_held, source_polling_disposition

if TYPE_CHECKING:
    from apps.discovery.jev.client import JevDecisionClient
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDiscoveryEvidence,
    CatalogItem,
    DiscoverDailyRunLedger,
    DiscoverySource,
    ExternalTrendSignal,
)
from apps.discovery.public_metadata import directory_feed_key
from apps.discovery.registry import normalize_domain
from apps.discovery.source_capture_review import (
    discover_polling_source_rows,
    preserve_source_reviews,
)
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.ingestion.service import classify_body_completeness, count_visible_prose_words
from apps.library.models import CanonicalArticle

USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app; discover-v2-daily)"
MAX_FEED_BYTES = 4 * 1024 * 1024
DEFAULT_FETCH_TIMEOUT_SECONDS = 8.0
DEFAULT_DEDUP_CANDIDATE_CAP = 12
READING_WPM = 225

_HTML_TAG_RE = re.compile(r"<[^>]+>")
_WS_RE = re.compile(r"\s+")
_TOKEN_RE = re.compile(r"[a-z0-9\u4e00-\u9fff]{3,}")

_STOPWORDS = frozenset(
    {
        "the", "and", "for", "that", "with", "from", "this", "into", "about", "what",
        "when", "where", "which", "while", "their", "there", "these", "those", "have",
        "has", "had", "will", "would", "could", "should", "your", "our", "they", "them",
        "been", "being", "more", "most", "very", "just", "than", "then", "also", "only",
        "over", "under", "after", "before", "how", "why", "who", "are", "was", "were",
    }
)


@dataclass(frozen=True)
class DiscoverV2SeedSource:
    """Supplemental Discover V2 multi-category free-first sources (Issue #11 §3A)."""

    slug: str
    name: str
    domain: str
    feed_url: str
    source_kind: str
    source_category: str
    topics: tuple[str, ...]
    is_active: bool = True
    display_scope: str = DiscoverySource.DisplayScope.METADATA_AND_EXCERPT
    daily_candidate_budget: int = 35
    language_hint: str = "en"


DISCOVER_V2_MULTI_CATEGORY_SOURCES: tuple[DiscoverV2SeedSource, ...] = (
    DiscoverV2SeedSource(
        slug="kagi-small-web",
        name="Kagi Small Web",
        domain="kagi.com",
        feed_url="https://kagi.com/api/v1/smallweb/feed/",
        source_kind=DiscoverySource.SourceKind.KAGI_SMALLWEB,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        topics=("tech", "culture", "science"),
        daily_candidate_budget=120,
    ),
    DiscoverV2SeedSource(
        slug="longreads",
        name="Longreads",
        domain="longreads.com",
        feed_url="https://longreads.com/feed/",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED,
        topics=("culture", "history", "classic-longform"),
        daily_candidate_budget=25,
    ),
    DiscoverV2SeedSource(
        slug="arts-and-letters-daily",
        name="Arts & Letters Daily",
        domain="aldaily.com",
        feed_url="https://www.aldaily.com/feed/",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED,
        topics=("philosophy", "culture", "history"),
        daily_candidate_budget=25,
    ),
    DiscoverV2SeedSource(
        slug="techmeme",
        name="Techmeme",
        domain="techmeme.com",
        feed_url="https://www.techmeme.com/feed.xml",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.TECH_COMMUNITY,
        topics=("tech", "ai", "business"),
        daily_candidate_budget=25,
    ),
    DiscoverV2SeedSource(
        slug="lobsters",
        name="Lobsters",
        domain="lobste.rs",
        feed_url="https://lobste.rs/rss",
        source_kind=DiscoverySource.SourceKind.LOBSTERS_RSS,
        source_category=DiscoverySource.SourceCategory.TECH_COMMUNITY,
        topics=("software-engineering", "tech"),
        daily_candidate_budget=25,
    ),
    DiscoverV2SeedSource(
        slug="hacker-news-top",
        name="Hacker News",
        domain="news.ycombinator.com",
        feed_url="https://hacker-news.firebaseio.com/v0/topstories.json",
        source_kind=DiscoverySource.SourceKind.HN_API,
        source_category=DiscoverySource.SourceCategory.TECH_COMMUNITY,
        topics=("tech", "software-engineering", "ai"),
        daily_candidate_budget=30,
    ),
    DiscoverV2SeedSource(
        slug="apple-podcasts-top-episodes",
        name="Apple Podcasts Top Episodes",
        domain="podcasts.apple.com",
        feed_url="https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/25/podcast-episodes.json",
        source_kind=DiscoverySource.SourceKind.PODCAST_CHART,
        source_category=DiscoverySource.SourceCategory.PODCAST_EPISODES,
        topics=("culture", "tech", "science"),
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
        daily_candidate_budget=50,
    ),
    DiscoverV2SeedSource(
        slug="xworkmind-overseas",
        name="XWorkMind Overseas Bookmarks",
        domain="xworkmind.com",
        feed_url="https://xworkmind.com/en/rankings/articles?sort=bookmarks&zone=overseas",
        source_kind=DiscoverySource.SourceKind.X_RANKING_FEED,
        source_category=DiscoverySource.SourceCategory.X_ARTICLES,
        topics=("ai", "tech", "business"),
        is_active=True,
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
        daily_candidate_budget=100,
    ),
)


@dataclass
class HttpConditionalResponse:
    status_code: int
    text: str = ""
    etag: str | None = None
    last_modified: str | None = None


ConditionalFetcher = Callable[[str, str | None, str | None, float], HttpConditionalResponse]


@dataclass
class RawCandidateItem:
    url: str
    title: str
    summary: str = ""
    authors: list[str] = field(default_factory=list)
    published_at: datetime | None = None
    cover_image_url: str | None = None
    topics: list[str] = field(default_factory=list)
    detected_language: str = "en"
    content_kind: str = CatalogItem.ContentKind.ARTICLE
    external_guid: str = ""
    audio_enclosure_url: str = ""
    duration_seconds: int | None = None
    external_rank: int | None = None
    external_score: int | None = None
    word_count: int = 0


def _strip_html(raw: str) -> str:
    if not raw:
        return ""
    return _WS_RE.sub(" ", _HTML_TAG_RE.sub(" ", html.unescape(raw))).strip()


_PLACEHOLDER_PUNCT_RE = re.compile(r"^[\s.…·•\-–—_]+$")
_PLACEHOLDER_ALNUM_RE = re.compile(r"[a-z0-9\u4e00-\u9fff]", re.I)
_PLACEHOLDER_STUB_RE = re.compile(
    r"^(?:comments?|read\s+more|continue\s+reading|view\s+(?:post|article|comments)|subscribe|link|permalink)$",
    re.I,
)

_NON_ESSAY_COMMUNITY_TITLE_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(
        r"\b(?:(?:hidden|subscriber(?:-only)?|paid|weekly|monthly|daily|weekend|visible|general|casual|friday|sunday|monday|saturday|midweek)\s+)*open\s+thread\b",
        re.I,
    ),
    re.compile(
        r"^(?:weekly|monthly|daily|weekend|friday|sunday|saturday|subscriber(?:-only)?|reader|community|general)\s+(?:discussion(?:\s+thread)?|thread|chat(?:\s+thread)?|check-?in|hangout|q&a|qa|mailbag|roundtable)(?:\s*(?:#?\d+|[:–—-].*))?$",
        re.I,
    ),
    re.compile(r"\bdiscussion\s+thread\b", re.I),
    re.compile(
        r"^(?:thread\s*#\d+|weekly\s+thread|monthly\s+thread|reader\s+thread|subscriber\s+chat|office\s+hours(?:\s*(?:#?\d+|[:–—-].*))?)$",
        re.I,
    ),
    re.compile(
        r"\b(?:ask\s+me\s+anything|subscriber\s+ama|ama\s+thread|monthly\s+ama|weekly\s+ama|live\s+ama|reader\s+ama)\b",
        re.I,
    ),
    re.compile(r"^ama(?:\s*[:–—#]|\s+with\b|\s+thread\b)", re.I),
    re.compile(r"\bama\s+#?\d+\b", re.I),
    re.compile(r"^(?:ask\s+hn|tell\s+hn|ask\s+lobsters)\s*:", re.I),
)

_NON_ESSAY_COMMUNITY_URL_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"/(?:p/)?(?:hidden-)?(?:subscriber-)?open-thread(?:-\d+)?(?:/|$)", re.I),
    re.compile(r"/(?:weekly-discussion|monthly-discussion|subscriber-chat|ama-thread)(?:[-/]\d+)?(?:/|$)", re.I),
)

_NON_ESSAY_COMMUNITY_BODY_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"\bthis\s+is\s+the\s+(?:(?:weekly|monthly|daily|subscriber|hidden|visible)\s+)*open\s+thread\b", re.I),
    re.compile(r"\bpost\s+about\s+anything\s+you\s+want\b", re.I),
    re.compile(r"\bask\s+random\s+questions\b", re.I),
    re.compile(r"\b(?:drop|leave|post|put|share)\s+your\s+(?:questions|thoughts|links|recommendations)\s+in\s+the\s+comments\b", re.I),
    re.compile(r"\buse\s+the\s+comments\s+(?:below\s+)?to\s+(?:discuss|chat|ask|post)\b", re.I),
    re.compile(r"\bwelcome\s+to\s+(?:this\s+week'?s|our\s+weekly|our\s+monthly|the)\s+(?:open\s+thread|discussion\s+thread|subscriber\s+chat|ama)\b", re.I),
)

_NON_ESSAY_CLASSIFIEDS_TITLE_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"^(?:acx\s+|weekly\s+|monthly\s+|subscriber\s+|community\s+)?classifieds(?:\s*(?:#?\d+|[:–—-].*))?$", re.I),
    re.compile(r"\bclassifieds\s+(?:thread|board|post)\b", re.I),
    re.compile(r"^(?:job\s+board|jobs?\s+thread|who\s+is\s+hiring|who'?s\s+hiring|we'?re\s+hiring|hiring\s+thread)\b", re.I),
    re.compile(r"\b(?:assistant|associate|full)?\s*professor\s+of\s+[\w\s]{2,40}\s+advertisement\b", re.I),
    re.compile(r"\b(?:job|hiring|position)\s+(?:advertisement|posting|opening|announcement)\s*$", re.I),
)

_NON_ESSAY_CLASSIFIEDS_URL_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"/(?:p/)?(?:classifieds|job-board|who-is-hiring)(?:[-/]\d+)?(?:/|$)", re.I),
)

_NON_ESSAY_CLASSIFIEDS_BODY_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"^(?:one|two|three|several|\d+)\s+tenure-track\s+slots?,\s+here\s+is\s+the\s+ad\b", re.I),
)

_NON_ESSAY_HOUSEKEEPING_TITLE_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(
        r"^(?:housekeeping|site\s+housekeeping|newsletter\s+housekeeping|meta\s*:|admin\s+note|subscriber\s+(?:announcement|update|notice|housekeeping|survey|poll))\b",
        re.I,
    ),
    re.compile(
        r"^(?:vote\s+in\s+the\s+\d{4}\b|suggest\s+questions\s+for\s+the\s+\d{4}\b|call\s+for\s+(?:submissions|entries|questions|proposals)\b|meetup\s+announcement\b|\d{4}\s+(?:spring|fall|summer|winter)\s+meetups?\s+everywhere\b)",
        re.I,
    ),
    re.compile(r"^(?:highlights\s+from\s+the\s+comments|best\s+comments\s+of\s+the\s+week)\b", re.I),
)

_NON_ESSAY_STUB_TITLE_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(
        r"^(?:(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekly|monthly|daily|weekend|morning|evening)\s+)?(?:assorted\s+links|interesting\s+links|weekly\s+links|sunday\s+links|friday\s+links|link\s*post|link\s+roundup|links\s+for\s+[a-z]+\s+\d{4}|links\s+#?\d+)\b",
        re.I,
    ),
    re.compile(r"^reading\s+list\s+\d{1,2}[/-]\d{1,2}(?:[/-]\d{2,4})?$", re.I),
    re.compile(
        r"^links\s+(?:for|of)\s+(?:january|february|march|april|may|june|july|august|september|october|november|december)\b",
        re.I,
    ),
    re.compile(r"^[a-z0-9][a-z0-9._-]{1,40}\s+v?\d+\.\d+(?:\.\d+)?(?:[ab]|rc|alpha|beta|dev)?\d*$", re.I),
)

_NON_ESSAY_PAYWALL_TEASER_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"^(?:this\s+post\s+is\s+(?:for\s+)?paid\s+subscribers\s+only|to\s+read\s+the\s+rest\s+of\s+this\s+post,\s+subscribe)\b", re.I),
)


def is_placeholder_rss_description(raw_text: str) -> bool:
    """Detect meaningless RSS descriptions ('...', 'Comments', 'Read more') so full content is used."""
    trimmed = (raw_text or "").strip()
    if not trimmed or _PLACEHOLDER_PUNCT_RE.match(trimmed):
        return True
    if len(_PLACEHOLDER_ALNUM_RE.findall(trimmed)) < 3:
        return True
    if len(trimmed) <= 24 and _PLACEHOLDER_STUB_RE.match(trimmed):
        return True
    return False


def classify_non_essay_discover_reason(
    *,
    title: str,
    summary: str = "",
    canonical_url: str = "",
    body_text: str = "",
    content_kind: str = "article",
) -> str | None:
    """Layer 1 deterministic filter (parity with Cloudflare Worker discover.ts)."""
    clean_title = (title or "").strip()
    clean_url = (canonical_url or "").strip()
    clean_summary = (summary or "").strip()
    body_lead = (body_text or "").strip()[:800]
    text_sample = body_lead if len(body_lead) >= len(clean_summary) else clean_summary

    if (
        any(p.search(clean_title) for p in _NON_ESSAY_COMMUNITY_TITLE_PATTERNS)
        or (clean_url and any(p.search(clean_url) for p in _NON_ESSAY_COMMUNITY_URL_PATTERNS))
        or (text_sample and any(p.search(text_sample) for p in _NON_ESSAY_COMMUNITY_BODY_PATTERNS))
    ):
        return "community_open_thread"

    if (
        any(p.search(clean_title) for p in _NON_ESSAY_CLASSIFIEDS_TITLE_PATTERNS)
        or (clean_url and any(p.search(clean_url) for p in _NON_ESSAY_CLASSIFIEDS_URL_PATTERNS))
        or (text_sample and any(p.search(text_sample) for p in _NON_ESSAY_CLASSIFIEDS_BODY_PATTERNS))
    ):
        return "classifieds_or_job_board"

    if any(p.search(clean_title) for p in _NON_ESSAY_HOUSEKEEPING_TITLE_PATTERNS):
        return "housekeeping_or_meta_notice"

    if (
        any(p.search(clean_title) for p in _NON_ESSAY_STUB_TITLE_PATTERNS)
        or (text_sample and any(p.search(text_sample) for p in _NON_ESSAY_PAYWALL_TEASER_PATTERNS))
    ):
        return "link_roundup_or_stub"

    if content_kind != CatalogItem.ContentKind.PODCAST_EPISODE and (
        (clean_url and re.search(r"/news/audio/", clean_url, re.I))
        or re.search(r"\s+[–—-]\s+podcast\s*$", clean_title, re.I)
    ):
        return "link_roundup_or_stub"

    return None


def is_non_essay_discover_candidate(
    *,
    title: str,
    summary: str = "",
    canonical_url: str = "",
    body_text: str = "",
    content_kind: str = "article",
) -> bool:
    return (
        classify_non_essay_discover_reason(
            title=title,
            summary=summary,
            canonical_url=canonical_url,
            body_text=body_text,
            content_kind=content_kind,
        )
        is not None
    )


def _parse_iso_datetime(raw: str | None) -> datetime | None:
    if not raw:
        return None
    cleaned = raw.strip()
    if not cleaned:
        return None
    try:
        dt = datetime.fromisoformat(cleaned.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=UTC)
        if 1995 <= dt.year <= 2100:
            return dt
    except ValueError:
        return None
    return None


BROWSER_USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)


def _host_matches_domain(url: str, domain: str) -> bool:
    """Return True only when the parsed URL hostname equals `domain` or is a strict subdomain."""
    host = (urlsplit(url).hostname or "").lower().rstrip(".")
    target = domain.lower().lstrip(".")
    return bool(host) and (host == target or host.endswith(f".{target}"))


def default_conditional_fetch(
    url: str,
    etag: str | None = None,
    last_modified: str | None = None,
    timeout: float = DEFAULT_FETCH_TIMEOUT_SECONDS,
) -> HttpConditionalResponse:
    """SSRF-guarded conditional HTTP GET honoring ETag / Last-Modified and byte cap."""
    safe_url = assert_safe_public_url(url)
    is_xworkmind = _host_matches_domain(safe_url, "xworkmind.com")
    headers: dict[str, str] = {"User-Agent": BROWSER_USER_AGENT if is_xworkmind else USER_AGENT}
    if etag and not is_xworkmind:
        headers["If-None-Match"] = etag
    if last_modified and not is_xworkmind:
        headers["If-Modified-Since"] = last_modified
    resp = httpx.get(
        safe_url,
        timeout=min(max(timeout, 1.0), 15.0),
        follow_redirects=True,
        headers=headers,
    )
    if resp.status_code == 304:
        return HttpConditionalResponse(
            status_code=304,
            etag=resp.headers.get("etag") or etag,
            last_modified=resp.headers.get("last-modified") or last_modified,
        )
    resp.raise_for_status()
    raw = resp.content[:MAX_FEED_BYTES]
    return HttpConditionalResponse(
        status_code=resp.status_code,
        text=raw.decode(resp.encoding or "utf-8", errors="replace"),
        etag=resp.headers.get("etag"),
        last_modified=resp.headers.get("last-modified"),
    )


def seed_discover_v2_multi_category_sources() -> list[DiscoverySource]:
    """Create defaults once; only restrictions may be applied to existing sources."""
    seeded: list[DiscoverySource] = []
    for spec in DISCOVER_V2_MULTI_CATEGORY_SOURCES:
        src, created = DiscoverySource.objects.get_or_create(
            feed_url=spec.feed_url,
            defaults={
                "source_kind": spec.source_kind,
                "source_category": spec.source_category,
                "name": spec.name,
                "site_domain": normalize_domain(spec.domain),
                "default_topics": list(spec.topics),
                "language_hint": spec.language_hint,
                "is_active": spec.is_active,
                "display_scope": spec.display_scope,
                "daily_candidate_budget": spec.daily_candidate_budget,
                "poll_interval_minutes": 1440,
            },
        )
        if not created:
            # A built-in may introduce a new restriction, never a new grant.
            # Exact feed identity, enrollment, operator holds and extraction
            # scope are not reset by a rerun of this old management command.
            tightened: list[str] = []
            if not spec.is_active and src.is_active:
                src.is_active = False
                tightened.append("is_active")
            if (
                spec.display_scope == DiscoverySource.DisplayScope.METADATA_ONLY
                and src.display_scope != DiscoverySource.DisplayScope.METADATA_ONLY
            ):
                src.display_scope = DiscoverySource.DisplayScope.METADATA_ONLY
                tightened.append("display_scope")
            if tightened:
                src.save(update_fields=[*tightened, "updated_at"])
        seeded.append(src)
    return seeded


def _unwrap_techmeme_link(link: str, raw_desc: str) -> str | None:
    """Unwrap Techmeme homepage permalink URLs (`techmeme.com/YYMMDD/pN`) to the actual article URL."""
    if not re.search(r"//(?:www\.)?techmeme\.com/\d{6}/p\d+", link, re.I):
        return link
    headline_match = re.search(
        r"<span\b[^>]*>\s*<b\b[^>]*>\s*<a\b[^>]*\bhref\s*=\s*[\"']([^\"']+)[\"']",
        raw_desc,
        re.I,
    )
    if headline_match:
        candidate = html.unescape(headline_match.group(1)).strip()
        if candidate.startswith(("http://", "https://")) and not _host_matches_domain(candidate, "techmeme.com"):
            return candidate
    for match in re.finditer(r"<a\b[^>]*\bhref\s*=\s*[\"']([^\"']+)[\"']", raw_desc, re.I):
        candidate = html.unescape(match.group(1)).strip()
        if candidate.startswith(("http://", "https://")) and not _host_matches_domain(candidate, "techmeme.com"):
            parsed_cand = urlsplit(candidate)
            if parsed_cand.path and parsed_cand.path not in ("/", ""):
                return candidate
    return None


def parse_rss_candidates(raw_xml: str, source: DiscoverySource, max_items: int) -> list[RawCandidateItem]:
    """Parse RSS/Atom XML into honest RawCandidateItems (missing pubDate -> None, never now())."""
    import feedparser

    parsed = feedparser.parse(raw_xml)
    candidates: list[RawCandidateItem] = []
    for idx, entry in enumerate((parsed.entries or [])[:max_items], start=1):
        link = str(entry.get("link") or "").strip()
        title = _strip_html(str(entry.get("title") or ""))
        raw_desc = str(entry.get("summary") or entry.get("description") or "")
        raw_link = link
        if source.site_domain == "techmeme.com" or _host_matches_domain(link, "techmeme.com"):
            unwrapped = _unwrap_techmeme_link(link, raw_desc)
            if not unwrapped:
                continue
            link = unwrapped
        if not link or not title:
            continue
        pub_dt: datetime | None = None
        for field_name in ("published_parsed", "updated_parsed"):
            parsed_time = entry.get(field_name)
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
                        pub_dt = dt
                        break
                except (TypeError, ValueError):
                    continue

        desc_text = _strip_html(raw_desc)
        content_blocks = entry.get("content") or []
        raw_content = ""
        if isinstance(content_blocks, list) and content_blocks and isinstance(content_blocks[0], dict):
            raw_content = str(content_blocks[0].get("value") or "")
        content_text = _strip_html(raw_content)
        usable_desc = "" if is_placeholder_rss_description(desc_text) else desc_text
        primary_text = content_text if len(content_text) >= len(usable_desc) else usable_desc
        summary = (usable_desc or content_text)[:320]
        if is_non_essay_discover_candidate(
            title=title,
            summary=summary,
            canonical_url=link,
            body_text=primary_text,
            content_kind=CatalogItem.ContentKind.ARTICLE,
        ):
            continue
        authors: list[str] = []
        if entry.get("author"):
            authors.append(str(entry["author"]).strip())

        # Detect podcast RSS enclosure if present (original audio pass-through only, zero mirroring)
        audio_url = ""
        content_kind = CatalogItem.ContentKind.ARTICLE
        for enc in entry.get("enclosures") or []:
            if isinstance(enc, dict):
                mime = str(enc.get("type") or "").lower()
                href = str(enc.get("href") or enc.get("url") or "").strip()
                if mime.startswith("audio/") and href.startswith(("http://", "https://")):
                    audio_url = href
                    content_kind = CatalogItem.ContentKind.PODCAST_EPISODE
                    break

        guid = str(entry.get("id") or entry.get("guid") or "").strip()[:240]
        has_full_content, _ = classify_body_completeness(raw_content, content_text, desc_text)
        words = count_visible_prose_words(content_text) if (has_full_content and link == raw_link) else 0
        candidates.append(
            RawCandidateItem(
                url=link,
                title=title,
                summary=summary,
                authors=authors,
                published_at=pub_dt,
                topics=list(source.default_topics or []),
                detected_language=source.language_hint or "en",
                content_kind=content_kind,
                external_guid=guid,
                word_count=words,
                audio_enclosure_url=audio_url,
                external_rank=idx,
            )
        )
    return candidates


def parse_apple_podcasts_episodes_json(
    raw_json: str,
    source: DiscoverySource,
    max_items: int,
) -> list[RawCandidateItem]:
    """Parse Apple Podcasts Top Episodes JSON strictly at episode level (never Top Shows, zero STT/TTS)."""
    try:
        payload = json.loads(raw_json)
    except ValueError:
        return []
    results = payload.get("feed", {}).get("results") if isinstance(payload, dict) else []
    if not isinstance(results, list):
        return []

    items: list[RawCandidateItem] = []
    for idx, entry in enumerate(results[:max_items], start=1):
        if not isinstance(entry, dict):
            continue
        if entry.get("kind") and entry["kind"] != "podcast-episodes":
            continue
        url = str(entry.get("url") or "").strip()
        title = _strip_html(str(entry.get("name") or ""))
        if not url or not title:
            continue
        if is_non_essay_discover_candidate(
            title=title,
            canonical_url=url,
            content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
        ):
            continue
        ep_id = str(entry.get("id") or "").strip()
        artist = _strip_html(str(entry.get("artistName") or ""))
        artwork = str(entry.get("artworkUrl100") or "").replace("100x100bb", "600x600bb") or None
        pub_dt = _parse_iso_datetime(entry.get("releaseDate"))
        items.append(
            RawCandidateItem(
                url=url,
                title=title,
                summary="",
                authors=[artist] if artist else [],
                published_at=pub_dt,
                cover_image_url=artwork,
                topics=list(source.default_topics or []),
                detected_language=source.language_hint or "en",
                content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
                external_guid=f"apple-episode:{ep_id}" if ep_id else "",
                external_rank=idx,
            )
        )
    return items


def parse_hn_top_candidates(
    raw_ids_json: str,
    source: DiscoverySource,
    *,
    fetcher: ConditionalFetcher,
    max_items: int,
) -> list[RawCandidateItem]:
    """Parse Hacker News official Firebase topstories.json + bounded item JSON calls."""
    try:
        story_ids = json.loads(raw_ids_json)
    except ValueError:
        return []
    if not isinstance(story_ids, list):
        return []

    candidates: list[RawCandidateItem] = []
    for idx, sid in enumerate(story_ids[:max_items], start=1):
        try:
            item_resp = fetcher(
                f"https://hacker-news.firebaseio.com/v0/item/{int(sid)}.json",
                None,
                None,
                5.0,
            )
            if item_resp.status_code != 200:
                continue
            story = json.loads(item_resp.text)
        except Exception:
            continue
        if not isinstance(story, dict):
            continue
        url = str(story.get("url") or "").strip()
        title = _strip_html(str(story.get("title") or ""))
        if not url or not title:
            continue
        if is_non_essay_discover_candidate(
            title=title,
            canonical_url=url,
            content_kind=CatalogItem.ContentKind.ARTICLE,
        ):
            continue
        ts = story.get("time")
        pub_dt = datetime.fromtimestamp(ts, tz=UTC) if isinstance(ts, (int, float)) else None
        candidates.append(
            RawCandidateItem(
                url=url,
                title=title,
                summary="",
                authors=[str(story["by"]).strip()] if story.get("by") else [],
                published_at=pub_dt,
                topics=list(source.default_topics or []),
                detected_language=source.language_hint or "en",
                content_kind=CatalogItem.ContentKind.ARTICLE,
                external_guid=f"hn:{story.get('id') or sid}",
                external_rank=idx,
                external_score=int(story.get("score") or 0),
            )
        )
    return candidates


def parse_xworkmind_rankings_html(
    raw_html: str,
    source: DiscoverySource,
    max_items: int = 100,
) -> list[RawCandidateItem]:
    """Parse XWorkMind overseas bookmarks SSR + RSC payload into up to 100 X Article candidates."""
    if not raw_html or len(raw_html) < 200:
        return []
    unescaped = raw_html.replace('\\"', '"')

    pairs: list[tuple[str, str]] = []
    seen_ids: set[str] = set()
    for match in re.finditer(r"https://x\.com/([A-Za-z0-9_]{1,40})/status/(\d{10,25})", unescaped):
        handle, sid = match.group(1), match.group(2)
        if sid in seen_ids:
            continue
        seen_ids.add(sid)
        pairs.append((handle, sid))
        if len(pairs) >= max_items:
            break
    if not pairs:
        return []

    title_by_id: dict[str, str] = {}
    for match in re.finditer(
        r'<a[^>]*title="([^"]{3,300})"[^>]*href="/en/rankings/articles/[^/]+/(\d{10,25})"',
        raw_html,
    ):
        t, sid = html.unescape(match.group(1)).strip(), match.group(2)
        if sid not in title_by_id and not t.startswith(("View summary", "Open this", "Rank ")):
            title_by_id[sid] = t
    for match in re.finditer(
        r'"href":"/en/rankings/articles/[^/]+/(\d{10,25})"[^}]{0,240}?"title":"([^"]{3,300})"',
        unescaped,
    ):
        sid, t = match.group(1), html.unescape(match.group(2)).replace("$$", "$").strip()
        if sid not in title_by_id and not t.startswith(("View summary", "Open this", "Rank ")):
            title_by_id[sid] = t

    bookmarks_by_id: dict[str, int] = {}
    for match in re.finditer(
        r"/en/rankings/articles/[^/]+/(\d{10,25}).{0,900}?Bookmarks ([0-9,]+)",
        unescaped,
        re.S,
    ):
        sid = match.group(1)
        if sid not in bookmarks_by_id:
            bookmarks_by_id[sid] = int(match.group(2).replace(",", ""))

    cover_by_id: dict[str, str] = {}
    for match in re.finditer(
        r"/en/rankings/articles/[^/]+/(\d{10,25}).{0,800}?(https://pbs\.twimg\.com/media/[^\"&\\\s]+)",
        unescaped,
        re.S,
    ):
        sid = match.group(1)
        if sid not in cover_by_id:
            cover_by_id[sid] = match.group(2)

    candidates: list[RawCandidateItem] = []
    for rank, (handle, sid) in enumerate(pairs, start=1):
        candidates.append(
            RawCandidateItem(
                url=f"https://x.com/{handle}/status/{sid}",
                title=title_by_id.get(sid) or f"X Article by @{handle}",
                summary="",
                authors=[f"@{handle}"],
                published_at=None,
                cover_image_url=cover_by_id.get(sid),
                topics=list(source.default_topics or ["ai", "tech"]),
                detected_language=source.language_hint or "en",
                content_kind=CatalogItem.ContentKind.X_ARTICLE,
                external_guid=f"x:{sid}",
                external_rank=rank,
                external_score=bookmarks_by_id.get(sid),
            )
        )
    return candidates


def _title_tokens(title: str) -> set[str]:
    return {t for t in _TOKEN_RE.findall((title or "").lower()) if t not in _STOPWORDS}


def find_bounded_dedup_candidates(
    item: CatalogItem,
    *,
    window_days: int = 7,
    max_candidates: int = DEFAULT_DEDUP_CANDIDATE_CAP,
) -> list[CatalogItem]:
    """SQL-bounded candidate lookup for semantic dedup (5-20 recent items, NEVER O(N^2) full scan)."""
    cutoff = timezone.now() - timedelta(days=window_days)
    recent_pool = list(
        CatalogItem.objects.filter(
            is_dead_link=False,
            is_suppressed=False,
            canonical_duplicate_of__isnull=True,
            discovered_at__gte=cutoff,
        )
        .exclude(id=item.id)
        .filter(
            Q(detected_language=item.detected_language)
            | Q(source_domain=item.source_domain)
        )
        .order_by("-discovered_at")[:80]
    )
    if not recent_pool:
        return []

    target_tokens = _title_tokens(item.title)
    target_topics = set(item.topics or [])
    scored: list[tuple[float, CatalogItem]] = []
    for cand in recent_pool:
        cand_tokens = _title_tokens(cand.title)
        overlap = len(target_tokens & cand_tokens)
        topic_overlap = len(target_topics & set(cand.topics or []))
        if overlap == 0 and topic_overlap == 0:
            continue
        union_len = max(1, len(target_tokens | cand_tokens))
        jaccard = overlap / union_len
        score = (jaccard * 3.0) + (topic_overlap * 0.5)
        scored.append((score, cand))

    scored.sort(key=lambda pair: pair[0], reverse=True)
    return [cand for _, cand in scored[: max(1, min(max_candidates, 20))]]


def _upsert_v2_candidate(
    candidate: RawCandidateItem,
    *,
    source: DiscoverySource,
    run_date: str,
) -> tuple[CatalogItem | None, bool]:
    """Upsert a Zone A CatalogItem preserving honest dates/quality & recording provenance evidence."""
    try:
        safe_url = assert_safe_public_url(candidate.url)
        canonical_url, url_hash = canonicalize_url(safe_url)
    except (UnsafeURLError, ValueError):
        return None, False

    if is_non_essay_discover_candidate(
        title=candidate.title,
        summary=candidate.summary,
        canonical_url=canonical_url,
        content_kind=candidate.content_kind,
    ):
        return None, False

    domain = normalize_domain(urlsplit(canonical_url).hostname or source.site_domain)
    policy = evaluate_extraction_policy(domain)
    if (
        policy.is_blocklisted
        or any(
            discover_owner_paywall_held(value) or evaluate_extraction_policy(value).is_blocklisted
            for value in (source.site_domain, source.feed_url, canonical_url)
        )
    ):
        return None, False

    # RSS is metadata. No generic personal allowlist is a public full-body grant.
    if policy.is_known_paywalled:
        access_state = CanonicalArticle.AccessState.PAYWALL_PREVIEW
        rights_state = CatalogItem.RightsState.METADATA_ONLY
        rights_basis = "public_rss_metadata_only"
    elif candidate.content_kind == CatalogItem.ContentKind.PODCAST_EPISODE:
        access_state = CanonicalArticle.AccessState.PUBLIC_FULL
        rights_state = CatalogItem.RightsState.METADATA_ONLY
        rights_basis = "official_podcast_metadata_passthrough"
    else:
        access_state = CanonicalArticle.AccessState.PUBLIC_FULL
        rights_state = (
            CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
            if source.display_scope == DiscoverySource.DisplayScope.PUBLIC_FULL_AUTHORIZED
            else CatalogItem.RightsState.METADATA_ONLY
        )
        rights_basis = "public_feed"

    # Episode GUID / X identity dedup before URL lookup
    existing_by_guid: CatalogItem | None = None
    if candidate.external_guid:
        existing_by_guid = CatalogItem.objects.filter(external_guid=candidate.external_guid).first()

    norm_authors = [
        {"name": a.strip(), "slug": re.sub(r"[^a-z0-9]+", "-", a.strip().lower()).strip("-") or "unknown"}
        for a in candidate.authors
        if a and a.strip()
    ]
    reading_minutes = (candidate.word_count + READING_WPM - 1) // READING_WPM

    with transaction.atomic():
        if existing_by_guid is not None:
            item = existing_by_guid
            created = False
        else:
            article, _ = CanonicalArticle.objects.get_or_create(
                url_hash=url_hash,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                defaults={
                    "source_type": detect_source_type(canonical_url),
                    "canonical_url": canonical_url,
                    "source_domain": domain,
                    "title": candidate.title[:500],
                    "authors": [a["name"] for a in norm_authors],
                    "published_at": candidate.published_at,
                    "detected_language": candidate.detected_language or "en",
                    "access_state": access_state,
                    "word_count": candidate.word_count,
                },
            )
            item, created = CatalogItem.objects.get_or_create(
                url_hash=url_hash,
                defaults={
                    "article": article,
                    "source": source,
                    "canonical_url": canonical_url,
                    "title": candidate.title[:500],
                    "summary": candidate.summary[:320],
                    "cover_image_url": candidate.cover_image_url,
                    "authors": norm_authors,
                    "source_name": source.name,
                    "source_domain": domain,
                    "detected_language": candidate.detected_language or "en",
                    "topics": list(dict.fromkeys(candidate.topics)),
                    "reading_time_minutes": reading_minutes,
                    "published_at": candidate.published_at,
                    "discovered_at": timezone.now(),
                    "quality_score": None,
                    "quality_score_source": "",
                    "content_kind": candidate.content_kind,
                    "rights_state": rights_state,
                    "rights_basis": rights_basis,
                    "content_hash": url_hash,
                    "external_guid": candidate.external_guid,
                    "audio_enclosure_url": candidate.audio_enclosure_url,
                    "duration_seconds": candidate.duration_seconds,
                },
            )

        ArticleDiscoveryEvidence.objects.get_or_create(
            catalog_item=item,
            source=source,
            daily_run_date=run_date,
            defaults={
                "source_rank": candidate.external_rank,
                "external_score": candidate.external_score,
                "evidence_url": source.feed_url,
            },
        )
        if source.source_kind == DiscoverySource.SourceKind.HN_API and candidate.external_guid:
            ExternalTrendSignal.objects.update_or_create(
                provider="hacker_news",
                external_item_id=candidate.external_guid.removeprefix("hn:"),
                defaults={
                    "catalog_item": item,
                    "external_rank": candidate.external_rank or 1,
                    "external_score": candidate.external_score or 0,
                    "captured_at": timezone.now(),
                },
            )

    return item, created


def _edge_source_settled(metrics: dict[str, Any]) -> bool:
    return (metrics.get("edge_snapshot") or {}).get("source_capture") is not None


def run_daily_discover_pipeline(
    *,
    run_date: str | None = None,
    sources: Sequence[DiscoverySource] | None = None,
    fetcher: ConditionalFetcher = default_conditional_fetch,
    jev_client: JevDecisionClient | None = None,
    run_dedup: bool = True,
    max_dedup_pairs_per_item: int = 8,
    force: bool = False,
) -> DiscoverDailyRunLedger:
    """Execute one idempotent 24h Discover V2 daily run with zero background generative AI."""
    target_date = run_date or timezone.now().strftime("%Y-%m-%d")
    existing_ledger = DiscoverDailyRunLedger.objects.filter(run_date=target_date).first()
    if existing_ledger is not None and (not force or _edge_source_settled(existing_ledger.per_source_metrics or {})):
        # Force can rerun the legacy job, not an already settled Edge run.
        return existing_ledger

    if existing_ledger is not None:
        ledger = existing_ledger
        ledger.status = "running"
        ledger.started_at = timezone.now()
    else:
        ledger = DiscoverDailyRunLedger.objects.create(run_date=target_date, status="running")

    all_sources = [
        src
        for src in (list(sources) if sources is not None else list(DiscoverySource.objects.all()))
        if src.discovery_method != AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
    ]
    if jev_client is not None:
        client = jev_client
    else:
        from apps.discovery.jev.client import JevDecisionClient

        client = JevDecisionClient()

    sources_eligible = 0
    sources_synced = 0
    sources_skipped_inactive = 0
    sources_not_modified = 0
    sources_failed = 0
    raw_candidates = 0
    items_created = 0
    items_dedup_exact = 0
    items_dedup_semantic = 0
    jev_calls = 0
    jev_skipped_dup = 0
    jev_tokens = 0
    jev_cost = 0.0
    per_source_metrics: dict[str, dict[str, Any]] = {}
    new_items: list[CatalogItem] = []

    inactive_alias_keys: set[str] = set()
    withdrawn_alias_keys: set[str] = set()
    for alias_url, alias_active, alias_withdrawn in (
        discover_polling_source_rows()
        .filter(Q(is_active=False) | Q(is_withdrawn=True))
        .values_list("feed_url", "is_active", "is_withdrawn")
    ):
        key = directory_feed_key(alias_url)
        if not key:
            continue
        if alias_withdrawn:
            withdrawn_alias_keys.add(key)
        if not alias_active:
            inactive_alias_keys.add(key)
    for src in all_sources:
        key = directory_feed_key(src.feed_url)
        if not key:
            continue
        if src.is_withdrawn:
            withdrawn_alias_keys.add(key)
        if not src.is_active:
            inactive_alias_keys.add(key)

    for src in all_sources:
        feed_key = directory_feed_key(src.feed_url)
        effective_withdrawn = src.is_withdrawn or (bool(feed_key) and feed_key in withdrawn_alias_keys)
        effective_active = src.is_active and not (bool(feed_key) and feed_key in inactive_alias_keys)
        disposition = source_polling_disposition(
            site_domain=src.site_domain,
            feed_url=src.feed_url,
            is_active=effective_active,
            is_withdrawn=effective_withdrawn,
        )
        if disposition in {"paused", "withdrawn"}:
            sources_skipped_inactive += 1
            per_source_metrics[src.name] = {"status": "skipped_inactive", "disposition": disposition}
            continue
        if disposition == "policy_hold" or any(
            evaluate_extraction_policy(value).is_blocklisted for value in (src.site_domain, src.feed_url)
        ):
            sources_skipped_inactive += 1
            per_source_metrics[src.name] = {
                "status": "policy_hold" if disposition == "policy_hold" else "skipped_policy",
                "disposition": disposition,
            }
            continue
        sources_eligible += 1
        max_items = max(1, min(src.daily_candidate_budget or 35, 200))

        try:
            resp = fetcher(src.feed_url, src.etag, src.last_modified, DEFAULT_FETCH_TIMEOUT_SECONDS)
        except Exception as exc:
            sources_failed += 1
            src.consecutive_failures += 1
            src.last_polled_at = timezone.now()
            src.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
            per_source_metrics[src.name] = {"status": "failed", "error": type(exc).__name__}
            continue

        if resp.status_code == 304:
            sources_not_modified += 1
            sources_synced += 1
            src.consecutive_failures = 0
            src.last_polled_at = timezone.now()
            src.save(update_fields=["consecutive_failures", "last_polled_at", "updated_at"])
            per_source_metrics[src.name] = {"status": "not_modified", "raw": 0, "created": 0}
            continue

        if src.source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
            candidates = parse_apple_podcasts_episodes_json(resp.text, src, max_items)
        elif src.source_kind == DiscoverySource.SourceKind.HN_API:
            candidates = parse_hn_top_candidates(resp.text, src, fetcher=fetcher, max_items=max_items)
        elif src.source_kind == DiscoverySource.SourceKind.X_RANKING_FEED:
            candidates = parse_xworkmind_rankings_html(resp.text, src, max_items=max_items)
        else:
            candidates = parse_rss_candidates(resp.text, src, max_items)

        src_created = 0
        src_dedup = 0
        for cand in candidates:
            raw_candidates += 1
            item, created = _upsert_v2_candidate(cand, source=src, run_date=target_date)
            if item is None:
                continue
            if created:
                items_created += 1
                src_created += 1
                new_items.append(item)
            else:
                items_dedup_exact += 1
                src_dedup += 1
                jev_skipped_dup += 1

        sources_synced += 1
        src.consecutive_failures = 0
        src.last_polled_at = timezone.now()
        if resp.etag:
            src.etag = resp.etag
        if resp.last_modified:
            src.last_modified = resp.last_modified
        src.save(update_fields=["consecutive_failures", "last_polled_at", "etag", "last_modified", "updated_at"])
        per_source_metrics[src.name] = {
            "status": "synced",
            "raw": len(candidates),
            "created": src_created,
            "dedup_exact": src_dedup,
        }

    # Jev Article Intelligence (idempotent once per newly created item; duplicates skipped!)
    if client.is_configured:
        for item in new_items:
            decision, _, reused = client.evaluate_and_persist_article(item)
            if decision is not None:
                if reused:
                    jev_skipped_dup += 1
                else:
                    jev_calls += 1
                    jev_tokens += decision.input_tokens
                    jev_cost += decision.estimated_cost_usd

        if run_dedup:
            for item in new_items:
                if item.canonical_duplicate_of_id is not None:
                    continue
                dedup_cands = find_bounded_dedup_candidates(item, max_candidates=max_dedup_pairs_per_item)
                for other in dedup_cands:
                    rel, ev, reused = client.evaluate_and_persist_dedup_pair(item, other)
                    if rel is not None and not reused:
                        jev_calls += 1
                        jev_tokens += rel.input_tokens
                        jev_cost += rel.estimated_cost_usd
                    if ev is not None and ev.validated_duplicate:
                        items_dedup_semantic += 1
                        break

    ledger.status = "completed"
    ledger.sources_eligible = sources_eligible
    ledger.sources_synced = sources_synced
    ledger.sources_skipped_inactive = sources_skipped_inactive
    ledger.sources_not_modified = sources_not_modified
    ledger.sources_failed = sources_failed
    ledger.raw_candidates = raw_candidates
    ledger.items_created = items_created
    ledger.items_deduplicated_exact = items_dedup_exact
    ledger.items_deduplicated_semantic = items_dedup_semantic
    ledger.jev_calls = jev_calls
    ledger.jev_skipped_duplicate = jev_skipped_dup
    ledger.jev_input_tokens = jev_tokens
    ledger.jev_estimated_cost_usd = round(jev_cost, 8)
    # Explicit Zero-Background-AI Release Gate Guarantees (ALWAYS 0 in Discover V2!)
    ledger.translation_calls = 0
    ledger.summary_calls = 0
    ledger.tts_calls = 0
    ledger.stt_calls = 0
    ledger.embedding_calls = 0
    ledger.google_ranking_calls = 0
    ledger.paid_search_calls = 0
    ledger.paid_x_api_calls = 0
    ledger.completed_at = timezone.now()
    with transaction.atomic():
        current = DiscoverDailyRunLedger.objects.select_for_update().get(pk=ledger.pk)
        current_metrics = current.per_source_metrics or {}
        # Once the Edge-owned run has settled, the legacy collector cannot
        # overwrite the same day's authoritative receipt or its counters.
        if _edge_source_settled(current_metrics):
            return current
        ledger.per_source_metrics = preserve_source_reviews(per_source_metrics, current_metrics)
        ledger.save()
    return ledger
