"""Two-Layer Author Registry V2 Enrichment Engine (ADR 0020 — Strategy A Firecrawl v2).

Architecture:
  - Layer 1 (Primary, Open-Source): RSSHub / RSSHub Radar / Native RSS & Atom / JSON Feed
    discovery + HTML JSON-LD / IndieWeb rel="me" signal extraction.
  - Layer 2 (Fallback ONLY when Layer 1 is unsupported or insufficient — missing avatar OR
    fewer than target articles): Firecrawl Cloud v2 (`https://api.firecrawl.dev/v2/` or
    Cloudflare AI Gateway BYOK `.../v2/`): Search (`limit<=10`, cross-web `web`+`news`),
    1-credit Scrape (`formats: ["markdown", "links"]`), Map, Batch Scrape, Crawl, and
    Monitor change-tracking hook metadata with `fetched_page_urls` deduplication.
  - Layer 3 (Persistence): PostgreSQL Author Registry SSOT (`AuthorProfile`, `AuthorIdentity`,
    `AuthorArticle`, `AuthorEnrichmentJob`).

STRICT INVARIANTS (AGENTS.md D9 & ADR 0020):
  - ZERO Exa dependencies or API calls.
  - ZERO Firecrawl Local (`localhost` / container) endpoints.
  - ZERO per-publisher API clients.
  - ZERO hardcoded newspaper / publication domain whitelists (100% signal-driven).
  - Fail-closed cleanly when Firecrawl credentials or `RSSHUB_BASE_URL` are unset.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import time
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Any
from urllib.parse import parse_qsl, unquote, urlencode, urljoin, urlsplit
from uuid import UUID

import httpx
from django.conf import settings
from django.db import IntegrityError
from django.utils import timezone

if TYPE_CHECKING:
    from bs4 import BeautifulSoup

from apps.discovery.author_hydration import (
    extract_author_hydration_signals_from_html,
    is_likely_logo_or_icon_image_url,
)
from apps.discovery.models import AuthorEnrichmentJob, AuthorIdentity, PublisherProfile
from apps.discovery.registry import (
    get_author_registry_payload,
    is_domain_multi_author,
    is_substack_archive,
    is_substack_host,
    lookup_author_profile,
    normalize_author_name,
    normalize_domain,
    normalize_identity_url,
    normalize_profile_slug,
    resolve_or_upsert_author,
    substack_archive_domains,
    upsert_author_articles,
    upsert_author_identity,
)
from apps.extraction.security import UnsafeURLError, assert_safe_public_url

logger = logging.getLogger(__name__)

FIRECRAWL_CLOUD_API_BASE = "https://api.firecrawl.dev/v2"
CF_AIG_GATEWAY_HOST = "gateway.ai.cloudflare.com"
DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace"
DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway"
_CF_AIG_PROVIDER_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
MIN_SUFFICIENT_ARTICLES = 3
FIRECRAWL_TRIGGER_MIN_ARTICLES = 5
TARGET_INITIAL_ARTICLES = 20
MAX_FIRECRAWL_SEARCH_LIMIT = 10
MAX_ARTICLES_PER_AUTHOR = 40
# Bound raw feed scanning while allowing filtered noise not to consume eligible work slots.
MAX_FEED_RAW_ITEMS_SCANNED = 200
DEFAULT_HTTP_TIMEOUT_SECONDS = 12.0
MAX_HTML_BYTES = 750_000
USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)"

_TRACKING_QUERY_PARAMS = frozenset(
    {
        "utm_source",
        "utm_medium",
        "utm_campaign",
        "utm_term",
        "utm_content",
        "fbclid",
        "gclid",
        "mc_cid",
        "mc_eid",
        "ref",
        "ref_src",
        "ref_url",
        "s",
    }
)
_STRICT_PAGINATION_URL_RE = re.compile(
    r"(?:[?&](?:page|p|paged|offset|cursor|after|start)=[^&#]+|/page/\d+(?:/|$)|/p/\d{1,3}(?:/|$))",
    re.IGNORECASE,
)
_PAGINATION_LABEL_RE = re.compile(
    r"^(?:next(?:\s+page)?|older(?:\s+(?:posts?|articles?|entries|stories))?|"
    r"more(?:\s+(?:posts?|articles?|stories))?|load\s+more|see\s+more|show\s+more|"
    r"page\s+\d+|\d+|»|›|→|next\s*»|older\s*→)$",
    re.IGNORECASE,
)
_STATIC_ASSET_EXT_RE = re.compile(
    r"\.(?:jpg|jpeg|png|gif|webp|avif|svg|ico|pdf|docx|doc|pptx|ppt|xlsx|xls|rtf|odt|epub|"
    r"zip|gz|tar|css|js|mjs|woff2?|ttf|eot|xml|json)$",
    re.IGNORECASE,
)
_AUDIO_EXT_RE = re.compile(r"\.(?:mp3|m4a|ogg|wav|aac)(?:[?#]|$)", re.IGNORECASE)
_RETAIL_SEARCH_PATH_RE = re.compile(r"(?:^|/)s(?:/ref=[^/]*)?/?$", re.IGNORECASE)
_RETAIL_SEARCH_QUERY_PARAMS = frozenset({"rh", "k", "field-keywords"})
_RETAIL_PRODUCT_PATH_RE = re.compile(r"(?:^|/)(?:dp|gp/product)/[^/?#]+", re.IGNORECASE)
_BOOK_METADATA_CATALOG_PATH_RE = re.compile(r"(?:^|/)(?:book/show|work/editions|works/editions)(?:/|$)", re.IGNORECASE)
_BOOK_EDITORIAL_CONTINUATION_SEGMENTS = frozenset({"article", "backmatter", "chapter", "chapter-abstract", "division", "frontmatter", "section"})
_EVENT_NOTICE_TITLE_RE = re.compile(r"^(?:book talk|author talk|author event|book signing|webinar)\b|\b(?:book talk|author event|book signing)\s*[:\-–—]", re.IGNORECASE)
_GENERIC_INFO_OR_EDITIONS_TITLE_RE = re.compile(r"^(?:more info|\d+\s+editions?)(?:\s*[|—–-]\s*.*)?$", re.IGNORECASE)
_PUBLISHER_AUDIO_PATH_RE = re.compile(r"(?:^|/)audio/[^/]+", re.IGNORECASE)
_PODCAST_SLUG_SUFFIX_RE = re.compile(r"-podcast/?$", re.IGNORECASE)
_PODCAST_TITLE_SUFFIX_RE = re.compile(r"[-–—|]\s*podcast\s*$", re.IGNORECASE)
_FEED_URL_HINT_RE = re.compile(
    r"(?:/(?:rss|feed|atom|index\.xml|rss\.xml|feed\.xml|atom\.xml|feed\.json)(?:/|$)|\.(?:rss|atom)(?:$|[?#]))",
    re.IGNORECASE,
)
_LOGO_OR_ICON_URL_RE = re.compile(
    r"(?:logo|favicon|apple-touch-icon|brand[-_]?card|default[-_]?og|sprite|placeholder|\.svg(?:$|[?#]))",
    re.IGNORECASE,
)
_NON_ARTICLE_DIRECTORY_PATH_RE = re.compile(
    r"(?:^|/)(?:profile|profiles|author|authors|writer|writers|contributor|contributors|"
    r"index/contributors|topics?|tags?|category|categories|section|sections|search|about|"
    r"contact|contact-us|subscribe|subscriptions?|signin|sign-in|signup|sign-up|login|logout|"
    r"register|account|privacy|privacy-policy|terms|terms-of-service|terms-of-use|legal|"
    r"cookies|cookie-policy|help|help-center|support|order-support|careers|jobs|advertise|"
    r"press|publicity|media-kit|masthead|submissions?|permissions?|rights|shop|store|cart|"
    r"checkout|donate|sponsors?|imprints?|genres?|browse|reading-lists?|collections?|"
    r"catalog|catalogue|membership|accessibility|accessibility-statement|events?|faculty|"
    r"departments?|academics?|admissions?|courses?|programs?|undergraduate|graduate|"
    r"landing-pages?|undergraduate-studies|graduate-studies|code-of-ethics|leadership|"
    r"honors-programs?|prospective-majors?|change-of-major|change-major|academic-programs?|"
    r"degree-programs?|research-areas?|people|staff|sitemap|faqs?)(?:/|$)",
    re.IGNORECASE,
)
_DEPARTMENT_RESEARCH_AREA_PATH_RE = re.compile(
    r"(?:^|/)research/[a-z0-9-]+$",
    re.IGNORECASE,
)
_DATED_URL_PATH_RE = re.compile(
    r"(?:/(?:19|20)\d{2}(?:/|$)|\b(?:19|20)\d{2}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])\b)"
)
_ACADEMIC_WORK_PATH_RE = re.compile(
    r"(?:^|/)(?:article|doi|stable|pii)/[^/]+",
    re.IGNORECASE,
)
_RESEARCH_ACADEMIC_EXEMPT_PATH_RE = re.compile(
    r"(?:^|/)(?:article|doi|papers?)/",
    re.IGNORECASE,
)
_TRAILING_CHROME_PUNCT_RE = re.compile(r"[\s.!:;—–-]+$")
_UNDATED_ABOUT_ORG_TITLE_RE = re.compile(
    r"^about\s+[a-z0-9&'.-]+(?:\s+[a-z0-9&'.-]+){0,3}$",
    re.IGNORECASE,
)
_BARE_INDEX_SECTION_PATH_RE = re.compile(
    r"^/(?:issues|articles|essays|posts|books|newsletters|podcasts|videos|research|"
    r"news|opinion|features|magazine|archive|archives|writing|blog|reviews|fiction|"
    r"poetry|culture|politics|science|business|world|sport|sports|lifestyle)/?$",
    re.IGNORECASE,
)
_CHROME_SUBDOMAIN_RE = re.compile(
    r"^(?:support|help|helpdesk|shop|store|subscribe|subscriptions|account|myaccount|"
    r"login|auth|careers|jobs|donate|press|events|admissions|checkout|cart|orders)\.",
    re.IGNORECASE,
)
# Sanctioned helpdesk SaaS platforms (never editorial articles)
_HELPDESK_SAAS_SUFFIXES = (
    "zendesk.com",
    "freshdesk.com",
    "helpscoutdocs.com",
)
_CONTRIBUTOR_PATH_RE = re.compile(r"(?:^|/)contributors?(?:/|$)", re.IGNORECASE)
_NON_PROFILE_SLUG_WORDS = frozenset(
    {"index", "all", "directory", "list", "search", "page", "rss", "feed"}
)
_SOCIAL_SHARE_URL_RE = re.compile(
    r"(?:twitter\.com/intent/|x\.com/intent/|twitter\.com/share|facebook\.com/sharer|"
    r"linkedin\.com/sharearticle|reddit\.com/submit|wa\.me/|t\.me/share|mailto:|tel:)",
    re.IGNORECASE,
)
# Sanctioned protocol/platform adapters (AGENTS.md D9 §3 — ZERO editorial newspapers/magazines)
_PODCAST_PLATFORM_HOSTS = frozenset(
    {
        "podcasts.apple.com",
        "overcast.fm",
        "pca.st",
        "pocketcasts.com",
        "play.pocketcasts.com",
        "transistor.fm",
        "buzzsprout.com",
        "simplecast.com",
        "megaphone.fm",
        "omny.fm",
        "acast.com",
        "shows.acast.com",
        "podbean.com",
        "libsyn.com",
        "pod.link",
        "podcasts.google.com",
        "castro.fm",
        "podchaser.com",
        "listennotes.com",
        "anchor.fm",
    }
)
_NEWSLETTER_PLATFORM_SUFFIXES = (
    ".substack.com",
    ".beehiiv.com",
    ".ghost.io",
    ".buttondown.email",
    ".buttondown.com",
    ".paragraph.xyz",
    ".mirror.xyz",
)
_NON_ARTICLE_TITLES = frozenset(
    {
        "about",
        "about me",
        "about the author",
        "about us",
        "academics",
        "accessibility",
        "accessibility statement",
        "admissions",
        "all",
        "all articles",
        "all issues",
        "all posts",
        "archive",
        "archives",
        "articles",
        "author events",
        "back",
        "back to top",
        "blog",
        "books",
        "browse",
        "browse all",
        "browse all issues",
        "catalog",
        "catalogue",
        "categories",
        "change of major",
        "code of ethics",
        "collections",
        "contact",
        "contact us",
        "continue reading",
        "contributors",
        "cookie policy",
        "courses",
        "departments",
        "directory",
        "ecommerce order support",
        "essays",
        "events",
        "faculty",
        "faculty directory",
        "faq",
        "faqs",
        "feed",
        "follow",
        "genres",
        "graduate",
        "graduate studies",
        "help",
        "help center",
        "home",
        "honors program",
        "imprints",
        "issues",
        "latest",
        "leadership",
        "learn more",
        "load more",
        "log in",
        "login",
        "masthead",
        "media kit",
        "membership",
        "menu",
        "more",
        "newsletter",
        "newsletters",
        "next",
        "next page",
        "older",
        "older posts",
        "opinion videos",
        "order support",
        "our leadership",
        "people",
        "permissions",
        "podcast",
        "podcasts",
        "posts",
        "press",
        "press & publicity",
        "press and publicity",
        "previous",
        "previous page",
        "privacy",
        "privacy policy",
        "programs",
        "prospective majors",
        "publicity",
        "read more",
        "reading list",
        "reading lists",
        "register",
        "research",
        "research areas",
        "research overview",
        "rights",
        "rights & permissions",
        "rights and permissions",
        "rss",
        "search",
        "see more",
        "share",
        "shop",
        "sign in",
        "sign up",
        "site map",
        "sitemap",
        "skip to content",
        "staff",
        "staff directory",
        "store",
        "submissions",
        "subscribe",
        "subscribe now",
        "subscriptions",
        "support",
        "terms",
        "terms of service",
        "topics",
        "undergraduate",
        "undergraduate research",
        "undergraduate studies",
        "videos",
        "writing",
    }
)
_BOILERPLATE_TITLE_RE = re.compile(
    r"^(?:"
    r"(?:subscribe|sign\s+(?:up|in)|log\s+in|register|join|donate|support\s+us)"
    r"(?:\s+(?:now|today|here|free|for\s+free|to\s+\S+(?:\s+\S+){0,3}))?|"
    r"(?:browse|view|see)\s+all(?:\s+\S+){0,4}|"
    r"browse(?:\s+\S+){0,3}|"
    r"reading\s+lists?|"
    r"all\s+(?:issues|articles|posts|books|genres|imprints|collections|topics|categories|authors|contributors)|"
    r"accessibility(?:\s+statement|\s+policy)?|"
    r"privacy(?:\s+policy|\s+notice)?|"
    r"terms(?:\s+of\s+(?:service|use))?|"
    r"cookie(?:\s+policy|\s+settings|\s+preferences)?|"
    r"(?:our\s+)?leadership(?:\s+team)?|"
    r"(?:our\s+)?code\s+of\s+ethics|"
    r"author\s+events?|"
    r"honors?\s+programs?(?:\s+(?:overview|requirements?|handbook|admissions?|application))?|"
    r"prospective\s+(?:majors?|students?)(?:\s+(?:overview|info|information|guide))?|"
    r"change\s+of\s+major(?:\s+(?:procedures?|process|forms?|requirements?|guidelines?|policy|request))?|"
    r"(?:undergraduate|graduate)\s+(?:studies|research)"
    r"(?:\s+(?:overview|opportunities|programs?|requirements?|handbook|resources?|guide|advising|information|info))?|"
    r"(?:opinion|news|culture|world|politics|sport|sports|business|lifestyle|latest)\s+videos?|"
    r"(?:rights\s+(?:&|and)\s+permissions|permissions\s+(?:&|and)\s+rights)|"
    r"(?:press\s+(?:&|and)\s+publicity|publicity\s+(?:&|and)\s+press|media\s+kit|press\s+(?:room|kit|inquiries|releases?))|"
    r"(?:(?:e-?commerce\s+)?order\s+support|customer\s+(?:support|service)|help\s+(?:center|desk))|"
    r"contact(?:\s+us|\s+[a-z0-9.&'-]{1,24}(?:\s+[a-z0-9.&'-]{1,24})?)?|"
    r"research\s+overview|"
    r"(?:faculty|staff|people)(?:\s+directory|\s+profiles?|\s+list)?|"
    r"department(?:al)?\s+(?:overview|directory|news|events)|"
    r"(?:academic|undergraduate|graduate|degree)\s+programs?|"
    r"course\s+(?:catalog|offerings|schedule)|"
    r"submission\s+guidelines|"
    r"editorial\s+masthead|"
    r"do\s+not\s+sell(?:\s+my\s+(?:personal\s+)?info(?:rmation)?)?|"
    r"site\s*map|"
    r"\d+\+?\s+years?\s+of\s+[a-z0-9.&'-]+(?:\s+[a-z0-9.&'-]+){0,2}|"
    r"(?:skip\s+to|accept\s+cookies|we\s+use\s+cookies|already\s+a\s+subscriber|all\s+rights\s+reserved)\b.*"
    r")$",
    re.IGNORECASE,
)
_CV_OR_BOOK_LIST_TITLE_RE = re.compile(
    r"(?:\bcurriculum\s+vitae\b|\bsee\s+.+\bcv\b|\bcv\b\s*$|:\s*books?\s*$)",
    re.IGNORECASE,
)
_CJK_CHAR_RE = re.compile(r"[\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]")
_WORD_TOKEN_RE = re.compile(r"[A-Za-z0-9]+(?:['’-][A-Za-z0-9]+)*")
_TRAILING_CARD_BREAK_RE = re.compile(
    r"(?:\r?\n\s*#{1,6}\s|\r?\n\s*(?:[-*+•]\s*)?!?\[|\s+[|·•]\s+!?\[)"
)
_TAXONOMY_NON_LABEL_WORDS = frozenset(
    {
        "a",
        "an",
        "are",
        "at",
        "by",
        "can",
        "could",
        "did",
        "do",
        "does",
        "for",
        "from",
        "has",
        "have",
        "her",
        "his",
        "how",
        "i",
        "in",
        "is",
        "it",
        "its",
        "my",
        "not",
        "of",
        "on",
        "our",
        "should",
        "that",
        "the",
        "their",
        "these",
        "they",
        "this",
        "those",
        "to",
        "was",
        "we",
        "were",
        "what",
        "when",
        "where",
        "who",
        "why",
        "will",
        "with",
        "would",
        "you",
        "your",
    }
)
_MONTH_MAP = {
    "jan": "01",
    "january": "01",
    "feb": "02",
    "february": "02",
    "mar": "03",
    "march": "03",
    "apr": "04",
    "april": "04",
    "may": "05",
    "jun": "06",
    "june": "06",
    "jul": "07",
    "july": "07",
    "aug": "08",
    "august": "08",
    "sep": "09",
    "sept": "09",
    "september": "09",
    "oct": "10",
    "october": "10",
    "nov": "11",
    "november": "11",
    "dec": "12",
    "december": "12",
}

_RADAR_CACHE_TTL_SECONDS = 3600.0
_radar_rules_cache: dict[str, tuple[float, dict[str, Any]]] = {}

_FEED_MIME_TYPES = frozenset(
    {
        "application/rss+xml",
        "application/atom+xml",
        "application/feed+json",
        "application/json",
        "application/xml",
        "text/xml",
    }
)
_AUTHOR_PATH_SEGMENT_RE = re.compile(
    r"/(?:author|authors|profile|profiles|writer|writers|by|people|contributor|contributors|columnist|staff)/([^/?#]+)",
    re.IGNORECASE,
)
_PAGINATION_HINT_RE = re.compile(r"(?:/page/\d+|[?&]page=\d+|/archive)", re.IGNORECASE)
_AVATAR_URL_HINT_RE = re.compile(r"(?:avatar|portrait|headshot|profile|author|bio|avi)", re.IGNORECASE)

FIRECRAWL_AUTHOR_JSON_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "display_name": {"type": "string"},
        "bio": {"type": "string"},
        "avatar_url": {"type": "string"},
        "feed_url": {"type": "string"},
        "profile_url": {"type": "string"},
        "same_as": {"type": "array", "items": {"type": "string"}},
        "articles": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "title": {"type": "string"},
                    "url": {"type": "string"},
                    "summary": {"type": "string"},
                    "published_at": {"type": "string"},
                    "cover_image_url": {"type": "string"},
                },
                "required": ["title", "url"],
            },
        },
    },
}


@dataclass
class AuthorAcquisitionResult:
    """Normalized output from Layer 1 (RSSHub/Native RSS) or Layer 2 (Firecrawl Cloud)."""

    display_name: str = ""
    domain: str = ""
    bio: str = ""
    avatar_url: str = ""
    avatar_source: str = ""
    avatar_license: str = ""
    avatar_attribution: str = ""
    feed_url: str = ""
    profile_url: str = ""
    profile_slug: str = ""
    rsshub_route: str = ""
    personal_website: str = ""
    same_as: list[str] = field(default_factory=list)
    articles: list[dict[str, Any]] = field(default_factory=list)
    is_multi_author_signal: bool = False
    substack_rss_only: bool = False
    layer_used: str = ""
    firecrawl_endpoints_used: list[str] = field(default_factory=list)
    fetched_page_urls: list[str] = field(default_factory=list)
    next_archive_urls: list[str] = field(default_factory=list)
    monitor_metadata: dict[str, Any] = field(default_factory=dict)
    errors: list[str] = field(default_factory=list)

    @property
    def has_avatar(self) -> bool:
        return bool(self.avatar_url.strip())

    @property
    def textual_articles_count(self) -> int:
        return _count_textual_author_articles(self.articles)

    @property
    def is_sufficient(self) -> bool:
        return self.has_avatar and self.textual_articles_count >= MIN_SUFFICIENT_ARTICLES

    @property
    def needs_firecrawl_fallback(self) -> bool:
        return not self.substack_rss_only and not is_substack_host(self.domain) and should_trigger_firecrawl_fallback(
            avatar_url=self.avatar_url,
            articles_count=_count_textual_author_articles(self.articles),
        )


def should_trigger_firecrawl_fallback(*, avatar_url: str = "", articles_count: int = 0) -> bool:
    """Cost-saving Layer 2 gate: trigger Firecrawl ONLY if avatar missing OR < 5 works."""
    return (not (avatar_url or "").strip()) or articles_count < FIRECRAWL_TRIGGER_MIN_ARTICLES


def _get_rsshub_base_url(explicit: str | None = None) -> str:
    raw = explicit
    if raw is None:
        raw = getattr(settings, "RSSHUB_BASE_URL", "") or os.environ.get("RSSHUB_BASE_URL", "")
    clean = str(raw or "").strip().rstrip("/")
    if not clean:
        return ""
    parsed = urlsplit(clean)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        return ""
    return clean


def _get_firecrawl_api_key(explicit: str | None = None) -> str:
    if explicit is not None:
        return explicit.strip()
    configured = getattr(settings, "FIRECRAWL_API_KEY", "") or os.environ.get("FIRECRAWL_API_KEY", "")
    return str(configured).strip()


def _get_cf_aig_setting(
    explicit: str | None,
    setting_names: tuple[str, ...],
    env_names: tuple[str, ...],
    default: str = "",
) -> str:
    if explicit is not None:
        return explicit.strip()
    for name in env_names:
        val = os.environ.get(name, "").strip()
        if val:
            return val
    for name in setting_names:
        val = str(getattr(settings, name, "") or "").strip()
        if val:
            return val
    return default


def _normalize_cf_aig_provider_slug(raw: str) -> str:
    clean = (raw or "").strip().strip("/").lower()
    if not clean:
        return ""
    if not _CF_AIG_PROVIDER_SLUG_RE.match(clean):
        raise ValueError(f"Invalid Cloudflare AI Gateway provider slug: {raw!r}")
    return clean


_MAX_SAFE_HTTP_REDIRECTS = 4


def _safe_http_get(
    client: httpx.Client,
    url: str,
    *,
    allow_configured_base: bool = False,
    timeout: float = DEFAULT_HTTP_TIMEOUT_SECONDS,
) -> httpx.Response | None:
    try:
        current = url.strip()
        initial_netloc = urlsplit(current).netloc.lower() if allow_configured_base else ""
        for _hop in range(_MAX_SAFE_HTTP_REDIRECTS + 1):
            if not allow_configured_base:
                assert_safe_public_url(current)
            resp = client.get(
                current,
                headers={"User-Agent": USER_AGENT, "Accept": "*/*"},
                timeout=timeout,
                follow_redirects=False,
            )
            if resp.status_code in {301, 302, 303, 307, 308}:
                location = (resp.headers.get("location") or "").strip()
                if not location:
                    return None
                next_url = urljoin(str(resp.url or current), location)
                if not allow_configured_base or urlsplit(next_url).netloc.lower() != initial_netloc:
                    assert_safe_public_url(next_url)
                current = next_url
                continue
            if 200 <= resp.status_code < 300:
                if not allow_configured_base:
                    assert_safe_public_url(str(resp.url or current))
                return resp
            return None
        return None
    except (UnsafeURLError, httpx.HTTPError, ValueError):
        return None


def _compile_radar_source_pattern(source_pattern: str) -> re.Pattern[str]:
    """Compile an RSSHub Radar source pattern like `/author/:slug` into a safe regex."""
    pattern = "/" + source_pattern.strip().lstrip("/")
    if pattern != "/" and pattern.endswith("/"):
        pattern = pattern.rstrip("/")
    parts: list[str] = []
    idx = 0
    while idx < len(pattern):
        ch = pattern[idx]
        if ch == ":" and idx + 1 < len(pattern) and (pattern[idx + 1].isalpha() or pattern[idx + 1] == "_"):
            end = idx + 1
            while end < len(pattern) and (pattern[end].isalnum() or pattern[end] == "_"):
                end += 1
            param_name = pattern[idx + 1 : end]
            optional = end < len(pattern) and pattern[end] == "?"
            if optional:
                end += 1
                parts.append(f"(?P<{param_name}>[^/]*)")
            else:
                parts.append(f"(?P<{param_name}>[^/]+)")
            idx = end
        elif ch == "*":
            parts.append(".*")
            idx += 1
        else:
            parts.append(re.escape(ch))
            idx += 1
    return re.compile("^" + "".join(parts) + "/?$")


def match_rsshub_radar_route(
    radar_rules: dict[str, Any],
    *,
    target_url: str,
    domain: str = "",
) -> str | None:
    """Match a URL against open-source RSSHub Radar rules JSON and return resolved route."""
    if not radar_rules or not isinstance(radar_rules, dict):
        return None
    parsed = urlsplit(target_url if "://" in target_url else f"https://{domain or target_url}/")
    host = normalize_domain(parsed.hostname or domain)
    if not host:
        return None
    path = parsed.path or "/"

    candidate_rule_lists: list[list[dict[str, Any]]] = []
    # Check exact domain key (e.g. rules["example.org"]["."])
    if isinstance(radar_rules.get(host), dict):
        apex_rules = radar_rules[host].get(".")
        if isinstance(apex_rules, list):
            candidate_rule_lists.append(apex_rules)

    # Check parent domain + subdomain key (e.g. host="blog.example.org" -> rules["example.org"]["blog"])
    host_parts = host.split(".")
    if len(host_parts) >= 3:
        sub = host_parts[0]
        parent = ".".join(host_parts[1:])
        parent_block = radar_rules.get(parent)
        if isinstance(parent_block, dict):
            sub_rules = parent_block.get(sub)
            if isinstance(sub_rules, list):
                candidate_rule_lists.append(sub_rules)
            dot_rules = parent_block.get(".")
            if isinstance(dot_rules, list):
                candidate_rule_lists.append(dot_rules)

    for rule_list in candidate_rule_lists:
        for rule in rule_list:
            if not isinstance(rule, dict):
                continue
            target_template = rule.get("target")
            if not isinstance(target_template, str) or not target_template.startswith("/"):
                continue
            raw_sources = rule.get("source")
            if isinstance(raw_sources, str):
                sources = [raw_sources]
            elif isinstance(raw_sources, list):
                sources = [s for s in raw_sources if isinstance(s, str)]
            else:
                continue
            for src in sources:
                regex = _compile_radar_source_pattern(src)
                match = regex.match(path)
                if match is None:
                    continue
                groups = match.groupdict()
                resolved = target_template
                unresolved = False
                for param in re.findall(r":([A-Za-z_][A-Za-z0-9_]*)\??", target_template):
                    val = groups.get(param)
                    if val:
                        resolved = re.sub(rf":{param}\??", val, resolved)
                    elif f":{param}?" in resolved:
                        resolved = resolved.replace(f"/:{param}?", "").replace(f":{param}?", "")
                    else:
                        unresolved = True
                        break
                if not unresolved and resolved.startswith("/"):
                    return resolved
    return None


def _fetch_rsshub_radar_rules(
    client: httpx.Client,
    rsshub_base_url: str,
    *,
    radar_rules_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    if radar_rules_override is not None:
        return radar_rules_override
    now_mono = time.monotonic()
    cached = _radar_rules_cache.get(rsshub_base_url)
    if cached is not None and (now_mono - cached[0]) < _RADAR_CACHE_TTL_SECONDS:
        return cached[1]

    resp = _safe_http_get(
        client,
        f"{rsshub_base_url}/api/radar/rules",
        allow_configured_base=True,
        timeout=8.0,
    )
    if resp is None:
        return {}
    try:
        data = resp.json()
        if isinstance(data, dict):
            _radar_rules_cache[rsshub_base_url] = (now_mono, data)
            return data
    except ValueError:
        pass
    return {}


def _iter_json_ld_objects(soup: BeautifulSoup) -> list[dict[str, Any]]:
    objs: list[dict[str, Any]] = []
    for script in soup.find_all("script", attrs={"type": re.compile(r"ld\+json", re.IGNORECASE)}):
        raw = script.string or script.get_text() or ""
        if not raw.strip():
            continue
        try:
            parsed = json.loads(raw)
        except ValueError:
            continue
        stack: list[Any] = [parsed]
        while stack:
            node = stack.pop()
            if isinstance(node, list):
                stack.extend(node)
            elif isinstance(node, dict):
                objs.append(node)
                graph = node.get("@graph")
                if isinstance(graph, list):
                    stack.extend(graph)
    return objs


def _extract_image_url(value: Any, base_url: str) -> str:
    if isinstance(value, str) and value.strip():
        return urljoin(base_url, value.strip())
    if isinstance(value, dict):
        for key in ("url", "contentUrl", "@id"):
            v = value.get(key)
            if isinstance(v, str) and v.strip():
                return urljoin(base_url, v.strip())
    if isinstance(value, list) and value:
        return _extract_image_url(value[0], base_url)
    return ""


def _extract_html_signals(
    html: str,
    page_url: str,
    *,
    requested_author: str = "",
) -> dict[str, Any]:
    """Extract JSON-LD, IndieWeb rel='me', author profile URL, avatar hints, and native RSS/Atom links."""
    from bs4 import BeautifulSoup

    soup = BeautifulSoup(html[:MAX_HTML_BYTES], "html.parser")
    norm_requested = normalize_author_name(requested_author)

    signals: dict[str, Any] = {
        "display_name": "",
        "bio": "",
        "avatar_url": "",
        "avatar_source": "",
        "profile_url": "",
        "profile_slug": "",
        "feed_urls": [],
        "same_as": [],
        "og_image": "",
        "meta_description": "",
        "is_multi_author": False,
    }

    # 1. Native <link rel="alternate" type="application/rss+xml|atom+xml|feed+json">
    seen_feeds: set[str] = set()
    for link in soup.find_all("link"):
        rel = [r.lower() for r in (link.get("rel") or [])]
        href = (link.get("href") or "").strip()
        if not href:
            continue
        abs_href = urljoin(page_url, href)
        if "alternate" in rel:
            link_type = (link.get("type") or "").split(";")[0].strip().lower()
            if link_type in _FEED_MIME_TYPES and abs_href not in seen_feeds:
                seen_feeds.add(abs_href)
                signals["feed_urls"].append(abs_href)
        if "me" in rel:
            norm_me = normalize_identity_url(abs_href)
            if norm_me and norm_me not in signals["same_as"]:
                signals["same_as"].append(norm_me)

    # IndieWeb <a rel="me"> and <a rel="author">
    for anchor in soup.find_all("a", href=True):
        rel = [r.lower() for r in (anchor.get("rel") or [])]
        abs_href = urljoin(page_url, str(anchor["href"]).strip())
        if "me" in rel:
            norm_me = normalize_identity_url(abs_href)
            if norm_me and norm_me not in signals["same_as"]:
                signals["same_as"].append(norm_me)
        if "author" in rel and not signals["profile_url"]:
            anchor_text = normalize_author_name(anchor.get_text(" ", strip=True))
            if not norm_requested or not anchor_text or anchor_text == norm_requested:
                signals["profile_url"] = abs_href

    # Meta tags
    og_img = soup.find("meta", attrs={"property": "og:image"}) or soup.find(
        "meta", attrs={"name": "og:image"}
    )
    if og_img and og_img.get("content"):
        signals["og_image"] = urljoin(page_url, str(og_img["content"]).strip())

    meta_desc = soup.find("meta", attrs={"name": "description"}) or soup.find(
        "meta", attrs={"property": "og:description"}
    )
    if meta_desc and meta_desc.get("content"):
        signals["meta_description"] = str(meta_desc["content"]).strip()

    # 2. JSON-LD Person / Author & NewsMediaOrganization signals
    person_nodes: list[dict[str, Any]] = []
    org_publisher_names: set[str] = set()
    for obj in _iter_json_ld_objects(soup):
        obj_types = obj.get("@type")
        type_list = obj_types if isinstance(obj_types, list) else ([obj_types] if obj_types else [])
        type_set = {str(t).lower() for t in type_list}

        if type_set & {"newsmediaorganization", "organization", "corporation"}:
            pub_name = normalize_author_name(str(obj.get("name") or ""))
            if pub_name:
                org_publisher_names.add(pub_name)

        publisher = obj.get("publisher")
        if isinstance(publisher, dict):
            pub_types = publisher.get("@type")
            p_list = pub_types if isinstance(pub_types, list) else ([pub_types] if pub_types else [])
            if any(
                str(t).lower() in {"newsmediaorganization", "organization", "corporation"}
                for t in p_list
            ):
                pub_name = normalize_author_name(str(publisher.get("name") or ""))
                if pub_name:
                    org_publisher_names.add(pub_name)

        if "person" in type_set:
            person_nodes.append(obj)

        author_field = obj.get("author")
        if isinstance(author_field, dict):
            person_nodes.append(author_field)
        elif isinstance(author_field, list):
            for entry in author_field:
                if isinstance(entry, dict):
                    person_nodes.append(entry)

    distinct_person_names = {
        normalize_author_name(str(p.get("name") or ""))
        for p in person_nodes
        if str(p.get("name") or "").strip()
    }
    if len(distinct_person_names) >= 2:
        signals["is_multi_author"] = True

    selected_person: dict[str, Any] | None = None
    if norm_requested:
        for p in person_nodes:
            if normalize_author_name(str(p.get("name") or "")) == norm_requested:
                selected_person = p
                break
    if selected_person is None and person_nodes and not norm_requested:
        selected_person = person_nodes[0]

    if selected_person is not None:
        p_name = str(selected_person.get("name") or "").strip()
        if p_name:
            signals["display_name"] = p_name
        p_desc = str(selected_person.get("description") or "").strip()
        if p_desc:
            signals["bio"] = p_desc
        p_img = _extract_image_url(selected_person.get("image"), page_url)
        if p_img:
            signals["avatar_url"] = p_img
            signals["avatar_source"] = "json_ld_author_image"
        p_url = str(selected_person.get("url") or "").strip()
        if p_url:
            signals["profile_url"] = urljoin(page_url, p_url)
        raw_same_as = selected_person.get("sameAs")
        same_as_list = raw_same_as if isinstance(raw_same_as, list) else ([raw_same_as] if raw_same_as else [])
        for raw_u in same_as_list:
            if isinstance(raw_u, str):
                norm_u = normalize_identity_url(urljoin(page_url, raw_u))
                if norm_u and norm_u not in signals["same_as"]:
                    signals["same_as"].append(norm_u)

    # Publisher distinct from Person author signals a multi-author publication
    effective_name = normalize_author_name(signals["display_name"] or requested_author)
    if org_publisher_names and effective_name and effective_name not in org_publisher_names:
        signals["is_multi_author"] = True

    # Extract profile_slug from profile_url (or page_url itself when fetching an /author/<slug>/ page)
    for candidate_profile_url in (signals["profile_url"], page_url):
        if not candidate_profile_url:
            continue
        slug_match = _AUTHOR_PATH_SEGMENT_RE.search(urlsplit(candidate_profile_url).path)
        if slug_match:
            if not signals["profile_slug"]:
                signals["profile_slug"] = normalize_profile_slug(slug_match.group(1))
            signals["is_multi_author"] = True
            break

    # SPA `<script>` hydration JSON fallback when JSON-LD omitted portrait or bio
    if not signals["avatar_url"] or not signals["bio"]:
        hydration = extract_author_hydration_signals_from_html(
            html[:MAX_HTML_BYTES],
            page_url,
            author_name_hint=signals["display_name"] or requested_author,
        )
        if hydration["avatar_url"] and not signals["avatar_url"]:
            signals["avatar_url"] = hydration["avatar_url"]
            signals["avatar_source"] = "hydration_json_avatar"
        if hydration["bio"] and not signals["bio"]:
            signals["bio"] = hydration["bio"]
        for raw_social in hydration["same_as"]:
            norm_social = normalize_identity_url(raw_social)
            if norm_social and norm_social not in signals["same_as"]:
                signals["same_as"].append(norm_social)

    # Portrait <img> hint (alt matching author name or avatar filename on personal/profile pages)
    if not signals["avatar_url"] and effective_name:
        for img in soup.find_all("img", src=True):
            alt_norm = normalize_author_name(str(img.get("alt") or ""))
            src_val = str(img.get("src") or "").strip()
            if not src_val or src_val.startswith("data:"):
                continue
            abs_src = urljoin(page_url, src_val)
            if is_likely_logo_or_icon_image_url(abs_src):
                continue
            if (alt_norm and effective_name in alt_norm) or _AVATAR_URL_HINT_RE.search(src_val):
                signals["avatar_url"] = abs_src
                signals["avatar_source"] = "html_avatar_img"
                break

    return signals


def _parse_feed_datetime(entry: Any) -> str | None:
    for key in ("published_parsed", "updated_parsed"):
        parsed = entry.get(key)
        if parsed is not None:
            try:
                dt = datetime(
                    parsed.tm_year,
                    parsed.tm_mon,
                    parsed.tm_mday,
                    parsed.tm_hour,
                    parsed.tm_min,
                    parsed.tm_sec,
                    tzinfo=UTC,
                )
                return dt.isoformat()
            except (TypeError, ValueError):
                continue
    for key in ("date_published", "date_modified", "published", "updated"):
        raw = entry.get(key)
        if isinstance(raw, str) and raw.strip():
            return raw.strip()
    return None


def _extract_entry_cover_image(entry: Any) -> str:
    media_content = entry.get("media_content") or []
    if isinstance(media_content, list):
        for mc in media_content:
            if isinstance(mc, dict) and mc.get("url"):
                return str(mc["url"]).strip()
    media_thumb = entry.get("media_thumbnail") or []
    if isinstance(media_thumb, list):
        for mt in media_thumb:
            if isinstance(mt, dict) and mt.get("url"):
                return str(mt["url"]).strip()
    for enc in entry.get("enclosures") or []:
        if isinstance(enc, dict) and str(enc.get("type") or "").startswith("image/") and enc.get("href"):
            return str(enc["href"]).strip()
    return str(entry.get("image") or "").strip()


def _extract_entry_audio_url(entry: Any, *, feed_url: str) -> str:
    """Extract a recording enclosure/media attachment from an RSS or Atom entry."""
    for enc in entry.get("enclosures") or []:
        if not isinstance(enc, dict):
            continue
        href = str(enc.get("href") or enc.get("url") or "").strip()
        mime = str(enc.get("type") or "").strip().lower()
        if href and (mime.startswith("audio/") or re.search(r"\.(?:mp3|m4a|ogg|wav|aac)(?:[?#]|$)", href, re.IGNORECASE)):
            return urljoin(feed_url, href)
    media_content = entry.get("media_content") or []
    if isinstance(media_content, list):
        for media in media_content:
            if not isinstance(media, dict):
                continue
            url = str(media.get("url") or "").strip()
            mime = str(media.get("type") or "").strip().lower()
            medium = str(media.get("medium") or "").strip().lower()
            if url and (mime.startswith("audio/") or medium == "audio"):
                return urljoin(feed_url, url)
    return ""


def _extract_json_feed_audio_url(item: dict[str, Any], *, feed_url: str) -> str:
    """Extract a JSON Feed audio attachment without treating event pages as non-media notices."""
    attachments = item.get("attachments") or []
    if not isinstance(attachments, list):
        return ""
    for attachment in attachments:
        if not isinstance(attachment, dict):
            continue
        url = str(attachment.get("url") or "").strip()
        mime = str(attachment.get("mime_type") or "").strip().lower()
        if url and (mime.startswith("audio/") or re.search(r"\.(?:mp3|m4a|ogg|wav|aac)(?:[?#]|$)", url, re.IGNORECASE)):
            return urljoin(feed_url, url)
    return ""


def _entry_has_video_attachment(entry: Any) -> bool:
    """Detect video enclosures/media attachments in RSS or Atom entries."""
    for enc in entry.get("enclosures") or []:
        if not isinstance(enc, dict):
            continue
        href = str(enc.get("href") or enc.get("url") or "").strip()
        mime = str(enc.get("type") or "").strip().lower()
        if href and (mime.startswith("video/") or re.search(r"\.(?:mp4|m4v|mov|webm)(?:[?#]|$)", href, re.IGNORECASE)):
            return True
    media_content = entry.get("media_content") or []
    if isinstance(media_content, list):
        for media in media_content:
            if not isinstance(media, dict):
                continue
            url = str(media.get("url") or "").strip()
            mime = str(media.get("type") or "").strip().lower()
            medium = str(media.get("medium") or "").strip().lower()
            if url and (mime.startswith("video/") or medium == "video"):
                return True
    return False


def _json_feed_has_video_attachment(item: dict[str, Any]) -> bool:
    """Detect JSON Feed video attachments; audio remains the primary podcast signal."""
    attachments = item.get("attachments") or []
    if not isinstance(attachments, list):
        return False
    for attachment in attachments:
        if not isinstance(attachment, dict):
            continue
        url = str(attachment.get("url") or "").strip()
        mime = str(attachment.get("mime_type") or "").strip().lower()
        if url and (mime.startswith("video/") or re.search(r"\.(?:mp4|m4v|mov|webm)(?:[?#]|$)", url, re.IGNORECASE)):
            return True
    return False


def _clean_summary_text(raw: str) -> str:
    text = re.sub(r"<[^>]+>", " ", raw or "")
    return re.sub(r"\s+", " ", text).strip()[:400]


def parse_feed_payload(
    raw_body: str,
    *,
    feed_url: str,
    requested_author: str = "",
    is_author_scoped_feed: bool = False,
    require_byline: bool = False,
    acquisition_layer: str = "native_rss",
) -> dict[str, Any]:
    """Parse RSS 2.0, Atom, or JSON Feed 1.0/1.1 into author metadata + filtered articles."""
    norm_requested = normalize_author_name(requested_author)
    trimmed = (raw_body or "").lstrip()

    # JSON Feed 1.0 / 1.1 support
    if trimmed.startswith("{"):
        try:
            data = json.loads(trimmed)
        except ValueError:
            data = None
        if isinstance(data, dict) and isinstance(data.get("items"), list):
            feed_authors = data.get("authors") or ([data["author"]] if isinstance(data.get("author"), dict) else [])
            distinct_authors: set[str] = set()
            parsed_articles: list[dict[str, Any]] = []
            for item in data["items"][:MAX_FEED_RAW_ITEMS_SCANNED]:
                if len(parsed_articles) >= MAX_ARTICLES_PER_AUTHOR:
                    break
                if not isinstance(item, dict):
                    continue
                item_url = str(item.get("url") or item.get("external_url") or "").strip()
                item_title = str(item.get("title") or "").strip()
                if not item_url or not item_title:
                    continue
                item_published_at = _parse_feed_datetime(item)
                item_summary = _clean_summary_text(str(item.get("summary") or item.get("content_text") or ""))
                absolute_item_url = urljoin(feed_url, item_url)
                item_audio_url = _extract_json_feed_audio_url(item, feed_url=feed_url)
                item_kind = classify_firecrawl_content_kind(
                    absolute_item_url,
                    title=item_title,
                    summary=item_summary,
                    audio_url=item_audio_url,
                )
                if not item_audio_url and _json_feed_has_video_attachment(item):
                    item_kind = "video"
                if (
                    _is_retail_bookstore_catalog_url(absolute_item_url)
                    or _is_chrome_or_boilerplate_title(item_title, url=absolute_item_url, published_at=item_published_at)
                    or _is_non_media_event_notice(item_title, item_kind)
                ):
                    continue
                item_authors: list[str] = []
                for a in item.get("authors") or ([item["author"]] if isinstance(item.get("author"), dict) else []):
                    if isinstance(a, dict) and a.get("name"):
                        item_authors.append(normalize_author_name(str(a["name"])))
                distinct_authors.update(a for a in item_authors if a)
                if require_byline and (not norm_requested or norm_requested not in item_authors):
                    continue
                if norm_requested and not is_author_scoped_feed and item_authors and norm_requested not in item_authors:
                    continue
                parsed_articles.append(
                    {
                        "title": item_title,
                        "url": urljoin(feed_url, item_url),
                        "summary": item_summary,
                        "published_at": item_published_at,
                        "cover_image_url": str(item.get("image") or item.get("banner_image") or "").strip(),
                        "content_kind": item_kind,
                        "audio_url": item_audio_url,
                        "acquisition_layer": acquisition_layer,
                        "evidence_url": feed_url,
                    }
                )
            multi_author_feed = len(distinct_authors) >= 2 and not is_author_scoped_feed
            avatar = ""
            if is_author_scoped_feed or not multi_author_feed:
                for a in feed_authors:
                    if isinstance(a, dict) and a.get("avatar"):
                        avatar = str(a["avatar"]).strip()
                        break
                if not avatar and not multi_author_feed:
                    avatar = str(data.get("icon") or "").strip()
            bio = str(data.get("description") or "").strip() if (is_author_scoped_feed or not multi_author_feed) else ""
            return {
                "avatar_url": avatar,
                "avatar_source": f"{acquisition_layer}_feed_image" if avatar else "",
                "bio": bio,
                "articles": parsed_articles,
                "is_multi_author_feed": multi_author_feed,
            }

    # RSS / Atom via feedparser
    import feedparser

    parsed = feedparser.parse(raw_body)
    feed_meta = parsed.get("feed") or {}
    entries = parsed.get("entries") or []

    entry_author_names: set[str] = set()
    for entry in entries:
        e_auth = normalize_author_name(str(entry.get("author") or ""))
        if e_auth:
            entry_author_names.add(e_auth)
        for a in entry.get("authors") or []:
            if isinstance(a, dict) and a.get("name"):
                na = normalize_author_name(str(a["name"]))
                if na:
                    entry_author_names.add(na)

    multi_author_feed = len(entry_author_names) >= 2 and not is_author_scoped_feed

    articles: list[dict[str, Any]] = []
    for entry in entries[:MAX_FEED_RAW_ITEMS_SCANNED]:
        if len(articles) >= MAX_ARTICLES_PER_AUTHOR:
            break
        link = str(entry.get("link") or "").strip()
        title = str(entry.get("title") or "").strip()
        if not link or not title:
            continue
        published_at = _parse_feed_datetime(entry)
        summary = _clean_summary_text(str(entry.get("summary") or entry.get("description") or ""))
        absolute_link = urljoin(feed_url, link)
        entry_audio_url = _extract_entry_audio_url(entry, feed_url=feed_url)
        entry_kind = classify_firecrawl_content_kind(
            absolute_link,
            title=title,
            summary=summary,
            audio_url=entry_audio_url,
        )
        if not entry_audio_url and _entry_has_video_attachment(entry):
            entry_kind = "video"
        if (
            _is_retail_bookstore_catalog_url(absolute_link)
            or _is_chrome_or_boilerplate_title(title, url=absolute_link, published_at=published_at)
            or _is_non_media_event_notice(title, entry_kind)
        ):
            continue

        # Multi-author feed isolation: never attribute another writer's article to requested_author!
        if require_byline or (norm_requested and not is_author_scoped_feed):
            e_authors: set[str] = set()
            if entry.get("author"):
                e_authors.add(normalize_author_name(str(entry.get("author"))))
            for a in entry.get("authors") or []:
                if isinstance(a, dict) and a.get("name"):
                    e_authors.add(normalize_author_name(str(a["name"])))
            if require_byline and (not norm_requested or norm_requested not in e_authors):
                continue
            if e_authors and norm_requested not in e_authors:
                continue
            if multi_author_feed and not e_authors:
                continue

        articles.append(
            {
                "title": title,
                "url": absolute_link,
                "summary": summary,
                "published_at": published_at,
                "cover_image_url": _extract_entry_cover_image(entry),
                "content_kind": entry_kind,
                "audio_url": entry_audio_url,
                "acquisition_layer": acquisition_layer,
                "evidence_url": feed_url,
            }
        )

    # Channel-level avatar/bio ONLY when author-scoped or verified single-author feed!
    avatar_url = ""
    bio = ""
    if is_author_scoped_feed or not multi_author_feed:
        feed_image = feed_meta.get("image")
        if isinstance(feed_image, dict) and feed_image.get("href"):
            avatar_url = str(feed_image["href"]).strip()
        elif isinstance(feed_meta.get("itunes_image"), dict) and feed_meta["itunes_image"].get("href"):
            avatar_url = str(feed_meta["itunes_image"]["href"]).strip()
        elif feed_meta.get("icon"):
            avatar_url = str(feed_meta["icon"]).strip()
        elif feed_meta.get("logo"):
            avatar_url = str(feed_meta["logo"]).strip()
        bio = _clean_summary_text(str(feed_meta.get("subtitle") or feed_meta.get("description") or ""))

    return {
        "avatar_url": avatar_url,
        "avatar_source": f"{acquisition_layer}_feed_image" if avatar_url else "",
        "bio": bio,
        "articles": articles,
        "is_multi_author_feed": multi_author_feed,
    }


def _dedupe_article_dicts(articles: list[dict[str, Any]]) -> list[dict[str, Any]]:
    deduped: list[dict[str, Any]] = []
    seen: set[str] = set()
    for art in articles:
        url = normalize_identity_url(str(art.get("url") or art.get("canonical_url") or ""))
        title = str(art.get("title") or "").strip()
        if not url or not title or url in seen:
            continue
        seen.add(url)
        deduped.append({**art, "url": url, "title": title})
        if len(deduped) >= MAX_ARTICLES_PER_AUTHOR:
            break
    return deduped


def _read_substack_feed(client: httpx.Client, result: AuthorAcquisitionResult) -> AuthorAcquisitionResult:
    """Read one publication feed, never a profile, archive, or pagination link."""
    result.substack_rss_only = True
    result.layer_used = "native_rss"
    if result.domain == "substack.com":  # A platform profile is not a publication.
        return result
    result.feed_url = f"https://{result.domain}/feed"
    response = _safe_http_get(client, result.feed_url)
    if response is None:
        return result
    feed = parse_feed_payload(
        response.text, feed_url=str(response.url), requested_author=result.display_name, require_byline=True
    )
    result.articles = _dedupe_article_dicts(feed["articles"])
    result.is_multi_author_signal |= feed["is_multi_author_feed"]
    if not result.is_multi_author_signal:
        result.avatar_url = feed["avatar_url"]
        result.avatar_source = feed["avatar_source"]
        result.bio = feed["bio"]
    return result


def run_layer1_rsshub_and_native(
    *,
    author_name: str = "",
    domain: str = "",
    article_url: str = "",
    profile_url: str = "",
    rsshub_base_url: str | None = None,
    radar_rules: dict[str, Any] | None = None,
    http_client: httpx.Client | None = None,
    substack_rss_only: bool = False,
) -> AuthorAcquisitionResult:
    """Layer 1: RSSHub + RSSHub Radar + Native RSS/Atom/JSON Feed discovery."""
    norm_domain = normalize_domain(domain or profile_url or article_url)
    clean_profile_url = (profile_url or "").strip()
    initial_slug = ""
    if clean_profile_url:
        slug_match = _AUTHOR_PATH_SEGMENT_RE.search(urlsplit(clean_profile_url).path)
        if slug_match:
            initial_slug = normalize_profile_slug(slug_match.group(1))
    result = AuthorAcquisitionResult(
        display_name=(author_name or "").strip(),
        domain=norm_domain,
        profile_url=clean_profile_url,
        profile_slug=initial_slug,
        is_multi_author_signal=is_domain_multi_author(norm_domain),
    )

    owns_client = http_client is None
    client = http_client or httpx.Client(timeout=DEFAULT_HTTP_TIMEOUT_SECONDS)

    try:
        if substack_rss_only or is_substack_host(norm_domain) or AuthorIdentity.objects.filter(
            domain=norm_domain, platform="substack"
        ).exists():
            return _read_substack_feed(client, result)
        discovered_feeds: list[tuple[str, bool, str]] = []  # (feed_url, is_author_scoped, layer)

        # 1A. Extract HTML signals from article_url / profile_url / personal-site homepage
        if article_url and not is_substack_host(article_url):
            resp = _safe_http_get(client, article_url)
            if resp is not None and "html" in (resp.headers.get("content-type", "text/html").lower()):
                if normalize_domain(str(resp.url)) == norm_domain and "substackcdn.com" in resp.text:
                    return _read_substack_feed(client, result)
                sig = _extract_html_signals(resp.text, str(resp.url), requested_author=author_name)
                if sig["is_multi_author"]:
                    result.is_multi_author_signal = True
                if sig["display_name"] and not result.display_name:
                    result.display_name = sig["display_name"]
                if sig["bio"] and not result.bio:
                    result.bio = sig["bio"]
                if sig["avatar_url"] and not result.avatar_url:
                    result.avatar_url = sig["avatar_url"]
                    result.avatar_source = sig["avatar_source"]
                if sig["profile_url"] and not result.profile_url:
                    result.profile_url = sig["profile_url"]
                if sig["profile_slug"] and not result.profile_slug:
                    result.profile_slug = sig["profile_slug"]
                for u in sig["same_as"]:
                    if u not in result.same_as:
                        result.same_as.append(u)
                for f_url in sig["feed_urls"]:
                    discovered_feeds.append((f_url, not result.is_multi_author_signal, "native_rss"))

        # Fetch author profile page when discovered or supplied
        if result.profile_url and not is_substack_host(result.profile_url):
            resp = _safe_http_get(client, result.profile_url)
            if resp is not None and "html" in (resp.headers.get("content-type", "text/html").lower()):
                if normalize_domain(str(resp.url)) == norm_domain and "substackcdn.com" in resp.text:
                    return _read_substack_feed(client, result)
                sig = _extract_html_signals(resp.text, str(resp.url), requested_author=author_name)
                if sig["is_multi_author"]:
                    result.is_multi_author_signal = True
                if sig["display_name"] and not result.display_name:
                    result.display_name = sig["display_name"]
                if sig["bio"] and not result.bio:
                    result.bio = sig["bio"] or sig["meta_description"]
                elif sig["meta_description"] and not result.bio:
                    result.bio = sig["meta_description"]
                if sig["avatar_url"] and not result.avatar_url:
                    result.avatar_url = sig["avatar_url"]
                    result.avatar_source = sig["avatar_source"]
                elif (
                    sig["og_image"]
                    and not result.avatar_url
                    and not result.is_multi_author_signal
                    and not is_likely_logo_or_icon_image_url(sig["og_image"])
                ):
                    result.avatar_url = sig["og_image"]
                    result.avatar_source = "og_image"
                if sig["profile_slug"] and not result.profile_slug:
                    result.profile_slug = sig["profile_slug"]
                for u in sig["same_as"]:
                    if u not in result.same_as:
                        result.same_as.append(u)
                for f_url in sig["feed_urls"]:
                    discovered_feeds.insert(0, (f_url, True, "native_rss"))

        # If not known multi-author and we have a domain without article/profile feeds yet, inspect homepage
        if norm_domain and not result.is_multi_author_signal and not discovered_feeds:
            homepage_url = f"https://{norm_domain}/"
            resp = _safe_http_get(client, homepage_url)
            if resp is not None and "html" in (resp.headers.get("content-type", "text/html").lower()):
                if normalize_domain(str(resp.url)) == norm_domain and "substackcdn.com" in resp.text:
                    return _read_substack_feed(client, result)
                sig = _extract_html_signals(resp.text, str(resp.url), requested_author=author_name)
                if sig["is_multi_author"]:
                    result.is_multi_author_signal = True
                if sig["display_name"] and not result.display_name:
                    result.display_name = sig["display_name"]
                if not result.is_multi_author_signal:
                    result.personal_website = homepage_url
                    if (sig["bio"] or sig["meta_description"]) and not result.bio:
                        result.bio = sig["bio"] or sig["meta_description"]
                    if sig["avatar_url"] and not result.avatar_url:
                        result.avatar_url = sig["avatar_url"]
                        result.avatar_source = sig["avatar_source"]
                    elif (
                        sig["og_image"]
                        and not result.avatar_url
                        and not is_likely_logo_or_icon_image_url(sig["og_image"])
                    ):
                        result.avatar_url = sig["og_image"]
                        result.avatar_source = "og_image"
                for u in sig["same_as"]:
                    if u not in result.same_as:
                        result.same_as.append(u)
                for f_url in sig["feed_urls"]:
                    discovered_feeds.append((f_url, not result.is_multi_author_signal, "native_rss"))

        # 1B. RSSHub + RSSHub Radar route matching (when RSSHUB_BASE_URL is configured)
        base_rsshub = _get_rsshub_base_url(rsshub_base_url)
        if base_rsshub:
            resolved_route: str | None = None

            # Check persisted AuthorIdentity.rsshub_route first
            if norm_domain and result.profile_slug:
                existing_ident = (
                    AuthorIdentity.objects.filter(
                        domain=norm_domain,
                        profile_slug=result.profile_slug,
                    )
                    .exclude(rsshub_route="")
                    .only("rsshub_route")
                    .first()
                )
                if existing_ident is not None:
                    resolved_route = existing_ident.rsshub_route

            # Query open-source RSSHub Radar rules dynamically
            if not resolved_route:
                rules = _fetch_rsshub_radar_rules(
                    client, base_rsshub, radar_rules_override=radar_rules
                )
                for candidate_url in (result.profile_url, article_url, f"https://{norm_domain}/" if norm_domain else ""):
                    if not candidate_url:
                        continue
                    matched = match_rsshub_radar_route(
                        rules, target_url=candidate_url, domain=norm_domain
                    )
                    if matched:
                        resolved_route = matched
                        break

            # Fallback to PublisherProfile.rsshub_namespace + profile_slug if configured in DB
            if not resolved_route and norm_domain and result.profile_slug:
                pub = (
                    PublisherProfile.objects.filter(domain=norm_domain)
                    .exclude(rsshub_namespace="")
                    .only("rsshub_namespace")
                    .first()
                )
                if pub is not None:
                    ns = pub.rsshub_namespace.strip().strip("/")
                    resolved_route = f"/{ns}/{result.profile_slug}"

            if resolved_route:
                result.rsshub_route = resolved_route
                rsshub_feed_url = f"{base_rsshub}{resolved_route}"
                discovered_feeds.insert(0, (rsshub_feed_url, True, "rsshub"))

        # 1C. Fetch & parse discovered feeds (RSSHub first, then native RSS/Atom/JSON Feed)
        seen_feed_urls: set[str] = set()
        for f_url, is_scoped, layer_label in discovered_feeds:
            if f_url in seen_feed_urls:
                continue
            seen_feed_urls.add(f_url)
            is_rsshub = layer_label == "rsshub"
            resp = _safe_http_get(client, f_url, allow_configured_base=is_rsshub)
            if resp is None or not resp.text.strip():
                continue
            final_feed_url = str(resp.url)
            parsed_feed = parse_feed_payload(
                resp.text,
                feed_url=final_feed_url,
                requested_author=result.display_name or author_name,
                is_author_scoped_feed=is_scoped,
                acquisition_layer=layer_label,
            )
            if parsed_feed["is_multi_author_feed"]:
                result.is_multi_author_signal = True
            if parsed_feed["articles"]:
                result.articles = _dedupe_article_dicts([*result.articles, *parsed_feed["articles"]])
                if not result.feed_url:
                    result.feed_url = f_url
                if not result.layer_used or is_rsshub:
                    result.layer_used = layer_label
            if parsed_feed["avatar_url"] and not result.avatar_url and (is_scoped or not result.is_multi_author_signal):
                result.avatar_url = parsed_feed["avatar_url"]
                result.avatar_source = parsed_feed["avatar_source"]
            if parsed_feed["bio"] and not result.bio and (is_scoped or not result.is_multi_author_signal):
                result.bio = parsed_feed["bio"]
            if result.is_sufficient:
                break

        # 1D. Corroborated Bluesky public profile avatar fallback (strictly single explicit
        #     same_as anchor, exact displayName match, fail closed on ambiguous handles,
        #     never guessed handles, ignores banner, SSRF-validated).
        if not result.avatar_url and result.same_as:
            target_norm_name = normalize_author_name(result.display_name or author_name)
            distinct_bsky_handles: set[str] = set()
            for same_as_url in result.same_as:
                bsky_match = re.match(
                    r"^https?://(?:www\.)?bsky\.app/profile/([a-z0-9._:-]+)/?$",
                    str(same_as_url or "").strip(),
                    re.IGNORECASE,
                )
                if bsky_match:
                    distinct_bsky_handles.add(bsky_match.group(1).lower())
            if target_norm_name and len(distinct_bsky_handles) == 1:
                handle = next(iter(distinct_bsky_handles))
                bsky_resp = _safe_http_get(
                    client,
                    f"https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile?actor={handle}",
                    timeout=6.0,
                )
                if bsky_resp is not None:
                    try:
                        bsky_data = bsky_resp.json()
                    except ValueError:
                        bsky_data = None
                    if isinstance(bsky_data, dict):
                        bsky_name = normalize_author_name(str(bsky_data.get("displayName") or ""))
                        bsky_avatar = str(bsky_data.get("avatar") or "").strip()
                        if (
                            bsky_name
                            and bsky_name == target_norm_name
                            and bsky_avatar
                            and not is_likely_logo_or_icon_image_url(bsky_avatar)
                        ):
                            try:
                                assert_safe_public_url(bsky_avatar)
                                result.avatar_url = bsky_avatar
                                result.avatar_source = "bluesky_profile"
                                result.avatar_license = "platform_profile"
                                if (
                                    not result.bio
                                    and isinstance(bsky_data.get("description"), str)
                                    and bsky_data["description"].strip()
                                ):
                                    result.bio = bsky_data["description"].strip()[:500]
                            except (UnsafeURLError, ValueError):
                                pass

        if not result.layer_used and (result.avatar_url or result.bio or result.feed_url):
            result.layer_used = "rsshub" if result.rsshub_route else "native_rss"

        return result
    finally:
        if owns_client:
            client.close()


def canonicalize_firecrawl_url(raw_url: str, *, base_url: str = "") -> str:
    """Canonicalize a URL for persistent fetched_page_urls and article deduplication ledgers."""
    clean = (raw_url or "").strip()
    if not clean or clean.startswith(("data:", "javascript:")):
        return ""
    resolved = urljoin(base_url, clean) if base_url else clean
    parsed = urlsplit(resolved)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return ""
    host = parsed.hostname.lower().removeprefix("www.")
    path = parsed.path.rstrip("/") or "/"
    kept_params = [
        (k, v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=False)
        if k.lower() not in _TRACKING_QUERY_PARAMS
    ]
    kept_params.sort(key=lambda pair: (pair[0], pair[1]))
    qs = f"?{urlencode(kept_params)}" if kept_params else ""
    if path == "/" and not qs:
        return f"https://{host}"
    return f"https://{host}{path}{qs}"


def classify_firecrawl_content_kind(
    url: str,
    *,
    title: str = "",
    summary: str = "",
    audio_url: str = "",
) -> str:
    """Classify a work's content_kind from protocol/platform signals (ZERO editorial domain lists)."""
    parsed = urlsplit(url)
    host = (parsed.hostname or "").lower().removeprefix("www.")
    pathname = (parsed.path or "").lower()

    if audio_url.strip() or _AUDIO_EXT_RE.search(url):
        return "podcast"
    if host in _PODCAST_PLATFORM_HOSTS:
        return "podcast"
    if host == "open.spotify.com" and (
        pathname.startswith("/episode/") or pathname.startswith("/show/")
    ):
        return "podcast"
    if (
        re.search(r"/(?:podcasts?|episodes?)/[^/]+", pathname)
        or _PUBLISHER_AUDIO_PATH_RE.search(pathname)
        or _PODCAST_SLUG_SUFFIX_RE.search(pathname)
    ):
        return "podcast"

    if (
        host in {"youtube.com", "m.youtube.com", "youtu.be"}
        or (host == "vimeo.com" and re.match(r"^/\d+", pathname))
        or re.search(r"/videos?/[^/]+", pathname)
    ):
        return "video"

    if host in {"x.com", "twitter.com"} and re.match(r"^/[^/]+/(?:status|article)/", pathname):
        return "x_article"

    if any(host.endswith(suffix) for suffix in _NEWSLETTER_PLATFORM_SUFFIXES) or re.search(
        r"/(?:newsletters?|issues?)/[^/]+", pathname
    ):
        return "newsletter"

    if _PODCAST_TITLE_SUFFIX_RE.search((title or "").strip()):
        return "podcast"

    # Episode wording is strong evidence only in the title. Summaries often mention an
    # adjacent podcast episode while linking an ordinary written essay.
    if re.search(r"\b(?:podcast\s+episode|episode\s+#?\d+|ep\.\s*\d+)\b", title or "", re.IGNORECASE):
        return "podcast"

    if _is_publisher_book_product_url(url):
        return "book"

    return "article"


def _extract_page_num_from_url(url: str) -> int | None:
    parsed = urlsplit(url)
    for key, val in parse_qsl(parsed.query):
        if key.lower() in {"page", "p", "paged"} and val.isdigit():
            return int(val)
    match = re.search(r"/(?:page|p)/(\d+)(?:/|$)", parsed.path, re.IGNORECASE)
    if match:
        return int(match.group(1))
    return None


def _sort_archive_pagination_urls(urls: list[str]) -> list[str]:
    def sort_key(u: str) -> tuple[int, int]:
        p = _extract_page_num_from_url(u)
        return (0, p) if p is not None else (1, 0)

    retired = substack_archive_domains(urls)
    return sorted((url for url in urls if normalize_domain(url) not in retired), key=sort_key)


def _extract_date_from_url_or_text(url: str, text: str) -> str | None:
    m_num = re.search(r"/(20\d{2})/(0[1-9]|1[0-2])(?:/(0[1-9]|[12]\d|3[01]))?(?:/|$|-)", url)
    if m_num:
        return f"{m_num.group(1)}-{m_num.group(2)}-{m_num.group(3) or '01'}T00:00:00Z"
    m_iso_u = re.search(r"\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b", url)
    if m_iso_u:
        return f"{m_iso_u.group(1)}-{m_iso_u.group(2)}-{m_iso_u.group(3)}T00:00:00Z"
    m_named = re.search(
        r"/(20\d{2})/(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)(?:/(0?[1-9]|[12]\d|3[01]))?(?:/|$)",
        url,
        re.IGNORECASE,
    )
    if m_named:
        mm = _MONTH_MAP.get(m_named.group(2).lower())
        if mm:
            dd = (m_named.group(3) or "01").zfill(2)
            return f"{m_named.group(1)}-{mm}-{dd}T00:00:00Z"

    m_iso_t = re.search(r"\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b", text)
    if m_iso_t:
        return f"{m_iso_t.group(1)}-{m_iso_t.group(2)}-{m_iso_t.group(3)}T00:00:00Z"
    m_mdy = re.search(
        r"\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|"
        r"aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+"
        r"(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?,?\s+(20\d{2})\b",
        text,
        re.IGNORECASE,
    )
    if m_mdy:
        mm = _MONTH_MAP.get(m_mdy.group(1).lower())
        if mm:
            return f"{m_mdy.group(3)}-{mm}-{m_mdy.group(2).zfill(2)}T00:00:00Z"
    m_dmy = re.search(
        r"\b(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?\s+"
        r"(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|"
        r"aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?,?\s+(20\d{2})\b",
        text,
        re.IGNORECASE,
    )
    if m_dmy:
        mm = _MONTH_MAP.get(m_dmy.group(2).lower())
        if mm:
            return f"{m_dmy.group(3)}-{mm}-{m_dmy.group(1).zfill(2)}T00:00:00Z"
    return None


def _scan_markdown_links(markdown: str) -> list[dict[str, Any]]:
    """Linear-time balanced-bracket Markdown image & link scanner (supports multi-line cards)."""
    tokens: list[dict[str, Any]] = []
    n = len(markdown)
    i = 0
    while i < n:
        is_image = markdown[i] == "!" and i + 1 < n and markdown[i + 1] == "["
        is_link = not is_image and markdown[i] == "[" and (i == 0 or markdown[i - 1] != "\\")
        if not is_image and not is_link:
            i += 1
            continue

        label_start = i + 2 if is_image else i + 1
        depth = 1
        pos = label_start
        max_label = min(n, label_start + 1600)
        while pos < max_label and depth > 0:
            ch = markdown[pos]
            if ch == "\\":
                pos += 2
                continue
            if ch == "[":
                depth += 1
            elif ch == "]":
                depth -= 1
            pos += 1
        if depth != 0:
            i += 1
            continue

        close_bracket = pos - 1
        if close_bracket + 1 >= n or markdown[close_bracket + 1] != "(":
            i += 1
            continue

        paren_depth = 1
        href_pos = close_bracket + 2
        max_href = min(n, href_pos + 600)
        while href_pos < max_href and paren_depth > 0:
            ch = markdown[href_pos]
            if ch in {"\n", "\r"}:
                break
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                paren_depth -= 1
            href_pos += 1
        if paren_depth != 0:
            i += 1
            continue

        raw_label = markdown[label_start:close_bracket]
        raw_inner = markdown[close_bracket + 2 : href_pos - 1].strip()
        if raw_inner.startswith("<") and ">" in raw_inner:
            raw_href = raw_inner[1 : raw_inner.index(">")].strip()
        else:
            raw_href = re.split(r'\s+["\'(]', raw_inner, maxsplit=1)[0].strip()

        embedded_img = ""
        if is_link:
            m_img = re.search(r"!\[[^\]]*\]\(([^)\s]+)", raw_label)
            if m_img:
                embedded_img = m_img.group(1).strip()

        tokens.append(
            {
                "kind": "image" if is_image else "link",
                "raw_label": raw_label,
                "raw_href": raw_href,
                "embedded_img": embedded_img,
                "start": i,
                "end": href_pos,
            }
        )
        i = href_pos
    return tokens


def _is_chrome_or_helpdesk_host(url_or_host: str) -> bool:
    """Reject storefront, support, auth, events subdomains and third-party helpdesk SaaS hosts."""
    host = normalize_domain(url_or_host)
    if not host:
        return False
    if _CHROME_SUBDOMAIN_RE.match(host):
        return True
    return any(host == suffix or host.endswith(f".{suffix}") for suffix in _HELPDESK_SAAS_SUFFIXES)


def _is_static_asset_or_document_url(url: str) -> bool:
    """Reject static assets and downloadable office/PDF/EPUB documents (handles URL-encoded paths)."""
    parsed = urlsplit(url)
    raw_path = (parsed.path or "").strip().rstrip("/")
    if not raw_path or raw_path == "/":
        return False
    if _STATIC_ASSET_EXT_RE.search(raw_path):
        return True
    decoded_path = unquote(raw_path).strip().rstrip("/")
    return bool(decoded_path and _STATIC_ASSET_EXT_RE.search(decoded_path))


def _is_book_metadata_catalog_url(url: str) -> bool:
    """Reject bibliographic metadata/edition/scanned-object pages as editorial works."""
    parsed = urlsplit(url)
    path = (parsed.path or "").strip().rstrip("/")
    if not path:
        return False
    if _BOOK_METADATA_CATALOG_PATH_RE.search(path):
        return True
    host = (parsed.hostname or "").lower().removeprefix("www.")
    return (host == "archive.org" or host.endswith(".archive.org")) and bool(re.match(r"^/details/[^/]+", path, re.IGNORECASE))


def _is_publisher_book_product_url(url: str) -> bool:
    """Identify canonical publisher book-product pages without treating chapters as books."""
    segments = [segment for segment in (urlsplit(url).path or "").split("/") if segment]
    for index in range(len(segments) - 1):
        if not re.fullmatch(r"books?", segments[index], re.IGNORECASE):
            continue
        if not re.fullmatch(r"\d{5,}", segments[index + 1]):
            continue
        remainder = segments[index + 2 :]
        if not remainder:
            return True
        # Canonical publisher product pages usually have exactly one title slug after the numeric id.
        # Deeper paths are often book chapters/articles (OUP-style `/book/<id>/chapter/<id>`), so
        # fail conservative rather than excluding real textual works from the article target.
        if len(remainder) > 1:
            return False
        return remainder[0].lower() not in _BOOK_EDITORIAL_CONTINUATION_SEGMENTS
    return False


def _is_retail_bookstore_catalog_url(url: str) -> bool:
    """Reject retail bookstore search/product catalog URLs via URL structure (ZERO domain lists)."""
    parsed = urlsplit(url)
    path = (parsed.path or "").strip()
    if not path:
        return False
    if _is_book_metadata_catalog_url(url):
        return True
    if _RETAIL_PRODUCT_PATH_RE.search(path):
        return True
    if _RETAIL_SEARCH_PATH_RE.search(path):
        query_keys = {k.lower() for k, _ in parse_qsl(parsed.query, keep_blank_values=True)}
        if query_keys & _RETAIL_SEARCH_QUERY_PARAMS:
            return True
    return False


def _has_dated_article_url(url: str) -> bool:
    """Return True when the URL path carries an explicit publication year/date segment."""
    if not url:
        return False
    path = urlsplit(url).path.rstrip("/")
    return bool(_DATED_URL_PATH_RE.search(path))


def _has_academic_article_path(url: str) -> bool:
    """Return True when the URL path uses standard academic article/DOI/JSTOR/PII routing."""
    if not url:
        return False
    return bool(_ACADEMIC_WORK_PATH_RE.search(urlsplit(url).path))


def _is_undated_department_research_area_url(
    url: str,
    *,
    published_at: str | None = None,
) -> bool:
    """Reject undated department research-area URLs like /research/global-studies."""
    if published_at or not url:
        return False
    path = urlsplit(url).path.rstrip("/")
    if not _DEPARTMENT_RESEARCH_AREA_PATH_RE.search(path):
        return False
    if _has_dated_article_url(url):
        return False
    if _RESEARCH_ACADEMIC_EXEMPT_PATH_RE.search(path):
        return False
    return True


def _has_dated_or_deep_article_slug(url: str) -> bool:
    """Require >= 4 hyphenated words in leaf slug OR explicit date path OR academic article/DOI path."""
    if _has_dated_article_url(url) or _has_academic_article_path(url):
        return True
    path = urlsplit(url).path.rstrip("/")
    leaf = path.rsplit("/", 1)[-1] if "/" in path else path
    leaf = re.sub(r"\.[a-z0-9]{1,5}$", "", leaf, flags=re.IGNORECASE)
    slug_parts = [
        p
        for p in re.split(r"[-_]+", leaf)
        if len(p) >= 2 and re.search(r"[a-z0-9]", p, re.IGNORECASE)
    ]
    return len(slug_parts) >= 4


def _is_chrome_or_boilerplate_title(
    title: str,
    *,
    url: str = "",
    published_at: str | None = None,
) -> bool:
    """Reject site chrome, CTA, legal, storefront, promo, CV/book-list, and academic-directory link labels."""
    clean = re.sub(r"\s+", " ", (title or "")).strip()
    if not clean:
        return True
    normalized = _TRAILING_CHROME_PUNCT_RE.sub("", clean).strip()
    if not normalized:
        return True
    lower = normalized.lower()
    if (
        lower in _NON_ARTICLE_TITLES
        or bool(_GENERIC_INFO_OR_EDITIONS_TITLE_RE.match(normalized))
        or "| contributor" in lower
        or bool(re.search(r"\bcontributors?\s+index\b", lower))
        or bool(_PAGINATION_LABEL_RE.match(normalized))
        or bool(_BOILERPLATE_TITLE_RE.match(normalized))
        or bool(_CV_OR_BOOK_LIST_TITLE_RE.search(normalized))
    ):
        return True
    if (
        not published_at
        and (not url or not _has_dated_article_url(url))
        and bool(_UNDATED_ABOUT_ORG_TITLE_RE.match(normalized))
    ):
        return True
    return False


def _is_taxonomy_or_category_title(title: str) -> bool:
    """Detect pure storefront/department category labels ('X & Y', 'X and Y', 'A, B, C')."""
    clean = re.sub(r"\s+", " ", (title or "")).strip()
    if not clean or len(clean) > 64:
        return False
    if any(ch in clean for ch in (":", "?", "!", "—", "–", "|", ";")):
        return False

    # Comma-separated taxonomy list ("Mind, Body, Spirit", "Race, Ethnicity, Nation")
    if "," in clean:
        raw_parts = [p.strip() for p in re.split(r"\s*(?:,|&)\s*", clean) if p.strip()]
        parts: list[str] = []
        for idx, part in enumerate(raw_parts):
            p = (
                re.sub(r"^and\s+", "", part, flags=re.IGNORECASE).strip()
                if idx == len(raw_parts) - 1
                else part
            )
            if p:
                parts.append(p)
        if 3 <= len(parts) <= 5:
            total_words = 0
            all_short = True
            for part in parts:
                words = _WORD_TOKEN_RE.findall(part)
                if not words or len(words) > 2 or any(w.lower() in _TAXONOMY_NON_LABEL_WORDS for w in words):
                    all_short = False
                    break
                total_words += len(words)
            if all_short and total_words <= 6:
                return True
        return False

    # Ampersand category pair ("Biography & Memoir", "Health & Wellness", "Sci-Fi & Fantasy")
    if "&" in clean:
        parts = [p.strip() for p in re.split(r"\s*&\s*", clean) if p.strip()]
        if 2 <= len(parts) <= 3:
            total_words = 0
            all_short = True
            for part in parts:
                words = _WORD_TOKEN_RE.findall(part)
                if not words or len(words) > 2 or any(w.lower() in _TAXONOMY_NON_LABEL_WORDS for w in words):
                    all_short = False
                    break
                total_words += len(words)
            if all_short and total_words <= 4:
                return True
        return False

    # Short "X and Y" category pair ("Gender and Sexuality", "Law and Society")
    if re.search(r"\band\b", clean, re.IGNORECASE):
        parts = [p.strip() for p in re.split(r"\s+\band\b\s+", clean, flags=re.IGNORECASE) if p.strip()]
        if len(parts) == 2:
            total_words = 0
            all_short = True
            for part in parts:
                words = _WORD_TOKEN_RE.findall(part)
                if not words or len(words) > 2 or any(w.lower() in _TAXONOMY_NON_LABEL_WORDS for w in words):
                    all_short = False
                    break
                total_words += len(words)
            if all_short and total_words <= 3:
                return True

    return False


def _is_non_media_event_notice(title: str, content_kind: str) -> bool:
    """Event announcements are notices, not readable author works; recordings remain media works."""
    return content_kind not in {"book", "podcast", "video", "x_article"} and bool(_EVENT_NOTICE_TITLE_RE.search(title or ""))


def _count_textual_author_articles(articles: list[dict[str, Any]]) -> int:
    textual_count = 0
    for article in articles:
        title = str(article.get("title") or "")
        url = str(article.get("url") or "")
        published_at = str(article.get("published_at") or "") or None
        raw_kind = str(article.get("content_kind") or "").strip().lower()
        if raw_kind in {"book", "podcast", "video"}:
            continue
        if raw_kind in {"newsletter", "x_article"}:
            kind = raw_kind
        else:
            kind = classify_firecrawl_content_kind(
                str(article.get("url") or ""),
                title=str(article.get("title") or ""),
                summary=str(article.get("summary") or ""),
                audio_url=str(article.get("audio_url") or ""),
            )
        if kind == "x_article":
            parsed = urlsplit(str(article.get("url") or ""))
            host = (parsed.hostname or "").lower().removeprefix("www.")
            structural_x_article = host in {"x.com", "twitter.com"} and bool(re.match(r"^/[^/]+/article/", parsed.path or "", re.IGNORECASE))
            if article.get("x_article_verified") is not True and not structural_x_article:
                continue
        if kind in {"article", "newsletter", "x_article"}:
            if (
                _is_retail_bookstore_catalog_url(url)
                or _is_chrome_or_boilerplate_title(title, url=url, published_at=published_at)
                or _is_non_media_event_notice(title, kind)
            ):
                continue
            textual_count += 1
    return textual_count


def _has_genuine_article_work_signal(
    *,
    url: str,
    title: str,
    published_at: str | None,
    summary: str,
    content_kind: str,
) -> bool:
    """Require at least one genuine article/work signal on scraped multi-author archive pages."""
    if published_at:
        return True
    if content_kind in {"book", "podcast", "video", "x_article"}:
        return True

    has_dated_path = _has_dated_article_url(url)

    # Pure undated category/taxonomy labels (e.g. "Biography & Memoir", "Mind, Body, Spirit",
    # "Gender and Sexuality", "Race, Ethnicity, Nation") are navigation chrome unless dated.
    if _is_taxonomy_or_category_title(title):
        return has_dated_path

    if (summary or "").strip():
        return True

    # Descriptive headline (>= 4 words excluding '&', or >= 8 CJK chars)
    if len(_CJK_CHAR_RE.findall(title)) >= 8:
        return True
    words = [w for w in _WORD_TOKEN_RE.findall(title) if w != "&"]
    if len(words) >= 4:
        return True

    # Dated (/20xx/), academic (/article/, /doi/, /stable/, /pii/), or deep article URL slug (>= 4 words)
    return _has_dated_or_deep_article_slug(url)


def _profile_slug_matches_author(slug: str, author_name: str) -> bool:
    """Check whether a profile URL slug plausibly matches the target author name."""
    clean_slug = re.sub(r"[^a-z0-9]+", "", (slug or "").lower())
    norm_name = normalize_author_name(author_name)
    if not clean_slug or not norm_name:
        return True
    tokens = [re.sub(r"[^a-z0-9]+", "", tok) for tok in norm_name.split()]
    tokens = [t for t in tokens if len(t) >= 2]
    if not tokens:
        return True
    joined = "".join(tokens)
    if joined in clean_slug or clean_slug in joined:
        return True
    return any(tok in clean_slug for tok in tokens)


def _is_book_review_about_author(title: str, author_name: str) -> bool:
    clean_title = (title or "").strip()
    clean_author = (author_name or "").strip()
    if not clean_title or len(clean_author) < 3:
        return False
    escaped = re.escape(clean_author)
    return bool(
        re.search(rf"\bby\s+{escaped}\b[^\n]{{0,28}}\breview\b", clean_title, re.IGNORECASE)
        or re.search(rf"\breview\b[^\n]{{0,40}}\bby\s+{escaped}\b", clean_title, re.IGNORECASE)
    )


def _is_pagination_candidate(
    candidate_url: str,
    page_url: str,
    label: str,
    *,
    is_personal_site: bool = False,
) -> bool:
    page_host = normalize_domain(page_url)
    cand_host = normalize_domain(candidate_url)
    if not page_host or not cand_host or cand_host != page_host:
        return False
    canon_page = canonicalize_firecrawl_url(page_url)
    canon_cand = canonicalize_firecrawl_url(candidate_url)
    if not canon_page or not canon_cand or canon_cand == canon_page:
        return False
    page_num = _extract_page_num_from_url(candidate_url)
    if page_num is not None and page_num <= 1:
        return False

    page_path = (urlsplit(page_url).path.rstrip("/") or "/").lower()
    cand_path = (urlsplit(candidate_url).path.rstrip("/") or "/").lower()
    under_same_prefix = (
        (
            is_personal_site
            or bool(re.match(r"^/(?:page/\d+|p/\d{1,3}(?:/|$)|archive|writing|essays|articles|posts)", cand_path))
            or bool(_STRICT_PAGINATION_URL_RE.search(candidate_url))
        )
        if page_path == "/"
        else (cand_path == page_path or cand_path.startswith(f"{page_path}/"))
    )
    if _STRICT_PAGINATION_URL_RE.search(candidate_url) and under_same_prefix:
        return True
    if label.strip() and _PAGINATION_LABEL_RE.match(label.strip()) and under_same_prefix:
        return True
    return False


def parse_firecrawl_archive_markdown_and_links(
    *,
    page_url: str,
    markdown: str = "",
    links: list[str] | None = None,
    metadata: dict[str, Any] | None = None,
    author_name: str = "",
    is_personal_site: bool = False,
    fetched_page_urls: set[str] | list[str] | None = None,
) -> dict[str, Any]:
    """Deterministic Strategy A parser for Firecrawl v2 `formats: ["markdown", "links"]` (1 credit/page)."""
    meta = metadata if isinstance(metadata, dict) else {}
    fetched_ledger = {
        canonicalize_firecrawl_url(u)
        for u in (fetched_page_urls or [])
        if canonicalize_firecrawl_url(u)
    }
    canon_page = canonicalize_firecrawl_url(page_url)
    if canon_page:
        fetched_ledger.add(canon_page)

    page_host = normalize_domain(page_url)
    page_path = (urlsplit(page_url).path.rstrip("/") or "/").lower()

    display_name = str(meta.get("author") or "").strip()
    if not display_name and markdown:
        h1_match = re.search(r"^#\s+([^\n]+)", markdown, re.MULTILINE)
        if h1_match:
            h1_clean = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", h1_match.group(1)).strip()
            display_name = re.split(r"\s+[|\u2014\u2013]\s+", h1_clean, maxsplit=1)[0].strip()[:120]
    if not display_name and isinstance(meta.get("title"), str):
        display_name = re.split(r"\s+[|\u2014\u2013]\s+|\s+-\s+", meta["title"], maxsplit=1)[0].strip()[:120]

    bio = str(meta.get("description") or meta.get("ogDescription") or "").strip()[:500]
    avatar_url = ""
    feed_url = ""
    same_as: list[str] = []
    same_as_seen: set[str] = set()
    next_archive_map: dict[str, str] = {}
    cover_by_canon: dict[str, str] = {}

    tokens = _scan_markdown_links(markdown or "")
    norm_author = normalize_author_name(author_name or display_name)

    def _record_same_as(abs_u: str) -> bool:
        if _SOCIAL_SHARE_URL_RE.search(abs_u):
            return False
        c_host = normalize_domain(abs_u)
        if not c_host or c_host == page_host:
            return False
        segs = [s for s in urlsplit(abs_u).path.split("/") if s]
        is_identity = (
            (c_host in {"x.com", "twitter.com"} and len(segs) == 1)
            or (c_host == "github.com" and len(segs) == 1)
            or (c_host == "linkedin.com" and len(segs) >= 2 and segs[0].lower() == "in")
            or (c_host.endswith(".wikipedia.org") and len(segs) >= 2 and segs[0].lower() == "wiki")
            or (len(segs) == 1 and segs[0].startswith("@"))
            or (any(c_host.endswith(suf) for suf in _NEWSLETTER_PLATFORM_SUFFIXES) and len(segs) == 0)
        )
        if not is_identity:
            return False
        norm_sa = normalize_identity_url(abs_u)
        if norm_sa and norm_sa not in same_as_seen:
            same_as_seen.add(norm_sa)
            same_as.append(norm_sa)
        return True

    def _is_scoped_feed(abs_u: str) -> bool:
        if not _FEED_URL_HINT_RE.search(abs_u):
            return False
        if normalize_domain(abs_u) != page_host:
            return False
        if is_personal_site or page_path == "/":
            return True
        c_path = (urlsplit(abs_u).path.rstrip("/") or "/").lower()
        return c_path.startswith(f"{page_path}/") or c_path in {f"{page_path}.rss", f"{page_path}.xml"}

    # Pass 1: portrait avatar & image-link cover map
    for tok in tokens:
        if tok["kind"] == "image":
            img_u = urljoin(page_url, tok["raw_href"])
            if img_u.startswith(("http://", "https://")) and not avatar_url and not _LOGO_OR_ICON_URL_RE.search(img_u):
                alt_norm = normalize_author_name(tok["raw_label"])
                if (norm_author and alt_norm and norm_author in alt_norm) or _AVATAR_URL_HINT_RE.search(img_u):
                    avatar_url = img_u
        elif tok["embedded_img"]:
            abs_href = urljoin(page_url, tok["raw_href"])
            img_u = urljoin(page_url, tok["embedded_img"])
            canon_h = canonicalize_firecrawl_url(abs_href)
            if canon_h and img_u.startswith(("http://", "https://")) and not _LOGO_OR_ICON_URL_RE.search(img_u):
                cover_by_canon.setdefault(canon_h, img_u)

    # Pass 2: articles, feeds, pagination links, same_as
    articles: list[dict[str, Any]] = []
    seen_art_canon: set[str] = set()
    for tok in tokens:
        if tok["kind"] != "link":
            continue
        abs_href = urljoin(page_url, tok["raw_href"])
        if not abs_href.startswith(("http://", "https://")) or _SOCIAL_SHARE_URL_RE.search(abs_href):
            continue

        stripped_label = re.sub(r"!\[[^\]]*\]\([^)]*\)", "", tok["raw_label"])
        lines = [
            re.sub(r"[*_`~#]+", "", ln).strip()
            for ln in stripped_label.splitlines()
            if re.sub(r"[*_`~#]+", "", ln).strip()
        ]
        joined_label = " ".join(lines).strip()

        if not feed_url and _is_scoped_feed(abs_href):
            feed_url = abs_href
            continue
        if _is_pagination_candidate(abs_href, page_url, joined_label, is_personal_site=is_personal_site):
            c_pag = canonicalize_firecrawl_url(abs_href)
            if c_pag and c_pag not in fetched_ledger and c_pag not in next_archive_map:
                next_archive_map[c_pag] = abs_href
            continue

        if _record_same_as(abs_href):
            continue
        if not lines:
            continue

        canon_h = canonicalize_firecrawl_url(abs_href)
        if not canon_h or canon_h == canon_page or canon_h in seen_art_canon:
            continue
        if (
            _is_chrome_or_helpdesk_host(abs_href)
            or _is_static_asset_or_document_url(abs_href)
            or _is_retail_bookstore_catalog_url(abs_href)
        ):
            continue

        parsed_h = urlsplit(abs_href)
        h_path = parsed_h.path.rstrip("/")
        if (
            not h_path
            or h_path == "/"
            or _FEED_URL_HINT_RE.search(abs_href)
            or _BARE_INDEX_SECTION_PATH_RE.match(h_path)
        ):
            continue
        if _STRICT_PAGINATION_URL_RE.search(abs_href):
            continue

        title = lines[0]
        if len(lines) >= 2 and len(title) < 18 and len(lines[1]) >= 18:
            title = lines[1]
            extra_lines = lines[2:]
        else:
            extra_lines = lines[1:]

        cjk_len = len(_CJK_CHAR_RE.findall(title))
        too_short = (
            (cjk_len < 4 and len(title) < 4)
            if is_personal_site
            else (cjk_len < 8 and len(title) < 10)
        )
        if too_short or len(title) > 200 or _is_book_review_about_author(title, author_name):
            continue

        raw_trailing = (markdown or "")[tok["end"] : tok["end"] + 260]
        break_match = _TRAILING_CARD_BREAK_RE.search(raw_trailing)
        trailing = raw_trailing[: break_match.start()] if break_match else raw_trailing
        published_at = _extract_date_from_url_or_text(abs_href, f"{' '.join(extra_lines)}\n{trailing}")

        if _is_chrome_or_boilerplate_title(title, url=abs_href, published_at=published_at):
            continue

        audio_url = abs_href if _AUDIO_EXT_RE.search(abs_href) else ""
        content_kind = classify_firecrawl_content_kind(abs_href, title=title, audio_url=audio_url)
        if _is_non_media_event_notice(title, content_kind):
            continue
        if content_kind not in {"podcast", "video", "x_article"} and (
            _NON_ARTICLE_DIRECTORY_PATH_RE.search(h_path)
            or _is_undated_department_research_area_url(abs_href, published_at=published_at)
        ):
            continue

        summary = ""
        for extra in extra_lines:
            if len(extra) >= 24:
                summary = extra[:320]
                break

        if not is_personal_site and not _has_genuine_article_work_signal(
            url=abs_href,
            title=title,
            published_at=published_at,
            summary=summary,
            content_kind=content_kind,
        ):
            continue

        item_domain = normalize_domain(abs_href)
        seen_art_canon.add(canon_h)
        articles.append(
            {
                "title": title[:200],
                "url": abs_href,
                "summary": summary,
                "published_at": published_at,
                "cover_image_url": cover_by_canon.get(canon_h, ""),
                "source_domain": item_domain,
                "source_name": item_domain,
                "content_kind": content_kind,
                "audio_url": audio_url or None,
                "acquisition_layer": "firecrawl",
            }
        )
        if len(articles) >= MAX_ARTICLES_PER_AUTHOR:
            break

    # Pass 3: raw `links[]` from Firecrawl v2 `formats: ["markdown", "links"]`
    for raw_link in links or []:
        if not isinstance(raw_link, str) or not raw_link.strip():
            continue
        abs_link = urljoin(page_url, raw_link.strip())
        if not abs_link.startswith(("http://", "https://")):
            continue
        if not feed_url and _is_scoped_feed(abs_link):
            feed_url = abs_link
            continue
        if _is_pagination_candidate(abs_link, page_url, "", is_personal_site=is_personal_site):
            c_pag = canonicalize_firecrawl_url(abs_link)
            if c_pag and c_pag not in fetched_ledger and c_pag not in next_archive_map:
                next_archive_map[c_pag] = abs_link
            continue
        _record_same_as(abs_link)

    if not avatar_url:
        og_img = str(meta.get("ogImage") or meta.get("og:image") or "").strip()
        if og_img.startswith(("http://", "https://")) and not _LOGO_OR_ICON_URL_RE.search(og_img):
            avatar_url = og_img

    return {
        "display_name": display_name,
        "bio": bio,
        "avatar_url": avatar_url,
        "feed_url": feed_url,
        "same_as": same_as[:20],
        "articles": articles,
        "next_archive_urls": _sort_archive_pagination_urls(list(next_archive_map.values()))[:25],
    }


class FirecrawlCloudAuthorClient:
    """Layer 2 Firecrawl Cloud v2 Strategy A fallback client (AI Gateway BYOK primary + direct fallback).

    Routing priority:
      1. Cloudflare AI Gateway Custom Provider BYOK when `CF_AIG_TOKEN` and
         `CF_AIG_FIRECRAWL_PROVIDER` (e.g. `custom-firecrawl`) are configured:
         `https://gateway.ai.cloudflare.com/v1/{account_id}/{gateway_id}/{provider}/v2/{path}`
         with `cf-aig-authorization: Bearer <token>` (and optional `cf-aig-byok-alias`) —
         strictly OMITS `Authorization` header so Cloudflare AI Gateway injects the stored BYOK key.
      2. Direct Firecrawl Cloud (`https://api.firecrawl.dev/v2/{path}`) with
         `Authorization: Bearer <FIRECRAWL_API_KEY>` when `FIRECRAWL_API_KEY` is configured.
      3. Fail-closed cleanly when neither is configured (zero network calls).

    Supports Firecrawl v2 Search (limit<=10, sources web+news), 1-credit Scrape (`markdown`+`links`),
    Map, Batch Scrape, Crawl (`maxDiscoveryDepth`), `fetched_page_urls` dedup, and Monitor hook metadata.
    Strictly rejects Firecrawl Local / non-Cloud endpoints.
    """

    def __init__(
        self,
        *,
        api_key: str | None = None,
        base_url: str = FIRECRAWL_CLOUD_API_BASE,
        cf_aig_token: str | None = None,
        cf_aig_firecrawl_provider: str | None = None,
        cf_account_id: str | None = None,
        cf_aig_gateway_id: str | None = None,
        cf_aig_byok_alias: str | None = None,
        http_client: httpx.Client | None = None,
        timeout: float = 20.0,
    ) -> None:
        clean_base = base_url.strip().rstrip("/")
        parsed = urlsplit(clean_base)
        host = (parsed.hostname or "").lower()
        if parsed.scheme != "https" or host not in {"api.firecrawl.dev", CF_AIG_GATEWAY_HOST}:
            raise ValueError(
                "FirecrawlCloudAuthorClient strictly requires https://api.firecrawl.dev/v2 or Cloudflare AI Gateway (Firecrawl Local prohibited)."
            )
        if host == "api.firecrawl.dev" and not parsed.path.rstrip("/").startswith("/v2"):
            raise ValueError("Firecrawl Cloud base URL must use /v2; Firecrawl v1 returns HTTP 410 after shutdown.")
        self.api_key = _get_firecrawl_api_key(api_key)
        self.cf_aig_token = _get_cf_aig_setting(
            cf_aig_token,
            ("CF_AIG_TOKEN", "CLOUDFLARE_AI_GATEWAY_TOKEN"),
            ("CF_AIG_TOKEN", "CLOUDFLARE_AI_GATEWAY_TOKEN"),
        )
        self.cf_aig_firecrawl_provider = _normalize_cf_aig_provider_slug(
            _get_cf_aig_setting(
                cf_aig_firecrawl_provider,
                ("CF_AIG_FIRECRAWL_PROVIDER",),
                ("CF_AIG_FIRECRAWL_PROVIDER",),
            )
        )
        self.cf_account_id = _get_cf_aig_setting(
            cf_account_id,
            ("CF_AI_GATEWAY_ACCOUNT_ID",),
            ("CF_ACCOUNT_ID", "CF_AI_GATEWAY_ACCOUNT_ID"),
            default=DEFAULT_CF_ACCOUNT_ID,
        )
        self.cf_aig_gateway_id = _get_cf_aig_setting(
            cf_aig_gateway_id,
            ("CF_AI_GATEWAY_ID",),
            ("CF_AIG_GATEWAY_ID", "CF_AI_GATEWAY_ID"),
            default=DEFAULT_CF_AIG_GATEWAY_ID,
        )
        self.cf_aig_byok_alias = _get_cf_aig_setting(
            cf_aig_byok_alias,
            ("CF_AIG_BYOK_ALIAS",),
            ("CF_AIG_BYOK_ALIAS",),
        )

        if self.cf_aig_token and self.cf_aig_firecrawl_provider:
            self.routing_mode = "cf_ai_gateway_byok"
            self.base_url = (
                f"https://{CF_AIG_GATEWAY_HOST}/v1/{self.cf_account_id}/"
                f"{self.cf_aig_gateway_id}/{self.cf_aig_firecrawl_provider}/v2"
            )
        elif self.api_key:
            self.routing_mode = "direct_cloud"
            self.base_url = clean_base
        else:
            self.routing_mode = "unconfigured"
            self.base_url = clean_base

        self._client = http_client
        self.timeout = timeout

    @property
    def is_configured(self) -> bool:
        return self.routing_mode in {"cf_ai_gateway_byok", "direct_cloud"}

    def _headers(self) -> dict[str, str]:
        if self.routing_mode == "cf_ai_gateway_byok":
            # MUST omit Authorization header so Cloudflare AI Gateway injects the stored BYOK key
            headers: dict[str, str] = {
                "Content-Type": "application/json",
                "User-Agent": USER_AGENT,
                "cf-aig-authorization": f"Bearer {self.cf_aig_token}",
            }
            if self.cf_aig_byok_alias:
                headers["cf-aig-byok-alias"] = self.cf_aig_byok_alias
            return headers
        return {
            "Authorization": f"Bearer {self.api_key}",
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
        }

    def _request_json_details(
        self,
        method: str,
        path: str,
        *,
        payload: dict[str, Any] | None = None,
        timeout: float | None = None,
    ) -> tuple[dict[str, Any] | None, int, str | None]:
        if not self.is_configured:
            return None, 0, "unconfigured"
        effective_timeout = timeout or self.timeout
        owns_client = self._client is None
        client = self._client or httpx.Client(timeout=effective_timeout)
        try:
            url = f"{self.base_url}/{path.lstrip('/')}"
            resp = client.request(
                method,
                url,
                headers=self._headers(),
                json=payload,
                timeout=effective_timeout,
            )
            if 200 <= resp.status_code < 300:
                data = resp.json()
                if isinstance(data, dict):
                    return data, resp.status_code, None
                return None, resp.status_code, "invalid_json_response"
            logger.warning("Firecrawl Cloud v2 %s %s returned HTTP %s", method, path, resp.status_code)
            return None, resp.status_code, f"http_{resp.status_code}"
        except httpx.TimeoutException as exc:
            logger.warning("Firecrawl Cloud v2 %s %s timed out: %s", method, path, exc)
            return None, 0, "timeout"
        except (httpx.HTTPError, ValueError) as exc:
            logger.warning("Firecrawl Cloud v2 %s %s failed: %s", method, path, exc)
            return None, 0, "request_failed"
        finally:
            if owns_client:
                client.close()

    def _request_json(
        self,
        method: str,
        path: str,
        *,
        payload: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        data, _status, _error = self._request_json_details(method, path, payload=payload)
        return data

    def scrape(
        self,
        url: str,
        *,
        formats: list[Any] | None = None,
        only_main_content: bool = True,
        timeout: float | None = None,
    ) -> tuple[dict[str, Any] | None, int, str | None]:
        """Generic Firecrawl Cloud `/v2/scrape` call shared by non-author extraction fallbacks."""
        safe_url = assert_safe_public_url(url)
        body: dict[str, Any] = {
            "url": safe_url,
            "formats": formats or ["markdown", "html"],
            "onlyMainContent": only_main_content,
        }
        return self._request_json_details("POST", "/scrape", payload=body, timeout=timeout)

    def search(
        self,
        *,
        query: str,
        domain: str = "",
        limit: int = MAX_FIRECRAWL_SEARCH_LIMIT,
        tbs: str | None = None,
        sources: list[str | dict[str, str]] | None = None,
        categories: list[str] | None = None,
        scrape_options: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        """Firecrawl Cloud `/v2/search` strictly capped at total limit <= 10 (2 credits max)."""
        if not self.is_configured or not query.strip():
            return None
        norm_domain = normalize_domain(domain)
        effective_query = query.strip()
        if norm_domain and f"site:{norm_domain}" not in effective_query.lower():
            effective_query = f"{effective_query} site:{norm_domain}"

        normalized_sources: list[dict[str, str]] = []
        seen_src: set[str] = set()
        for src in sources or []:
            src_type = src.get("type", "") if isinstance(src, dict) else str(src)
            src_type = src_type.strip().lower()
            if src_type in {"web", "news", "images"} and src_type not in seen_src:
                seen_src.add(src_type)
                normalized_sources.append({"type": src_type})

        extra_categories: list[str] = []
        for cat in categories or []:
            c = str(cat).strip().lower()
            if c in {"web", "news", "images"}:
                if not sources and c not in seen_src:
                    seen_src.add(c)
                    normalized_sources.append({"type": c})
            elif c:
                extra_categories.append(c)

        total_cap = max(1, min(limit, MAX_FIRECRAWL_SEARCH_LIMIT))
        source_count = max(1, len(normalized_sources))
        per_source_limit = max(1, total_cap // source_count)

        body: dict[str, Any] = {
            "query": effective_query,
            "limit": per_source_limit,
        }
        if normalized_sources:
            body["sources"] = normalized_sources
        if tbs:
            body["tbs"] = tbs
        if extra_categories:
            body["categories"] = extra_categories
        if scrape_options:
            body["scrapeOptions"] = scrape_options
        return self._request_json("POST", "/search", payload=body)

    def scrape_author(
        self,
        url: str,
        *,
        author_name: str = "",
        fetched_page_urls: set[str] | list[str] | None = None,
        use_json_mode: bool = False,
        include_change_tracking: bool = False,
        monitor_tag: str = "",
    ) -> dict[str, Any] | None:
        """Firecrawl Cloud `/v2/scrape` defaulting to 1-credit `formats: ["markdown", "links"]`."""
        if not self.is_configured:
            return None
        safe_url = assert_safe_public_url(url)
        fetched_ledger = {
            canonicalize_firecrawl_url(u)
            for u in (fetched_page_urls or [])
            if canonicalize_firecrawl_url(u)
        }
        canon_target = canonicalize_firecrawl_url(safe_url)
        if canon_target and canon_target in fetched_ledger:
            return None

        formats: list[Any] = ["markdown", "links"]
        if use_json_mode:
            prompt = (
                f"Extract canonical author profile metadata (display_name, bio, portrait avatar_url, "
                f"feed_url, profile_url, same_as links) and list of articles authored by '{author_name}' "
                f"from this page. Never attribute articles written by other authors."
                if author_name
                else "Extract canonical author profile metadata and authored articles list from this page."
            )
            formats.append(
                {
                    "type": "json",
                    "schema": FIRECRAWL_AUTHOR_JSON_SCHEMA,
                    "prompt": prompt,
                }
            )
        if include_change_tracking:
            formats.append(
                {
                    "type": "changeTracking",
                    "modes": ["git-diff", "json"],
                    **({"tag": monitor_tag} if monitor_tag else {}),
                }
            )

        body: dict[str, Any] = {
            "url": safe_url,
            "formats": formats,
            "onlyMainContent": True,
        }
        return self._request_json("POST", "/scrape", payload=body)

    def map_urls(
        self,
        url: str,
        *,
        search: str = "",
        limit: int = 25,
    ) -> list[str]:
        """Firecrawl Cloud `/v2/map` for discovering author profile & paginated archive URLs."""
        if not self.is_configured:
            return []
        safe_url = assert_safe_public_url(url)
        body: dict[str, Any] = {"url": safe_url, "limit": max(1, min(limit, 100))}
        if search.strip():
            body["search"] = search.strip()
        resp = self._request_json("POST", "/map", payload=body)
        if not resp:
            return []
        links = resp.get("links") or (resp.get("data") if isinstance(resp.get("data"), list) else [])
        out: list[str] = []
        for entry in links:
            if isinstance(entry, str) and entry.startswith(("http://", "https://")):
                out.append(entry)
            elif isinstance(entry, dict) and isinstance(entry.get("url"), str):
                out.append(entry["url"])
        return out

    def batch_scrape(
        self,
        urls: list[str],
        *,
        author_name: str = "",
        fetched_page_urls: set[str] | list[str] | None = None,
        use_json_mode: bool = False,
        max_polls: int = 2,
    ) -> list[dict[str, Any]]:
        """Firecrawl Cloud `/v2/batch/scrape` with 1-credit `markdown`+`links` & fetched-URL dedup."""
        if not self.is_configured or not urls:
            return []
        fetched_ledger = {
            canonicalize_firecrawl_url(u)
            for u in (fetched_page_urls or [])
            if canonicalize_firecrawl_url(u)
        }
        safe_urls: list[str] = []
        seen_batch: set[str] = set()
        for u in urls[:10]:
            try:
                safe_u = assert_safe_public_url(u)
            except UnsafeURLError:
                continue
            canon = canonicalize_firecrawl_url(safe_u)
            if not canon or canon in fetched_ledger or canon in seen_batch:
                continue
            seen_batch.add(canon)
            safe_urls.append(safe_u)
        if not safe_urls:
            return []

        formats: list[Any] = ["markdown", "links"]
        if use_json_mode:
            formats.append(
                {
                    "type": "json",
                    "schema": FIRECRAWL_AUTHOR_JSON_SCHEMA,
                    "prompt": f"Extract articles authored by '{author_name}' and author metadata.",
                }
            )

        body: dict[str, Any] = {
            "urls": safe_urls,
            "formats": formats,
            "onlyMainContent": True,
        }
        resp = self._request_json("POST", "/batch/scrape", payload=body)
        if not resp:
            return []
        if isinstance(resp.get("data"), list):
            return [d for d in resp["data"] if isinstance(d, dict)]

        job_id = resp.get("id")
        if isinstance(job_id, str) and job_id:
            for _ in range(max_polls):
                polled = self._request_json("GET", f"/batch/scrape/{job_id}")
                if polled and isinstance(polled.get("data"), list):
                    return [d for d in polled["data"] if isinstance(d, dict)]
        return []

    def crawl_archive(
        self,
        url: str,
        *,
        include_paths: list[str] | None = None,
        fetched_page_urls: set[str] | list[str] | None = None,
        use_json_mode: bool = False,
        limit: int = 10,
        max_discovery_depth: int = 2,
        max_polls: int = 2,
    ) -> list[dict[str, Any]]:
        """Firecrawl Cloud `/v2/crawl` using 1-credit `markdown`+`links` & v2 `maxDiscoveryDepth`."""
        if not self.is_configured:
            return []
        safe_url = assert_safe_public_url(url)
        fetched_ledger = {
            canonicalize_firecrawl_url(u)
            for u in (fetched_page_urls or [])
            if canonicalize_firecrawl_url(u)
        }
        canon_target = canonicalize_firecrawl_url(safe_url)
        if canon_target and canon_target in fetched_ledger:
            return []

        formats: list[Any] = ["markdown", "links"]
        if use_json_mode:
            formats.append({"type": "json", "schema": FIRECRAWL_AUTHOR_JSON_SCHEMA})

        body: dict[str, Any] = {
            "url": safe_url,
            "limit": max(1, min(limit, 25)),
            "maxDiscoveryDepth": max(1, min(max_discovery_depth, 3)),
            "scrapeOptions": {
                "formats": formats,
                "onlyMainContent": True,
            },
        }
        if include_paths:
            body["includePaths"] = include_paths
        resp = self._request_json("POST", "/crawl", payload=body)
        if not resp:
            return []
        if isinstance(resp.get("data"), list):
            return [d for d in resp["data"] if isinstance(d, dict)]

        job_id = resp.get("id")
        if isinstance(job_id, str) and job_id:
            for _ in range(max_polls):
                polled = self._request_json("GET", f"/crawl/{job_id}")
                if polled and isinstance(polled.get("data"), list):
                    return [d for d in polled["data"] if isinstance(d, dict)]
        return []

    @staticmethod
    def build_monitor_hook_metadata(
        *,
        target_url: str,
        author_name: str = "",
        domain: str = "",
        webhook_url: str = "",
    ) -> dict[str, Any]:
        """Build Firecrawl v2 Monitor / Change-Tracking hook configuration for author page updates."""
        norm_domain = normalize_domain(domain or target_url)
        norm_name = normalize_author_name(author_name)
        tag = f"author:{norm_domain}:{norm_name}" if norm_name else f"author:{norm_domain}"
        config: dict[str, Any] = {
            "provider": "firecrawl_cloud_monitor",
            "endpoint": f"{FIRECRAWL_CLOUD_API_BASE}/scrape",
            "url": target_url,
            "formats": [
                "markdown",
                {
                    "type": "changeTracking",
                    "modes": ["git-diff", "json"],
                    "tag": tag[:128],
                },
            ],
            "schedule_hint": "daily",
        }
        if webhook_url.strip():
            config["webhook_url"] = webhook_url.strip()
        return config


def _extract_structured_from_firecrawl_item(
    item: dict[str, Any],
    *,
    fallback_url: str = "",
    author_name: str = "",
    is_personal_site: bool = False,
    fetched_page_urls: set[str] | list[str] | None = None,
) -> dict[str, Any]:
    """Normalize a Firecrawl v2 scrape/batch/crawl item (markdown+links OR JSON) into a flat dict."""
    data_obj = item.get("data") if isinstance(item.get("data"), dict) else item
    if not isinstance(data_obj, dict):
        return {}

    meta = data_obj.get("metadata") if isinstance(data_obj.get("metadata"), dict) else {}
    resolved_url = (
        str(meta.get("sourceURL") or meta.get("url") or data_obj.get("url") or fallback_url).strip()
    )

    json_block: dict[str, Any] = {}
    if isinstance(data_obj.get("json"), dict):
        json_block = data_obj["json"]
    elif isinstance(data_obj.get("extract"), dict):
        json_block = data_obj["extract"]
    elif isinstance(item.get("json"), dict):
        json_block = item["json"]
    elif isinstance(item.get("extract"), dict):
        json_block = item["extract"]

    raw_md = data_obj.get("markdown") if isinstance(data_obj.get("markdown"), str) else ""
    raw_links = data_obj.get("links") if isinstance(data_obj.get("links"), list) else []
    parsed_md: dict[str, Any] = {}
    if (raw_md or raw_links) and resolved_url:
        parsed_md = parse_firecrawl_archive_markdown_and_links(
            page_url=resolved_url,
            markdown=raw_md,
            links=[u for u in raw_links if isinstance(u, str)],
            metadata=meta,
            author_name=author_name,
            is_personal_site=is_personal_site,
            fetched_page_urls=fetched_page_urls,
        )

    if not json_block and not parsed_md:
        return data_obj

    merged_articles = [*(json_block.get("articles") or []), *(parsed_md.get("articles") or [])]
    merged_same_as = list(dict.fromkeys([*(json_block.get("same_as") or []), *(parsed_md.get("same_as") or [])]))
    return {
        "display_name": json_block.get("display_name") or parsed_md.get("display_name") or "",
        "bio": json_block.get("bio") or parsed_md.get("bio") or "",
        "avatar_url": json_block.get("avatar_url") or parsed_md.get("avatar_url") or "",
        "feed_url": json_block.get("feed_url") or parsed_md.get("feed_url") or "",
        "profile_url": json_block.get("profile_url") or resolved_url,
        "same_as": merged_same_as,
        "articles": merged_articles,
        "next_archive_urls": parsed_md.get("next_archive_urls") or [],
    }


def _merge_firecrawl_structured(
    target: AuthorAcquisitionResult,
    structured: dict[str, Any],
) -> None:
    if not isinstance(structured, dict):
        return
    if structured.get("display_name") and not target.display_name:
        target.display_name = str(structured["display_name"]).strip()
    if structured.get("bio") and not target.bio:
        target.bio = str(structured["bio"]).strip()
    if structured.get("avatar_url") and not target.avatar_url:
        avatar = str(structured["avatar_url"]).strip()
        if avatar.startswith(("http://", "https://")):
            target.avatar_url = avatar
            target.avatar_source = "firecrawl_scrape"
    if structured.get("feed_url") and not target.feed_url:
        feed = str(structured["feed_url"]).strip()
        if feed.startswith(("http://", "https://")):
            target.feed_url = feed
    if structured.get("profile_url") and not target.profile_url:
        prof = str(structured["profile_url"]).strip()
        if prof.startswith(("http://", "https://")):
            target.profile_url = prof
    for raw_sa in structured.get("same_as") or []:
        if isinstance(raw_sa, str):
            norm_sa = normalize_identity_url(raw_sa)
            if norm_sa and norm_sa not in target.same_as:
                target.same_as.append(norm_sa)

    fetched_set = {
        canonicalize_firecrawl_url(u)
        for u in target.fetched_page_urls
        if canonicalize_firecrawl_url(u)
    }
    existing_next_set = {
        canonicalize_firecrawl_url(u)
        for u in target.next_archive_urls
        if canonicalize_firecrawl_url(u)
    }
    for raw_next in structured.get("next_archive_urls") or []:
        if not isinstance(raw_next, str):
            continue
        c_next = canonicalize_firecrawl_url(raw_next)
        if c_next and c_next not in fetched_set and c_next not in existing_next_set:
            existing_next_set.add(c_next)
            target.next_archive_urls.append(raw_next)

    incoming_articles: list[dict[str, Any]] = []
    for raw_art in structured.get("articles") or []:
        if not isinstance(raw_art, dict):
            continue
        url = str(raw_art.get("url") or "").strip()
        title = str(raw_art.get("title") or "").strip()
        raw_published = raw_art.get("published_at")
        if (
            url.startswith(("http://", "https://"))
            and title
            and not is_substack_host(url)
            and not _is_chrome_or_helpdesk_host(url)
            and not _is_static_asset_or_document_url(url)
            and not _is_retail_bookstore_catalog_url(url)
            and not _is_chrome_or_boilerplate_title(title, url=url, published_at=raw_published)
        ):
            item_domain = normalize_domain(url)
            audio_url = str(raw_art.get("audio_url") or "").strip() or (
                url if _AUDIO_EXT_RE.search(url) else ""
            )
            content_kind = str(raw_art.get("content_kind") or "").strip() or classify_firecrawl_content_kind(
                url,
                title=title,
                summary=str(raw_art.get("summary") or ""),
                audio_url=audio_url,
            )
            if _is_non_media_event_notice(title, content_kind):
                continue
            art_path = urlsplit(url).path.rstrip("/")
            if content_kind not in {"podcast", "video", "x_article"} and (
                not art_path
                or art_path == "/"
                or _BARE_INDEX_SECTION_PATH_RE.match(art_path)
                or _NON_ARTICLE_DIRECTORY_PATH_RE.search(art_path)
                or _is_undated_department_research_area_url(url, published_at=raw_published)
            ):
                continue
            incoming_articles.append(
                {
                    "title": title,
                    "url": url,
                    "summary": str(raw_art.get("summary") or "").strip(),
                    "published_at": raw_published,
                    "cover_image_url": str(raw_art.get("cover_image_url") or "").strip(),
                    "source_domain": item_domain,
                    "source_name": str(raw_art.get("source_name") or item_domain).strip(),
                    "content_kind": content_kind,
                    "audio_url": audio_url or None,
                    "acquisition_layer": "firecrawl",
                }
            )
    if incoming_articles:
        target.articles = _dedupe_article_dicts([*target.articles, *incoming_articles])


def fetch_next_author_archive_pages_via_firecrawl(
    archive_urls: list[str],
    *,
    author_name: str = "",
    is_personal_site: bool = False,
    fetched_page_urls: list[str] | set[str] | None = None,
    existing_article_urls: list[str] | set[str] | None = None,
    max_pages: int = 2,
    firecrawl_client: FirecrawlCloudAuthorClient | None = None,
) -> dict[str, Any]:
    """Incremental bottom-scroll archive fetcher using Firecrawl v2 1-credit `/v2/scrape` (`markdown`+`links`)."""
    client = firecrawl_client or FirecrawlCloudAuthorClient()
    fetched_ledger = {
        canonicalize_firecrawl_url(u)
        for u in (fetched_page_urls or [])
        if canonicalize_firecrawl_url(u)
    }
    seen_articles = {
        canonicalize_firecrawl_url(u)
        for u in (existing_article_urls or [])
        if canonicalize_firecrawl_url(u)
    }
    if not client.is_configured:
        return {
            "ok": False,
            "used_firecrawl": False,
            "articles": [],
            "fetched_page_urls": sorted(fetched_ledger),
            "newly_fetched_page_urls": [],
            "next_archive_urls": [],
            "skipped_already_fetched_count": 0,
        }

    unseen_targets: list[str] = []
    seen_targets: set[str] = set()
    skipped = 0
    retired = substack_archive_domains(archive_urls)
    for raw_u in archive_urls:
        if normalize_domain(raw_u) in retired:
            continue
        canon = canonicalize_firecrawl_url(raw_u)
        if not canon or canon in seen_targets:
            continue
        seen_targets.add(canon)
        if canon in fetched_ledger:
            skipped += 1
            continue
        unseen_targets.append(raw_u)
        if len(unseen_targets) >= max(1, min(max_pages, 3)):
            break

    if not unseen_targets:
        return {
            "ok": True,
            "used_firecrawl": False,
            "articles": [],
            "fetched_page_urls": sorted(fetched_ledger),
            "newly_fetched_page_urls": [],
            "next_archive_urls": [],
            "skipped_already_fetched_count": skipped,
        }

    new_articles: list[dict[str, Any]] = []
    newly_fetched: list[str] = []
    next_archive_map: dict[str, str] = {}

    for target_url in unseen_targets:
        resp = client.scrape_author(
            target_url,
            author_name=author_name,
            fetched_page_urls=fetched_ledger,
        )
        c_req = canonicalize_firecrawl_url(target_url)
        if c_req and c_req not in fetched_ledger:
            fetched_ledger.add(c_req)
            newly_fetched.append(c_req)
        if not resp:
            continue
        structured = _extract_structured_from_firecrawl_item(
            resp,
            fallback_url=target_url,
            author_name=author_name,
            is_personal_site=is_personal_site,
            fetched_page_urls=fetched_ledger,
        )
        for art in structured.get("articles") or []:
            if not isinstance(art, dict):
                continue
            c_art = canonicalize_firecrawl_url(str(art.get("url") or ""))
            if not c_art or is_substack_host(c_art) or c_art in seen_articles:
                continue
            seen_articles.add(c_art)
            new_articles.append(art)
        for nxt in structured.get("next_archive_urls") or []:
            c_nxt = canonicalize_firecrawl_url(nxt)
            if c_nxt and c_nxt not in fetched_ledger and c_nxt not in next_archive_map:
                next_archive_map[c_nxt] = nxt

    return {
        "ok": True,
        "used_firecrawl": True,
        "articles": new_articles,
        "fetched_page_urls": sorted(fetched_ledger),
        "newly_fetched_page_urls": newly_fetched,
        "next_archive_urls": _sort_archive_pagination_urls(list(next_archive_map.values()))[:25],
        "skipped_already_fetched_count": skipped,
    }


def run_layer2_firecrawl(
    *,
    layer1: AuthorAcquisitionResult,
    author_name: str = "",
    domain: str = "",
    fetched_page_urls: list[str] | set[str] | None = None,
    existing_article_urls: list[str] | set[str] | None = None,
    skip_cross_web_search: bool = False,
    force_trigger: bool = False,
    firecrawl_client: FirecrawlCloudAuthorClient | None = None,
) -> AuthorAcquisitionResult:
    """Layer 2: Firecrawl Cloud v2 Strategy A fallback invoked ONLY when avatar missing OR < 5 works."""
    if layer1.substack_rss_only or is_substack_host(layer1.domain or domain):
        return layer1
    client = firecrawl_client or FirecrawlCloudAuthorClient()
    fetched_ledger = {
        canonicalize_firecrawl_url(u)
        for u in [*(layer1.fetched_page_urls or []), *(fetched_page_urls or [])]
        if canonicalize_firecrawl_url(u)
    }
    merged = AuthorAcquisitionResult(
        display_name=layer1.display_name or (author_name or "").strip(),
        domain=layer1.domain or normalize_domain(domain),
        bio=layer1.bio,
        avatar_url=layer1.avatar_url,
        avatar_source=layer1.avatar_source,
        avatar_license=layer1.avatar_license,
        avatar_attribution=layer1.avatar_attribution,
        feed_url=layer1.feed_url,
        profile_url=layer1.profile_url,
        profile_slug=layer1.profile_slug,
        rsshub_route=layer1.rsshub_route,
        personal_website=layer1.personal_website,
        same_as=list(layer1.same_as),
        articles=list(layer1.articles),
        is_multi_author_signal=layer1.is_multi_author_signal,
        layer_used=layer1.layer_used,
        fetched_page_urls=sorted(fetched_ledger),
        next_archive_urls=list(layer1.next_archive_urls),
    )

    if not force_trigger and not merged.needs_firecrawl_fallback:
        return merged

    if not client.is_configured:
        merged.errors.append("Firecrawl Cloud API key not configured (fail-closed).")
        return merged

    endpoints_used: list[str] = []
    effective_name = merged.display_name or author_name
    effective_domain = merged.domain
    is_personal_site = not merged.is_multi_author_signal
    scraped_profile_domains: set[str] = set()
    existing_canon_articles = {
        canonicalize_firecrawl_url(u)
        for u in [
            *(existing_article_urls or []),
            *(str(a.get("url") or "") for a in merged.articles),
        ]
        if canonicalize_firecrawl_url(u)
    }

    def _mark_fetched(raw_url: str) -> None:
        c = canonicalize_firecrawl_url(raw_url)
        if not c:
            return
        fetched_ledger.add(c)
        merged.fetched_page_urls = sorted(fetched_ledger)
        merged.next_archive_urls = [
            u for u in merged.next_archive_urls if canonicalize_firecrawl_url(u) != c
        ]

    # 2A. Direct 1-credit `/v2/scrape` (`markdown`+`links`) on known profile_url or personal site
    initial_scrape_target = merged.profile_url or (
        f"https://{effective_domain}/"
        if effective_domain and is_personal_site
        else ""
    )
    if initial_scrape_target and not is_substack_archive(initial_scrape_target):
        c_init = canonicalize_firecrawl_url(initial_scrape_target)
        if c_init and c_init not in fetched_ledger:
            scrape_resp = client.scrape_author(
                initial_scrape_target,
                author_name=effective_name,
                fetched_page_urls=fetched_ledger,
            )
            endpoints_used.append("scrape")
            _mark_fetched(initial_scrape_target)
            if scrape_resp:
                d_host = normalize_domain(initial_scrape_target)
                if d_host:
                    scraped_profile_domains.add(d_host)
                _merge_firecrawl_structured(
                    merged,
                    _extract_structured_from_firecrawl_item(
                        scrape_resp,
                        fallback_url=initial_scrape_target,
                        author_name=effective_name,
                        is_personal_site=is_personal_site,
                        fetched_page_urls=fetched_ledger,
                    ),
                )

    # 2B. Cross-web `/v2/search` (limit<=10, sources web+news, NO single-site domain lock!)
    buffered_search_articles: list[dict[str, Any]] = []
    if (
        not skip_cross_web_search
        and effective_name
        and (not merged.avatar_url or _count_textual_author_articles(merged.articles) < TARGET_INITIAL_ARTICLES or not merged.profile_url)
    ):
        search_resp = client.search(
            query=f'"{effective_name}"',
            limit=MAX_FIRECRAWL_SEARCH_LIMIT,
            sources=[{"type": "web"}, {"type": "news"}],
        )
        endpoints_used.append("search")
        if search_resp:
            rows_raw = search_resp.get("data")
            rows: list[Any] = []
            if isinstance(rows_raw, dict):
                rows.extend(rows_raw.get("web") or [])
                rows.extend(rows_raw.get("news") or [])
            elif isinstance(rows_raw, list):
                rows = rows_raw

            profile_candidates: list[tuple[int, str, str]] = []
            for idx, row in enumerate(rows):
                if not isinstance(row, dict):
                    continue
                r_url = str(row.get("url") or "").strip()
                r_title = str(row.get("title") or "").strip()
                if not r_url.startswith(("http://", "https://")):
                    continue
                if (
                    is_substack_host(r_url)
                    or _is_chrome_or_helpdesk_host(r_url)
                    or _is_static_asset_or_document_url(r_url)
                    or _is_retail_bookstore_catalog_url(r_url)
                ):
                    continue
                r_path = urlsplit(r_url).path
                slug_match = _AUTHOR_PATH_SEGMENT_RE.search(r_path)
                if slug_match:
                    cand_slug = normalize_profile_slug(slug_match.group(1))
                    if cand_slug and cand_slug not in _NON_PROFILE_SLUG_WORDS:
                        profile_candidates.append((idx, r_url, cand_slug))
                        continue
                if not r_title:
                    continue
                r_path_clean = r_path.rstrip("/")
                if (
                    not r_path_clean
                    or r_path_clean == "/"
                    or _FEED_URL_HINT_RE.search(r_url)
                    or _BARE_INDEX_SECTION_PATH_RE.match(r_path_clean)
                ):
                    continue
                item_domain = normalize_domain(r_url)
                r_summary = str(row.get("description") or "").strip()
                r_published = (
                    row.get("published_at")
                    or row.get("date")
                    or _extract_date_from_url_or_text(r_url, r_summary)
                )
                audio_url = r_url if _AUDIO_EXT_RE.search(r_url) else ""
                content_kind = classify_firecrawl_content_kind(
                    r_url,
                    title=r_title,
                    summary=r_summary,
                    audio_url=audio_url,
                )
                if _is_non_media_event_notice(r_title, content_kind):
                    continue
                if content_kind not in {"podcast", "video", "x_article"} and (
                    _NON_ARTICLE_DIRECTORY_PATH_RE.search(r_path)
                    or _is_undated_department_research_area_url(r_url, published_at=r_published)
                ):
                    continue
                if (
                    _is_chrome_or_boilerplate_title(r_title, url=r_url, published_at=r_published)
                    or _is_book_review_about_author(r_title, effective_name)
                ):
                    continue
                if not is_personal_site and not _has_genuine_article_work_signal(
                    url=r_url,
                    title=r_title,
                    published_at=r_published,
                    summary=r_summary,
                    content_kind=content_kind,
                ):
                    continue
                c_art = canonicalize_firecrawl_url(r_url)
                if not c_art or c_art in existing_canon_articles:
                    continue
                buffered_search_articles.append(
                    {
                        "title": r_title,
                        "url": r_url,
                        "summary": r_summary,
                        "published_at": r_published,
                        "cover_image_url": str(row.get("imageUrl") or "").strip(),
                        "source_domain": item_domain,
                        "source_name": item_domain,
                        "content_kind": content_kind,
                        "audio_url": audio_url or None,
                        "author_name": str(row.get("author") or "").strip(),
                        "acquisition_layer": "firecrawl",
                    }
                )

            if not merged.profile_url and profile_candidates:
                def _profile_candidate_rank(entry: tuple[int, str, str]) -> tuple[int, int, int, int]:
                    cand_idx, cand_url, cand_slug = entry
                    cand_domain = normalize_domain(cand_url)
                    on_effective_domain = bool(
                        effective_domain
                        and (
                            cand_domain == effective_domain
                            or cand_domain.endswith(f".{effective_domain}")
                        )
                    )
                    matches_author = _profile_slug_matches_author(cand_slug, effective_name)
                    is_contributor_storefront = bool(_CONTRIBUTOR_PATH_RE.search(urlsplit(cand_url).path))
                    return (
                        0 if matches_author else 1,
                        0 if on_effective_domain else 1,
                        1 if is_contributor_storefront else 0,
                        cand_idx,
                    )

                _, best_profile_url, best_profile_slug = min(
                    profile_candidates,
                    key=_profile_candidate_rank,
                )
                merged.profile_url = best_profile_url
                if best_profile_slug and not merged.profile_slug:
                    merged.profile_slug = best_profile_slug

    # 2C. Scrape newly discovered profile_url FIRST via 1-credit `/v2/scrape` (`markdown`+`links`)
    if merged.profile_url and not is_substack_archive(merged.profile_url):
        c_prof = canonicalize_firecrawl_url(merged.profile_url)
        if c_prof and c_prof not in fetched_ledger:
            scrape_resp = client.scrape_author(
                merged.profile_url,
                author_name=effective_name,
                fetched_page_urls=fetched_ledger,
            )
            endpoints_used.append("scrape")
            _mark_fetched(merged.profile_url)
            if scrape_resp:
                p_host = normalize_domain(merged.profile_url)
                if p_host:
                    scraped_profile_domains.add(p_host)
                profile_is_personal = (
                    is_personal_site
                    and not bool(_AUTHOR_PATH_SEGMENT_RE.search(urlsplit(merged.profile_url).path))
                    and (not effective_domain or p_host == effective_domain)
                )
                _merge_firecrawl_structured(
                    merged,
                    _extract_structured_from_firecrawl_item(
                        scrape_resp,
                        fallback_url=merged.profile_url,
                        author_name=effective_name,
                        is_personal_site=profile_is_personal,
                        fetched_page_urls=fetched_ledger,
                    ),
                )

    # Supplement with cross-web search results (filtering out unattributed same-domain mentions
    # on domains whose authoritative profile page was already scraped)
    if buffered_search_articles and _count_textual_author_articles(merged.articles) < TARGET_INITIAL_ARTICLES:
        norm_target = normalize_author_name(effective_name)
        filtered_cross_web: list[dict[str, Any]] = []
        for art in buffered_search_articles:
            art_domain = str(art.get("source_domain") or normalize_domain(str(art.get("url") or "")))
            if art_domain in scraped_profile_domains:
                art_byline = normalize_author_name(str(art.get("author_name") or ""))
                if not art_byline or (norm_target and norm_target not in art_byline and art_byline not in norm_target):
                    continue
            filtered_cross_web.append(art)
        if filtered_cross_web:
            merged.articles = _dedupe_article_dicts([*merged.articles, *filtered_cross_web])

    # 2D. Map (`/v2/map`) + unseen pagination scraping (skipping all URLs in `fetched_page_urls`)
    map_base = merged.profile_url or (
        f"https://{effective_domain}/"
        if effective_domain and is_personal_site
        else ""
    )
    if map_base and not is_substack_archive(map_base) and _count_textual_author_articles(merged.articles) < TARGET_INITIAL_ARTICLES:
        if not merged.next_archive_urls:
            mapped_urls = client.map_urls(map_base, search=effective_name, limit=15)
            endpoints_used.append("map")
            for u in mapped_urls:
                c_u = canonicalize_firecrawl_url(u)
                if c_u and c_u not in fetched_ledger and _PAGINATION_HINT_RE.search(u):
                    merged.next_archive_urls.append(u)

        unseen_paginated = [
            u
            for u in _sort_archive_pagination_urls(merged.next_archive_urls)
            if canonicalize_firecrawl_url(u) not in fetched_ledger
        ][:2]
        if unseen_paginated:
            batch_items = client.batch_scrape(
                unseen_paginated,
                author_name=effective_name,
                fetched_page_urls=fetched_ledger,
            )
            endpoints_used.append("batch_scrape")
            for u in unseen_paginated:
                _mark_fetched(u)
            for idx, b_item in enumerate(batch_items):
                fallback_u = unseen_paginated[idx] if idx < len(unseen_paginated) else map_base
                batch_is_personal = (
                    is_personal_site
                    and not bool(_AUTHOR_PATH_SEGMENT_RE.search(urlsplit(fallback_u).path))
                    and (not effective_domain or normalize_domain(fallback_u) == effective_domain)
                )
                _merge_firecrawl_structured(
                    merged,
                    _extract_structured_from_firecrawl_item(
                        b_item,
                        fallback_url=fallback_u,
                        author_name=effective_name,
                        is_personal_site=batch_is_personal,
                        fetched_page_urls=fetched_ledger,
                    ),
                )

    # 2E. Attach Monitor / Change-Tracking hook metadata for future updates
    monitor_target = merged.profile_url or (
        f"https://{effective_domain}/" if effective_domain and is_personal_site else ""
    )
    if monitor_target:
        merged.monitor_metadata = client.build_monitor_hook_metadata(
            target_url=monitor_target,
            author_name=effective_name,
            domain=effective_domain,
        )
        endpoints_used.append("monitor")

    merged.fetched_page_urls = sorted(fetched_ledger)
    merged.next_archive_urls = _sort_archive_pagination_urls(
        [u for u in merged.next_archive_urls if canonicalize_firecrawl_url(u) not in fetched_ledger]
    )[:25]
    merged.firecrawl_endpoints_used = list(dict.fromkeys(endpoints_used))
    if endpoints_used:
        merged.layer_used = (
            f"{layer1.layer_used}+firecrawl" if layer1.layer_used else "firecrawl"
        )[:32]
    return merged


def _build_enrichment_idempotency_key(
    *,
    author_id: UUID | str | None,
    author_name: str,
    domain: str,
    article_url: str,
    force_refresh: bool,
) -> str:
    raw = "|".join(
        [
            str(author_id or ""),
            normalize_domain(domain or article_url),
            normalize_author_name(author_name),
            normalize_identity_url(article_url),
            timezone.now().strftime("%Y-%m-%d") if not force_refresh else timezone.now().isoformat(),
        ]
    )
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:40]
    return f"author_enrich:{digest}"


def enrich_author(
    *,
    author_id: UUID | str | None = None,
    author_name: str = "",
    domain: str = "",
    article_url: str = "",
    profile_url: str = "",
    idempotency_key: str | None = None,
    force_refresh: bool = False,
    rsshub_base_url: str | None = None,
    radar_rules: dict[str, Any] | None = None,
    http_client: httpx.Client | None = None,
    firecrawl_client: FirecrawlCloudAuthorClient | None = None,
) -> tuple[AuthorEnrichmentJob, dict[str, Any] | None]:
    """Run two-layer Author Registry V2 enrichment and persist SSOT + audit job in PostgreSQL."""
    norm_domain = normalize_domain(domain or profile_url or article_url)
    clean_name = (author_name or "").strip()

    # Resolve existing author if author_id provided
    existing_author = lookup_author_profile(
        author_id=author_id,
        author_name=clean_name,
        domain=norm_domain,
        profile_url=profile_url,
    )
    if existing_author is not None and not clean_name:
        clean_name = existing_author.display_name
    if existing_author is not None and not norm_domain:
        norm_domain = existing_author.primary_domain

    idem_key = (idempotency_key or "").strip()[:160] or _build_enrichment_idempotency_key(
        author_id=author_id,
        author_name=clean_name,
        domain=norm_domain,
        article_url=article_url,
        force_refresh=force_refresh,
    )

    existing_job = AuthorEnrichmentJob.objects.filter(idempotency_key=idem_key).first()
    if (
        existing_job is not None
        and not force_refresh
        and existing_job.status == AuthorEnrichmentJob.Status.COMPLETED
        and existing_job.author is not None
    ):
        payload = get_author_registry_payload(existing_job.author, domain=norm_domain)
        return existing_job, payload

    if existing_job is not None and force_refresh:
        idem_key = f"{idem_key[:130]}:{int(time.time() * 1000) % 1000000}"

    now = timezone.now()
    try:
        job = AuthorEnrichmentJob.objects.create(
            author=existing_author,
            requested_name=clean_name[:255],
            requested_domain=norm_domain[:255],
            requested_article_url=(article_url or "")[:2000],
            status=AuthorEnrichmentJob.Status.RUNNING,
            idempotency_key=idem_key,
            started_at=now,
        )
    except IntegrityError:
        job = AuthorEnrichmentJob.objects.get(idempotency_key=idem_key)
        job.status = AuthorEnrichmentJob.Status.RUNNING
        job.started_at = now
        job.save(update_fields=["status", "started_at"])

    try:
        # Layer 1: RSSHub / RSSHub Radar / Native RSS
        layer1 = run_layer1_rsshub_and_native(
            author_name=clean_name,
            domain=norm_domain,
            article_url=article_url,
            profile_url=profile_url,
            rsshub_base_url=rsshub_base_url,
            radar_rules=radar_rules,
            http_client=http_client,
            substack_rss_only=existing_author is not None
            and norm_domain in substack_archive_domains(existing_author.next_archive_urls or []),
        )

        # Layer 2: Firecrawl Cloud v2 fallback ONLY when Layer 1 has missing avatar OR < 5 works
        if not layer1.needs_firecrawl_fallback:
            final_result = layer1
            fc_unconfigured = False
        else:
            fc = firecrawl_client or FirecrawlCloudAuthorClient()
            fc_unconfigured = not fc.is_configured
            final_result = run_layer2_firecrawl(
                layer1=layer1,
                author_name=clean_name,
                domain=norm_domain,
                firecrawl_client=fc,
            )

        effective_display_name = final_result.display_name or clean_name or norm_domain
        if not effective_display_name:
            job.status = AuthorEnrichmentJob.Status.FAILED
            job.error_message = "Unable to determine author display_name or domain."
            job.completed_at = timezone.now()
            job.save(update_fields=["status", "error_message", "completed_at"])
            return job, None

        completed_ts = timezone.now()
        if final_result.is_sufficient:
            job_status = AuthorEnrichmentJob.Status.COMPLETED
            profile_status = "ready"
        elif final_result.has_avatar or final_result.articles or final_result.bio or final_result.feed_url:
            job_status = (
                AuthorEnrichmentJob.Status.PARTIAL
                if fc_unconfigured or final_result.textual_articles_count < MIN_SUFFICIENT_ARTICLES or not final_result.has_avatar
                else AuthorEnrichmentJob.Status.COMPLETED
            )
            profile_status = "partial" if job_status == AuthorEnrichmentJob.Status.PARTIAL else "ready"
        else:
            job_status = AuthorEnrichmentJob.Status.PARTIAL
            profile_status = "partial"

        # Persist multi-author signal on PublisherProfile if publisher already exists
        if norm_domain and final_result.is_multi_author_signal:
            PublisherProfile.objects.filter(domain=norm_domain, is_multi_author=False).update(
                is_multi_author=True
            )

        resolution = resolve_or_upsert_author(
            display_name=effective_display_name,
            author_id=existing_author.id if existing_author is not None else author_id,
            primary_domain=norm_domain,
            personal_website=final_result.personal_website,
            profile_url=final_result.profile_url,
            profile_slug=final_result.profile_slug,
            platform="substack" if final_result.substack_rss_only else "web",
            rsshub_route=final_result.rsshub_route,
            same_as_urls=final_result.same_as,
            bio=final_result.bio,
            avatar_source_url=final_result.avatar_url,
            avatar_source=final_result.avatar_source,
            avatar_license=final_result.avatar_license,
            avatar_attribution=final_result.avatar_attribution,
            feed_url=final_result.feed_url,
            enrichment_layer=final_result.layer_used or "pending",
            enrichment_status=profile_status,
            last_enriched_at=completed_ts,
        )
        author = resolution.author

        if norm_domain and (final_result.profile_url or final_result.profile_slug or final_result.rsshub_route or final_result.feed_url):
            try:
                upsert_author_identity(
                    author=author,
                    domain=norm_domain,
                    profile_url=final_result.profile_url,
                    profile_slug=final_result.profile_slug,
                    platform="substack" if final_result.substack_rss_only else "web",
                    rsshub_route=final_result.rsshub_route,
                    feed_url=final_result.feed_url,
                    verified_at=completed_ts,
                )
            except ValueError as exc:
                logger.warning("Skipping conflicting AuthorIdentity upsert: %s", exc)

        persisted_articles = upsert_author_articles(
            author,
            final_result.articles,
            acquisition_layer="firecrawl" if "firecrawl" in (final_result.layer_used or "") else (final_result.layer_used or "rsshub"),
            reconcile_snapshot=False,
        )

        job.author = author
        job.status = job_status
        job.layer_used = final_result.layer_used or "none"
        job.firecrawl_endpoints_used = list(final_result.firecrawl_endpoints_used)
        job.articles_discovered = len(persisted_articles)
        job.error_message = "; ".join(final_result.errors)[:1000]
        job.completed_at = completed_ts
        job.save(
            update_fields=[
                "author",
                "status",
                "layer_used",
                "firecrawl_endpoints_used",
                "articles_discovered",
                "error_message",
                "completed_at",
            ]
        )

        payload = get_author_registry_payload(author, domain=norm_domain)
        return job, payload
    except Exception as exc:
        logger.exception("Author enrichment job %s failed", job.id)
        job.status = AuthorEnrichmentJob.Status.FAILED
        job.error_message = str(exc)[:1000]
        job.completed_at = timezone.now()
        job.save(update_fields=["status", "error_message", "completed_at"])
        return job, None
