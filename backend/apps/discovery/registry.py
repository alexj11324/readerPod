"""Author & Publisher Registry V2 SSOT: entity resolution, isolation, and bibliography helpers."""

from __future__ import annotations

import hashlib
import os
import re
import unicodedata
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit
from uuid import UUID

from django.conf import settings
from django.db import transaction
from django.db.models import Exists, F, OuterRef, Q
from django.utils import timezone

from apps.discovery.editorial_taxonomy import build_facets
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDecision,
    ArticleDiscoveryEvidence,
    AuthorArticle,
    AuthorEnrichmentJob,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    PublisherProfile,
)
from apps.discovery.slugs import author_slug
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.models import CanonicalArticle, LibraryItem

_WHITESPACE_RE = re.compile(r"\s+")
_SLUG_CLEAN_RE = re.compile(r"[^a-z0-9._-]+")
_HEX_COLOR_RE = re.compile(r"^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$")
_DOMAIN_LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
_DOMAIN_TLD_RE = re.compile(r"^(?:[a-z]{2,63}|xn--[a-z0-9-]{2,59})$")
DEFAULT_STALE_AFTER_HOURS = 24
DEFAULT_AUTHOR_PAGE_SIZE = 20
MAX_AUTHOR_PAGE_SIZE = 50
MAX_PERSISTED_AUTHOR_ARTICLES = 5000
MAX_FETCHED_PAGE_URLS = 500
MAX_NEXT_ARCHIVE_URLS = 100
# Persist this restriction even if an author later removes a custom-domain feed.
SUBSTACK_RSS_LAYER = "substack_rss"
CANONICAL_CONTENT_KIND_ORDER = ("article", "book", "podcast", "newsletter", "x_article", "video")
_BOOK_EDITORIAL_CONTINUATION_SEGMENTS = frozenset({"article", "backmatter", "chapter", "chapter-abstract", "division", "frontmatter", "section"})
VALID_AUTHOR_CONTENT_KINDS = frozenset(CANONICAL_CONTENT_KIND_ORDER)
_TRACKING_QUERY_PARAMS = frozenset({"fbclid", "gclid", "mc_cid", "mc_eid", "ref", "s"})
_IDENTITY_TRACKING_PARAMS = frozenset(
    {"fbclid", "gclid", "mc_cid", "mc_eid", "ref", "ref_src", "source", "spm", "lang", "locale", "hl"}
)
# Multi-tenant UGC/social/hosting apex hosts whose bare domains belong to platforms,
# never to an individual human writer (platform boundaries, not editorial publisher lists).
_SHARED_HOSTING_APEX_HOSTS = frozenset(
    {
        "beehiiv.com",
        "blogspot.com",
        "bsky.app",
        "facebook.com",
        "ghost.io",
        "github.com",
        "github.io",
        "instagram.com",
        "linkedin.com",
        "medium.com",
        "mirror.xyz",
        "mp.weixin.qq.com",
        "notion.site",
        "open.spotify.com",
        "paragraph.xyz",
        "podcasts.apple.com",
        "reddit.com",
        "substack.com",
        "threads.net",
        "tiktok.com",
        "twitter.com",
        "wikidata.org",
        "wikipedia.org",
        "wordpress.com",
        "x.com",
        "youtu.be",
        "youtube.com",
        "zhihu.com",
    }
)
_RESERVED_X_HANDLES = frozenset(
    {
        "explore",
        "hashtag",
        "home",
        "i",
        "intent",
        "login",
        "messages",
        "notifications",
        "privacy",
        "search",
        "settings",
        "share",
        "signup",
        "tos",
        "widgets",
    }
)
_RESERVED_GITHUB_PATHS = frozenset(
    {
        "about",
        "account",
        "apps",
        "collections",
        "contact",
        "customer-stories",
        "enterprise",
        "events",
        "explore",
        "features",
        "issues",
        "login",
        "marketplace",
        "new",
        "notifications",
        "orgs",
        "organizations",
        "pricing",
        "pulls",
        "search",
        "security",
        "settings",
        "signup",
        "site",
        "sponsors",
        "team",
        "topics",
        "trending",
    }
)


def is_shared_hosting_apex_host(domain: str | None) -> bool:
    """Return True when `domain` is a multi-tenant platform/hosting apex host."""
    norm = normalize_domain(domain)
    if not norm:
        return False
    return norm in _SHARED_HOSTING_APEX_HOSTS or norm.endswith(".wikipedia.org")


def normalize_author_name(name: str) -> str:
    """Normalize an author display name for deterministic matching."""
    normalized = unicodedata.normalize("NFKC", name or "").strip().lower()
    return _WHITESPACE_RE.sub(" ", normalized)


_PLAIN_ASCII_HOST_RE = re.compile(r"^[A-Za-z0-9.-]+$")


def normalize_domain(domain_or_url: str | None) -> str:
    """Extract and normalize a lowercase host without scheme, port, path, or leading www."""
    raw = (domain_or_url or "").strip()
    if not raw:
        return ""
    if _PLAIN_ASCII_HOST_RE.fullmatch(raw):
        host = raw.lower().rstrip(".")
        if host.startswith("www."):
            host = host[4:]
        return host
    candidate = raw if "://" in raw else f"https://{raw}"
    try:
        parsed = urlsplit(candidate)
        host = (parsed.hostname or "").strip().lower().rstrip(".")
    except ValueError:
        return ""
    if host.startswith("www."):
        host = host[4:]
    return host


def is_valid_normalized_publisher_domain(norm: str) -> bool:
    """Validate an already-normalized lowercase bare hostname."""
    if not norm or len(norm) > 253 or "." not in norm:
        return False
    labels = norm.split(".")
    if len(labels) < 2:
        return False
    if not all(_DOMAIN_LABEL_RE.match(label) for label in labels):
        return False
    return bool(_DOMAIN_TLD_RE.match(labels[-1]))


def is_valid_publisher_domain(domain: str | None) -> bool:
    """Validate that a publisher domain normalizes to a syntactically valid public hostname."""
    return is_valid_normalized_publisher_domain(normalize_domain(domain))


def normalize_brand_color_hex(value: str | None) -> str:
    """Normalize a CSS hex color (#RGB or #RRGGBB) to lowercase #rrggbb; return '' if invalid."""
    raw = str(value or "").strip()
    if not raw:
        return ""
    match = _HEX_COLOR_RE.match(raw)
    if not match:
        return ""
    digits = match.group(1).lower()
    if len(digits) == 3:
        digits = "".join(ch * 2 for ch in digits)
    return f"#{digits}"


def _normalize_brand_color_swatch(entry: Any) -> dict[str, Any] | None:
    if not isinstance(entry, dict):
        return None
    norm_hex = normalize_brand_color_hex(entry.get("hex"))
    if not norm_hex:
        return None
    raw_name = entry.get("name")
    clean_name = str(raw_name).strip()[:64] if raw_name is not None else ""
    raw_role = entry.get("role")
    clean_role = str(raw_role).strip().lower()[:32] if raw_role is not None else ""
    raw_rgb = entry.get("rgb")
    clean_rgb: list[int] | None = None
    if (
        isinstance(raw_rgb, (list, tuple))
        and len(raw_rgb) == 3
        and all(isinstance(c, int) and not isinstance(c, bool) and 0 <= c <= 255 for c in raw_rgb)
    ):
        clean_rgb = [int(c) for c in raw_rgb]
    return {
        "hex": norm_hex,
        "name": clean_name or None,
        "rgb": clean_rgb,
        "role": clean_role or None,
        "is_chromatic": bool(entry.get("is_chromatic", False)),
    }


def _merge_brand_colors(
    existing: list[dict[str, Any]] | None,
    incoming: Iterable[dict[str, Any]] | None,
) -> list[dict[str, Any]]:
    merged_by_hex: dict[str, dict[str, Any]] = {}
    order: list[str] = []

    for source in (existing or (), incoming or ()):
        for raw in source:
            swatch = _normalize_brand_color_swatch(raw)
            if swatch is None:
                continue
            key = swatch["hex"]
            if key not in merged_by_hex:
                order.append(key)
                merged_by_hex[key] = swatch
            else:
                prev = merged_by_hex[key]
                merged_by_hex[key] = {
                    "hex": key,
                    "name": swatch["name"] or prev["name"],
                    "rgb": swatch["rgb"] if swatch["rgb"] is not None else prev["rgb"],
                    "role": swatch["role"] or prev["role"],
                    "is_chromatic": bool(swatch["is_chromatic"] or prev["is_chromatic"]),
                }

    return [merged_by_hex[k] for k in order]


def _merge_social_links(
    existing: list[str] | None, incoming: Iterable[str] | None
) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for source in (existing or (), incoming or ()):
        for raw in source:
            cleaned = str(raw or "").strip()
            if not cleaned or not cleaned.startswith(("http://", "https://")):
                continue
            key = normalize_identity_url(cleaned)
            if key and key not in seen:
                seen.add(key)
                result.append(cleaned)
    return result


def normalize_identity_url(url: str | None) -> str:
    """Canonicalize an identity or same_as URL for reliable overlap & hash matching."""
    raw = (url or "").strip()
    if not raw:
        return ""
    parsed = urlsplit(raw)
    if not parsed.scheme or not parsed.netloc:
        return raw.rstrip("/")
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if host.startswith("www."):
        host = host[4:]
    port = parsed.port
    default_port = (scheme == "http" and port == 80) or (scheme == "https" and port == 443)
    netloc = host if (port is None or default_port) else f"{host}:{port}"
    path = parsed.path.rstrip("/")
    return urlunsplit((scheme, netloc, path, parsed.query, ""))


def normalize_profile_slug(slug: str | None) -> str:
    """Normalize an author profile slug (strip leading @ or slashes)."""
    raw = unicodedata.normalize("NFKC", slug or "").strip().lower()
    raw = raw.lstrip("@/")
    raw = raw.rstrip("/")
    return _SLUG_CLEAN_RE.sub("-", raw).strip("-")


def hash_identity_url(url: str | None) -> str:
    """Return SHA-256 hex digest of a normalized identity URL (or empty string if blank)."""
    norm = normalize_identity_url(url)
    if not norm:
        return ""
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()


def parse_uuid(value: UUID | str | None) -> UUID | None:
    """Safely parse a UUID or string representation without raising."""
    if isinstance(value, UUID):
        return value
    raw = str(value or "").strip()
    if not raw:
        return None
    try:
        return UUID(raw)
    except (ValueError, TypeError, AttributeError):
        return None


def _dedupe_urls(urls: Iterable[str] | None) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for raw in urls or ():
        norm = normalize_identity_url(raw)
        if norm and norm not in seen:
            seen.add(norm)
            result.append(norm)
    return result


def _merge_url_lists(existing: list[str] | None, incoming: list[str]) -> list[str]:
    return _dedupe_urls([*(existing or []), *incoming])


def _is_publisher_book_product_path(path: str) -> bool:
    """Match canonical publisher product pages without classifying book chapters as books."""
    segments = [segment for segment in (path or "").split("/") if segment]
    for index in range(len(segments) - 1):
        if not re.fullmatch(r"books?", segments[index], re.IGNORECASE):
            continue
        if not re.fullmatch(r"\d{5,}", segments[index + 1]):
            continue
        remainder = segments[index + 2 :]
        if not remainder:
            return True
        if len(remainder) > 1:
            return False
        return remainder[0].lower() not in _BOOK_EDITORIAL_CONTINUATION_SEGMENTS
    return False


def normalize_content_kind(
    raw: str | None,
    *,
    url: str = "",
    audio_url: str = "",
) -> str:
    """Normalize an AuthorArticle content_kind to the shared 6-value enum."""
    cleaned = str(raw or "").strip().lower()
    if cleaned == "podcast_episode":
        cleaned = "podcast"
    elif cleaned == "x_post":
        cleaned = "x_article"
    if cleaned and cleaned != "article" and cleaned in VALID_AUTHOR_CONTENT_KINDS:
        return cleaned

    if (audio_url or "").strip().startswith(("http://", "https://")):
        return "podcast"

    host = normalize_domain(url)
    path = urlsplit(url).path if url else ""
    if _is_publisher_book_product_path(path):
        return "book"
    if host in {"x.com", "twitter.com"} or host.endswith((".x.com", ".twitter.com")):
        return "x_article"
    if host in {"youtube.com", "youtu.be"} or host.endswith(".youtube.com"):
        return "video"
    if host == "podcasts.apple.com" or host.endswith(".podcasts.apple.com"):
        return "podcast"
    return "article"


def is_substack_host(value: str | None) -> bool:
    host = normalize_domain(value)
    return host == "substack.com" or host.endswith(".substack.com")


def is_substack_archive(url: str) -> bool:
    # Custom domains can retain old API cursors from before RSS-only sync.
    return bool(normalize_domain(url)) and (
        is_substack_host(url) or urlsplit(url).path.rstrip("/") == "/api/v1/archive"
    )


def substack_archive_domains(urls: Iterable[str]) -> set[str]:
    """An API cursor also retires guessed HTML pages for its publication."""
    return {normalize_domain(url) for url in urls if is_substack_archive(url)}


def normalize_archive_page_url(url: str | None) -> str:
    """Canonicalize an archive/pagination URL while preserving meaningful pagination params."""
    raw = (url or "").strip()
    if not raw:
        return ""
    parsed = urlsplit(raw)
    scheme = parsed.scheme.lower()
    if scheme not in {"http", "https"} or not parsed.netloc:
        return ""
    host = (parsed.hostname or "").strip().lower().rstrip(".")
    if host.startswith("www."):
        host = host[4:]
    if not host:
        return ""
    port = parsed.port
    default_port = (scheme == "http" and port == 80) or (scheme == "https" and port == 443)
    netloc = host if (port is None or default_port) else f"{host}:{port}"
    path = parsed.path.rstrip("/") or "/"
    filtered_params = [
        (k, v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=False)
        if not k.lower().startswith("utm_") and k.lower() not in _TRACKING_QUERY_PARAMS
    ]
    filtered_params.sort(key=lambda pair: (pair[0].lower(), pair[1]))
    query = urlencode(filtered_params)
    return urlunsplit((scheme, netloc, "" if path == "/" and not query else path, query, ""))


def merge_pagination_ledgers(
    *,
    existing_fetched: Iterable[str] | None = None,
    incoming_fetched: Iterable[str] | None = None,
    existing_next: Iterable[str] | None = None,
    incoming_next: Iterable[str] | None = None,
) -> tuple[list[str], list[str]]:
    """Merge fetched_page_urls and next_archive_urls guaranteeing already-fetched URLs are never queued again."""
    fetched: list[str] = []
    fetched_set: set[str] = set()
    for raw in (*(existing_fetched or ()), *(incoming_fetched or ())):
        norm = normalize_archive_page_url(raw)
        if norm and norm not in fetched_set:
            fetched_set.add(norm)
            fetched.append(norm)
            if len(fetched) >= MAX_FETCHED_PAGE_URLS:
                break

    next_urls: list[str] = []
    next_set: set[str] = set()
    pending = [*(existing_next or ()), *(incoming_next or ())]
    retired = substack_archive_domains(pending)
    for raw in pending:
        norm = normalize_archive_page_url(raw)
        if norm and normalize_domain(norm) not in retired and norm not in fetched_set and norm not in next_set:
            next_set.add(norm)
            next_urls.append(norm)
            if len(next_urls) >= MAX_NEXT_ARCHIVE_URLS:
                break

    return fetched, next_urls


def _merge_social_handles(
    existing: dict[str, str] | None, incoming: dict[str, str] | None
) -> dict[str, str]:
    merged: dict[str, str] = {}
    for source in (existing or {}, incoming or {}):
        for key, value in source.items():
            clean_key = str(key).strip().lower()
            clean_val = str(value).strip()
            if clean_key and clean_val:
                merged[clean_key] = clean_val
    return merged


def _parse_optional_datetime(value: datetime | str | None) -> datetime | None:
    if value is None:
        return None
    if isinstance(value, datetime):
        if value.tzinfo is None:
            return value.replace(tzinfo=UTC)
        return value
    raw = str(value).strip()
    if not raw:
        return None
    normalized = raw[:-1] + "+00:00" if raw.endswith("Z") else raw
    try:
        dt = datetime.fromisoformat(normalized)
        if dt.tzinfo is None:
            return dt.replace(tzinfo=UTC)
        return dt
    except ValueError:
        return None


def is_domain_multi_author(domain: str | None) -> bool:
    """Signal-driven check for whether a domain hosts multiple independent writers.

    NEVER relies on hardcoded newspaper/publication lists (AGENTS.md D9):
      1. Multi-tenant UGC/hosting apex hosts (platform boundaries, e.g. medium.com, substack.com, x.com).
      2. PublisherProfile.is_multi_author flag set by editorial/web signals.
      3. Cardinality signal: >= 2 distinct AuthorProfile or AuthorIdentity authors on this domain.
    """
    norm_domain = normalize_domain(domain)
    if not norm_domain:
        return False

    if is_shared_hosting_apex_host(norm_domain):
        return True

    pub = PublisherProfile.objects.filter(domain=norm_domain).only("is_multi_author").first()
    if pub is not None and pub.is_multi_author:
        return True

    primary_author_ids = set(
        AuthorProfile.objects.filter(primary_domain=norm_domain).values_list("id", flat=True)[:3]
    )
    if len(primary_author_ids) >= 2:
        return True

    identity_author_ids = set(
        AuthorIdentity.objects.filter(domain=norm_domain).values_list("author_id", flat=True)[:3]
    )
    return len(primary_author_ids | identity_author_ids) >= 2


def _sync_publisher_multi_author_signal(domain: str) -> None:
    """If a PublisherProfile exists for `domain` and >= 2 distinct authors exist, mark is_multi_author."""
    norm_domain = normalize_domain(domain)[:255]
    if not norm_domain:
        return
    if not PublisherProfile.objects.filter(domain=norm_domain, is_multi_author=False).exists():
        return
    if is_domain_multi_author(norm_domain):
        PublisherProfile.objects.filter(domain=norm_domain, is_multi_author=False).update(
            is_multi_author=True,
            updated_at=timezone.now(),
        )


def is_author_personal_site(author: AuthorProfile, domain: str | None = None) -> bool:
    """Signal-driven determination of whether `domain` is this author's own personal site."""
    norm_domain = normalize_domain(domain or author.primary_domain or author.personal_website)
    if not norm_domain:
        return False
    if is_domain_multi_author(norm_domain):
        return False
    personal_host = normalize_domain(author.personal_website)
    if personal_host and personal_host == norm_domain:
        return True
    if author.primary_domain and author.primary_domain == norm_domain:
        pub = PublisherProfile.objects.filter(domain=norm_domain).first()
        if pub is not None and pub.is_multi_author:
            return False
        other_author_exists = (
            AuthorProfile.objects.filter(primary_domain=norm_domain)
            .exclude(id=author.id)
            .exists()
            or AuthorIdentity.objects.filter(domain=norm_domain)
            .exclude(author_id=author.id)
            .exists()
        )
        return not other_author_exists
    return False


def resolve_author_avatar_url(author: AuthorProfile) -> str | None:
    """Resolve the best client-usable avatar URL for an AuthorProfile (R2 CDN -> source URL)."""
    r2_key = (author.avatar_r2_key or "").strip()
    source_url = (author.avatar_source_url or "").strip()

    if r2_key:
        if r2_key.startswith(("http://", "https://")):
            return r2_key
        public_base = (
            getattr(settings, "R2_PUBLIC_BASE_URL", "")
            or os.environ.get("R2_PUBLIC_BASE_URL", "")
        ).strip().rstrip("/")
        if public_base:
            return f"{public_base}/{r2_key.lstrip('/')}"
        if r2_key.startswith("/v1/authors/avatar/"):
            return r2_key
        if not source_url:
            clean_key = r2_key.lstrip("/")
            if clean_key.startswith("authors/avatars/"):
                clean_key = clean_key[len("authors/avatars/") :]
            return f"/v1/authors/avatar/{clean_key}"

    if source_url.startswith(("http://", "https://")):
        return source_url
    return None


@dataclass(frozen=True)
class AuthorResolutionResult:
    """Outcome of resolving or upserting an AuthorProfile."""

    author: AuthorProfile
    created: bool
    matched_by: str
    identity_conflict: bool = False
    conflicting_author_ids: tuple[UUID, ...] = ()


def _fold_author_name_tokens(name: str) -> list[str]:
    folded = unicodedata.normalize("NFKD", unicodedata.normalize("NFC", name or "").lower())
    stripped = "".join(ch for ch in folded if unicodedata.category(ch) != "Mn")
    cleaned = re.sub(r"[^\w]+", " ", stripped, flags=re.UNICODE).replace("_", " ").strip()
    return [tok for tok in cleaned.split() if tok]


def _author_names_compatible(name_a: str, name_b: str) -> bool:
    """True when two human author names are equivalent or compatible variants (parity with Edge)."""
    norm_a = normalize_author_name(name_a)
    norm_b = normalize_author_name(name_b)
    if not norm_a or not norm_b:
        return True
    if norm_a == norm_b:
        return True
    tokens_a = _fold_author_name_tokens(name_a)
    tokens_b = _fold_author_name_tokens(name_b)
    if not tokens_a or not tokens_b:
        return True
    if sorted(tokens_a) == sorted(tokens_b):
        return True

    def _is_multiset_subset(small: list[str], large: list[str]) -> bool:
        remaining = list(large)
        for token in small:
            if token not in remaining:
                return False
            remaining.remove(token)
        return True

    if _is_multiset_subset(tokens_a, tokens_b) or _is_multiset_subset(tokens_b, tokens_a):
        return True
    if len(tokens_a) == len(tokens_b) and len(tokens_a) >= 2:
        rem_b = list(tokens_b)
        unmatched_a: list[str] = []
        for token in tokens_a:
            if token in rem_b:
                rem_b.remove(token)
            else:
                unmatched_a.append(token)
        if len(unmatched_a) == 1 and len(rem_b) == 1:
            shorter, longer = sorted((unmatched_a[0], rem_b[0]), key=len)
            if len(shorter) >= 3 and longer.startswith(shorter):
                return True
    compact_a = "".join(tokens_a)
    compact_b = "".join(tokens_b)
    return len(compact_a) >= 4 and compact_a == compact_b


def _canonical_same_as_match_key(url: str | None) -> str:
    """Canonical matching key unifying http/https, twitter/x, Wikidata QID case, and tracking params."""
    raw = (url or "").strip()
    if not raw:
        return ""
    candidate = raw if "://" in raw else f"https://{raw}"
    try:
        parsed = urlsplit(candidate)
    except ValueError:
        return ""
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        return ""
    host = parsed.hostname.lower().rstrip(".")
    for prefix in ("www.", "mobile."):
        if host.startswith(prefix):
            host = host[len(prefix) :]
    if host == "twitter.com":
        host = "x.com"
    path = parsed.path.rstrip("/")
    if host == "x.com":
        path = path.lower()
    elif host == "wikidata.org":
        qid_match = re.fullmatch(r"/wiki/(Q[1-9]\d*)", path, re.IGNORECASE)
        if qid_match:
            path = f"/wiki/{qid_match.group(1).upper()}"
    elif host == "bsky.app":
        bsky_match = re.fullmatch(r"/profile/([A-Za-z0-9._:-]+)", path)
        if bsky_match:
            path = f"/profile/{bsky_match.group(1).lower()}"
    elif host == "github.com":
        gh_match = re.fullmatch(r"/([A-Za-z0-9][A-Za-z0-9-]{0,38})", path)
        if gh_match:
            path = f"/{gh_match.group(1).lower()}"
    elif re.fullmatch(r"/@[A-Za-z0-9_.-]+", path):
        path = path.lower()
    filtered_params = [
        (k, v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=False)
        if not k.lower().startswith("utm_") and k.lower() not in _IDENTITY_TRACKING_PARAMS
    ]
    filtered_params.sort(key=lambda pair: (pair[0].lower(), pair[1]))
    query = urlencode(filtered_params)
    return urlunsplit(("https", host, path, query, ""))


def _wikidata_qid_from_url(url: str) -> str:
    match_key = _canonical_same_as_match_key(url)
    if not match_key:
        return ""
    parsed = urlsplit(match_key)
    if parsed.hostname != "wikidata.org":
        return ""
    match = re.fullmatch(r"/wiki/(Q[1-9]\d*)", parsed.path)
    return match.group(1) if match else ""


def _substack_user_id_from_url(url: str) -> str:
    match_key = _canonical_same_as_match_key(url)
    if not match_key:
        return ""
    parsed = urlsplit(match_key)
    if parsed.hostname != "substack.com":
        return ""
    match = re.fullmatch(r"/profile/(\d{1,20})", parsed.path)
    return match.group(1) if match else ""


def _strong_identity_conflict(urls_a: Iterable[str], urls_b: Iterable[str]) -> bool:
    """True when two identity URL sets carry disjoint immutable person IDs (Wikidata QID or Substack UID)."""
    qids_a = {qid for u in urls_a if (qid := _wikidata_qid_from_url(u))}
    qids_b = {qid for u in urls_b if (qid := _wikidata_qid_from_url(u))}
    if qids_a and qids_b and qids_a.isdisjoint(qids_b):
        return True
    uids_a = {uid for u in urls_a if (uid := _substack_user_id_from_url(u))}
    uids_b = {uid for u in urls_b if (uid := _substack_user_id_from_url(u))}
    return bool(uids_a and uids_b and uids_a.isdisjoint(uids_b))


def _is_strong_same_as_url(url: str, *, excluded_domains: set[str] | None = None) -> bool:
    """True when `url` is a person-scoped cross-site identity anchor (never a shared platform or publisher root)."""
    match_key = _canonical_same_as_match_key(url)
    if not match_key:
        return False
    parsed = urlsplit(match_key)
    host = (parsed.hostname or "").lower()
    segments = [seg for seg in parsed.path.split("/") if seg]
    if _wikidata_qid_from_url(match_key) or _substack_user_id_from_url(match_key):
        return True
    if host.endswith(".wikipedia.org") and len(segments) == 2 and segments[0] == "wiki":
        title = segments[1]
        if not re.match(r"^(?:special|category|help|wikipedia|file|template|portal|talk):", title, re.IGNORECASE) and title.lower() != "main_page":
            return True
    if host == "x.com" and len(segments) == 1:
        handle = segments[0].lstrip("@").lower()
        return bool(re.fullmatch(r"[a-z0-9_]{1,15}", handle)) and handle not in _RESERVED_X_HANDLES
    if host == "bsky.app" and len(segments) == 2 and segments[0] == "profile":
        return bool(re.fullmatch(r"[a-z0-9._:-]{3,253}", segments[1].lower()))
    if host == "github.com" and len(segments) == 1:
        username = segments[0].lower()
        return bool(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,38}", username)) and username not in _RESERVED_GITHUB_PATHS
    if host == "linkedin.com" and len(segments) == 2 and segments[0].lower() == "in":
        return bool(re.fullmatch(r"[a-z0-9][a-z0-9._-]{1,100}", segments[1].lower()))
    if len(segments) == 1 and segments[0].startswith("@") and len(segments[0]) >= 3 and not parsed.query:
        return True
    if not segments and not parsed.query:
        if excluded_domains and host in excluded_domains:
            return False
        if is_shared_hosting_apex_host(host):
            return False
        return not is_domain_multi_author(host)
    return False


def _strong_same_as_key_set(urls: Iterable[str], *, excluded_domains: set[str] | None = None) -> set[str]:
    return {
        key
        for raw in urls or ()
        if raw
        and (key := _canonical_same_as_match_key(raw))
        and _is_strong_same_as_url(key, excluded_domains=excluded_domains)
    }


def _find_by_same_as_urls(
    normalized_same_as: list[str],
    *,
    author_name: str = "",
    excluded_domains: set[str] | None = None,
) -> AuthorProfile | None:
    if not normalized_same_as:
        return None
    target_strong = _strong_same_as_key_set(normalized_same_as, excluded_domains=excluded_domains)
    if not target_strong:
        return None
    matched_ids: list[UUID] = []
    # Fetch only lightweight matching columns instead of full profiles/JSON ledgers.
    candidates = (
        AuthorProfile.objects.exclude(same_as_urls=[])
        .order_by("created_at")
        .values_list("id", "display_name", "same_as_urls")
    )
    for candidate_id, candidate_name, raw_urls in candidates:
        if author_name and not _author_names_compatible(author_name, candidate_name or ""):
            continue
        candidate_urls = [u for u in (raw_urls or []) if u]
        if _strong_identity_conflict(normalized_same_as, candidate_urls):
            continue
        existing_strong = _strong_same_as_key_set(candidate_urls, excluded_domains=excluded_domains)
        if target_strong & existing_strong:
            matched_ids.append(candidate_id)
            if len(matched_ids) > 1:
                # Ambiguous strong-URL hit across multiple live profiles -> fail closed.
                return None
    if len(matched_ids) != 1:
        return None
    return AuthorProfile.objects.filter(pk=matched_ids[0]).first()


def _find_by_author_identity(
    *,
    domain: str = "",
    profile_url: str = "",
    profile_slug: str = "",
    normalized_name: str = "",
) -> AuthorProfile | None:
    """Lookup an AuthorProfile via AuthorIdentity (domain + profile_url_hash or profile_slug)."""
    norm_domain = normalize_domain(domain or profile_url)
    url_hash = hash_identity_url(profile_url)
    norm_slug = normalize_profile_slug(profile_slug)

    if url_hash:
        qs = AuthorIdentity.objects.select_related("author").filter(profile_url_hash=url_hash)
        if norm_domain:
            qs = qs.filter(domain=norm_domain)
        identity = qs.order_by("created_at").first()
        if identity is not None:
            if normalized_name and identity.author.normalized_name != normalized_name:
                return None
            return identity.author

    if norm_domain and norm_slug:
        identity = (
            AuthorIdentity.objects.select_related("author")
            .filter(domain=norm_domain, profile_slug=norm_slug)
            .order_by("created_at")
            .first()
        )
        if identity is not None:
            if normalized_name and identity.author.normalized_name != normalized_name:
                return None
            return identity.author

    return None


def _identity_overlap_with_winner(
    candidate: AuthorProfile,
    winner_same_as_raw: list[str],
    winner_strong_keys: set[str],
) -> bool:
    """True when the candidate carries first-party identity URLs the winner claims as its own.

    A bare same-name match is never enough: namesakes must stay separate. Conflicting strong
    identifiers (disjoint Wikidata QIDs or Substack UIDs) always veto merging. Only strong
    person-scoped identity-URL evidence counts — never bare shared-hosting or multi-author roots.
    """
    candidate_same_as_raw = [u for u in (candidate.same_as_urls or []) if u]
    if _strong_identity_conflict(winner_same_as_raw, candidate_same_as_raw):
        return False
    candidate_strong = _strong_same_as_key_set(candidate_same_as_raw)
    if winner_strong_keys & candidate_strong:
        return True
    candidate_urls: list[str] = []
    personal = _canonical_same_as_match_key(candidate.personal_website)
    if personal and _is_strong_same_as_url(personal):
        candidate_urls.append(personal)
    feed = (candidate.feed_url or "").strip()
    if feed:
        normalized_feed = _canonical_same_as_match_key(feed)
        if normalized_feed and _is_strong_same_as_url(normalized_feed):
            candidate_urls.append(normalized_feed)
        base = re.sub(r"/(feed|rss|atom|feed\.xml|rss\.xml|index\.xml)/?$", "", normalized_feed)
        if base and base != normalized_feed and _is_strong_same_as_url(base):
            candidate_urls.append(base)
    if any(url in winner_strong_keys for url in candidate_urls):
        return True
    # Only an empty seed on a single-writer site can be identified by the site
    # itself. A profile path or query on that host says nothing about a namesake.
    domain = normalize_domain(candidate.primary_domain)
    if not domain or candidate_same_as_raw or personal or feed or candidate.social_handles:
        return False
    return (
        f"https://{domain}" in winner_strong_keys
        and not candidate.identities.exists()
        and not is_domain_multi_author(domain)
    )


@transaction.atomic
def merge_identity_overlap_duplicates(winner: AuthorProfile) -> list[UUID]:
    """Merge stale duplicate same-name profiles into the authoritative winner.

    The Edge registry treats overlapping sameAs identity as the same person and keeps a
    single canonical record. PostgreSQL rows synced before that identity evidence existed
    (empty same_as placeholders, per-domain seeds) never matched again and lingered as
    duplicates. When an authoritative upsert now proves the overlap, the loser rows must be
    merged away: works/identities reassigned, then the row deleted — new truth replaces the
    old representation instead of both surviving.
    """
    if not winner.pk:
        return []
    winner_same_as_raw = [u for u in (winner.same_as_urls or []) if u]
    winner_strong_keys = _strong_same_as_key_set(winner_same_as_raw)
    if not winner_strong_keys:
        return []
    merged_ids: list[UUID] = []
    now = timezone.now()
    winner_identity_keys = set(
        AuthorIdentity.objects.filter(author=winner)
        .exclude(profile_url_hash="")
        .values_list("domain", "profile_url_hash")
    )
    winner_article_hashes = set(
        AuthorArticle.objects.filter(author=winner).values_list("url_hash", flat=True)
    )
    duplicates = (
        AuthorProfile.objects.filter(normalized_name=winner.normalized_name)
        .exclude(id=winner.id)
        .order_by("created_at")
    )
    for candidate in duplicates:
        if not _identity_overlap_with_winner(candidate, winner_same_as_raw, winner_strong_keys):
            continue
        clash_identity_ids: list[UUID] = []
        move_identity_ids: list[UUID] = []
        for identity_id, dom, url_hash in AuthorIdentity.objects.filter(author=candidate).values_list(
            "id", "domain", "profile_url_hash"
        ):
            key = (dom, url_hash)
            if url_hash and key in winner_identity_keys:
                clash_identity_ids.append(identity_id)
            else:
                if url_hash:
                    winner_identity_keys.add(key)
                move_identity_ids.append(identity_id)
        if clash_identity_ids:
            AuthorIdentity.objects.filter(id__in=clash_identity_ids).delete()
        if move_identity_ids:
            AuthorIdentity.objects.filter(id__in=move_identity_ids).update(
                author=winner, updated_at=now
            )

        dup_article_ids: list[UUID] = []
        move_article_ids: list[UUID] = []
        for article_id, url_hash in AuthorArticle.objects.filter(author=candidate).values_list(
            "id", "url_hash"
        ):
            if url_hash in winner_article_hashes:
                dup_article_ids.append(article_id)
            else:
                winner_article_hashes.add(url_hash)
                move_article_ids.append(article_id)
        if dup_article_ids:
            AuthorArticle.objects.filter(id__in=dup_article_ids).delete()
        if move_article_ids:
            AuthorArticle.objects.filter(id__in=move_article_ids).update(author=winner)

        AuthorEnrichmentJob.objects.filter(author=candidate).update(author=winner)
        merged_ids.append(candidate.id)
        candidate.delete()
    if merged_ids:
        total_count = AuthorArticle.objects.filter(author=winner).count()
        if winner.article_count != total_count:
            winner.article_count = total_count
            winner.save(update_fields=["article_count", "updated_at"])
    return merged_ids


def lookup_author_profile(
    *,
    author_id: UUID | str | None = None,
    author_name: str = "",
    domain: str = "",
    profile_url: str = "",
    profile_slug: str = "",
    same_as_urls: Iterable[str] | None = None,
) -> AuthorProfile | None:
    """Read-only Author Registry V2 lookup with strict cross-author isolation.

    Lookup priority:
      (a) author_id UUID
      (b) AuthorIdentity (domain + profile_url_hash / profile_slug)
      (c) same_as_urls overlap
      (d) (normalized_name, primary_domain) exact match (or AuthorIdentity on domain + normalized_name)

    STRICT ISOLATION INVARIANTS:
      - NEVER fall back to bare domain lookup for multi-author publications.
      - NEVER return a profile whose normalized_name mismatches a non-empty `author_name`.
    """
    norm_name = normalize_author_name(author_name)
    norm_domain = normalize_domain(domain or profile_url)
    norm_same_as = _dedupe_urls(same_as_urls)

    # (a) Direct canonical author_id UUID lookup
    parsed_id = parse_uuid(author_id)
    if parsed_id is not None:
        matched = AuthorProfile.objects.filter(id=parsed_id).first()
        if matched is not None:
            if norm_name and matched.normalized_name != norm_name:
                return None
            return matched

    # (b) AuthorIdentity (domain + profile_url_hash / profile_slug)
    identity_match = _find_by_author_identity(
        domain=norm_domain,
        profile_url=profile_url,
        profile_slug=profile_slug,
        normalized_name=norm_name,
    )
    if identity_match is not None:
        return identity_match

    # (c) Strong same_as_urls overlap (with name compatibility & conflict checks)
    same_as_match = _find_by_same_as_urls(norm_same_as, author_name=author_name)
    if same_as_match is not None:
        return same_as_match

    # (d) Exact (normalized_name, primary_domain) or AuthorIdentity(domain, normalized_name)
    if norm_name and norm_domain:
        direct = (
            AuthorProfile.objects.filter(
                normalized_name=norm_name,
                primary_domain=norm_domain,
            )
            .order_by("created_at")
            .first()
        )
        if direct is not None:
            return direct

        via_identity = (
            AuthorIdentity.objects.select_related("author")
            .filter(domain=norm_domain, author__normalized_name=norm_name)
            .order_by("created_at")
            .first()
        )
        if via_identity is not None:
            return via_identity.author

        # Strict isolation: when BOTH author_name and domain are supplied, NEVER guess a
        # different author on this domain or an unrelated domain's namesake!
        return None

    # Name-only lookup (no domain supplied): only when unambiguous and non-conflicting
    if norm_name and not norm_domain:
        matches = list(AuthorProfile.objects.filter(normalized_name=norm_name)[:2])
        if len(matches) == 1 and not matches[0].identity_conflict:
            return matches[0]
        return None

    # Bare domain lookup (NO author_name supplied): strictly forbidden for multi-author domains!
    if norm_domain and not norm_name:
        if is_domain_multi_author(norm_domain):
            return None
        matches = list(AuthorProfile.objects.filter(primary_domain=norm_domain)[:2])
        if len(matches) == 1 and is_author_personal_site(matches[0], norm_domain):
            return matches[0]
        return None

    return None


def _apply_author_updates(
    author: AuthorProfile,
    *,
    display_name: str,
    primary_domain: str,
    personal_website: str,
    same_as_urls: list[str],
    social_handles: dict[str, str] | None,
    bio: str,
    avatar_source_url: str,
    avatar_r2_key: str,
    avatar_source: str,
    avatar_license: str,
    avatar_attribution: str,
    avatar_cache_allowed: bool | None,
    feed_url: str,
    verified_at: datetime | None,
    enrichment_layer: str = "",
    enrichment_status: str = "",
    last_enriched_at: datetime | None = None,
    article_count: int | None = None,
    fetched_page_urls: Iterable[str] | None = None,
    next_archive_urls: Iterable[str] | None = None,
    mark_conflict: bool | None = None,
) -> AuthorProfile:
    changed = False

    if display_name and not author.display_name:
        author.display_name = display_name
        changed = True
    if primary_domain and not author.primary_domain:
        author.primary_domain = primary_domain
        changed = True
    if personal_website and not author.personal_website:
        author.personal_website = personal_website
        changed = True
    if bio and not author.bio:
        author.bio = bio
        changed = True

    merged_same_as = _merge_url_lists(author.same_as_urls, same_as_urls)
    if merged_same_as != (author.same_as_urls or []):
        author.same_as_urls = merged_same_as
        changed = True

    merged_handles = _merge_social_handles(author.social_handles, social_handles)
    if merged_handles != (author.social_handles or {}):
        author.social_handles = merged_handles
        changed = True

    for field_name, incoming_value in (
        ("avatar_source_url", avatar_source_url),
        ("avatar_r2_key", avatar_r2_key),
        ("avatar_source", avatar_source),
        ("avatar_license", avatar_license),
        ("avatar_attribution", avatar_attribution),
        ("feed_url", feed_url),
        ("enrichment_layer", enrichment_layer),
        ("enrichment_status", enrichment_status),
    ):
        if incoming_value and getattr(author, field_name) != incoming_value:
            setattr(author, field_name, incoming_value)
            changed = True

    if avatar_cache_allowed is not None and author.avatar_cache_allowed != avatar_cache_allowed:
        author.avatar_cache_allowed = avatar_cache_allowed
        changed = True

    if verified_at is not None and author.verified_at != verified_at:
        author.verified_at = verified_at
        changed = True

    if last_enriched_at is not None and author.last_enriched_at != last_enriched_at:
        author.last_enriched_at = last_enriched_at
        changed = True

    if article_count is not None and article_count >= 0 and author.article_count != article_count:
        author.article_count = article_count
        changed = True

    if fetched_page_urls is not None or next_archive_urls is not None:
        merged_fetched, merged_next = merge_pagination_ledgers(
            existing_fetched=author.fetched_page_urls,
            incoming_fetched=fetched_page_urls,
            existing_next=author.next_archive_urls,
            incoming_next=next_archive_urls,
        )
        if merged_fetched != (author.fetched_page_urls or []):
            author.fetched_page_urls = merged_fetched
            changed = True
        if merged_next != (author.next_archive_urls or []):
            author.next_archive_urls = merged_next
            changed = True

    if mark_conflict is True and not author.identity_conflict:
        author.identity_conflict = True
        changed = True

    if changed:
        author.save()
    return author


class AuthorIdentityConflict(ValueError):
    """The snapshot does not establish an unambiguous personal identity."""


@transaction.atomic
def upsert_author_identity(
    *,
    author: AuthorProfile,
    domain: str,
    profile_url: str = "",
    profile_slug: str = "",
    platform: str = "web",
    rsshub_route: str = "",
    feed_url: str = "",
    verified_at: datetime | None = None,
    authoritative_snapshot: bool = False,
) -> tuple[AuthorIdentity, bool]:
    """Create or update an AuthorIdentity row with unique (domain, profile_url_hash) safety."""
    norm_domain = normalize_domain(domain or profile_url)[:255]
    if not norm_domain:
        raise ValueError("domain or profile_url with valid host is required")

    norm_profile_url = normalize_identity_url(profile_url)
    url_hash = hash_identity_url(norm_profile_url)
    norm_slug = normalize_profile_slug(profile_slug)[:255]
    clean_platform = (platform or "web").strip().lower()[:32] or "web"
    clean_route = (rsshub_route or "").strip()[:512]
    clean_feed = (feed_url or "").strip()

    existing: AuthorIdentity | None = None
    if url_hash:
        existing = AuthorIdentity.objects.filter(
            domain=norm_domain,
            profile_url_hash=url_hash,
        ).first()
        if existing is not None and existing.author_id != author.id:
            raise AuthorIdentityConflict(
                f"AuthorIdentity conflict: profile URL on {norm_domain} already belongs to author {existing.author_id}"
            )
    if existing is None and norm_slug:
        existing = AuthorIdentity.objects.filter(
            author=author,
            domain=norm_domain,
            profile_slug=norm_slug,
        ).first()
    if existing is None and not url_hash and not norm_slug:
        candidates = AuthorIdentity.objects.filter(author=author, domain=norm_domain, platform=clean_platform)
        if authoritative_snapshot:
            # A site-wide feed is a channel. Never borrow another profile URL
            # or slug when this snapshot provides neither.
            candidates = candidates.filter(profile_url_hash="", profile_slug="")
        existing = candidates.first()

    if existing is None:
        fields = {
            "author": author,
            "platform": clean_platform,
            "profile_slug": norm_slug,
            "profile_url": norm_profile_url,
            "rsshub_route": clean_route,
            "feed_url": clean_feed,
            "verified_at": verified_at,
        }
        if url_hash:
            # Another writer may have first claimed this profile between
            # lookup and INSERT. Let the partial unique index arbitrate.
            existing, created = AuthorIdentity.objects.get_or_create(
                domain=norm_domain, profile_url_hash=url_hash, defaults=fields,
            )
            if existing.author_id != author.pk:
                raise AuthorIdentityConflict
        else:
            existing = AuthorIdentity.objects.create(domain=norm_domain, **fields)
            created = True
        if created:
            _sync_publisher_multi_author_signal(norm_domain)
            return existing, True

    if url_hash and existing.profile_url_hash != url_hash:
        owner_row = (
            AuthorIdentity.objects.filter(domain=norm_domain, profile_url_hash=url_hash)
            .exclude(pk=existing.pk)
            .first()
        )
        if owner_row is not None:
            if owner_row.author_id != author.id:
                raise AuthorIdentityConflict(
                    f"AuthorIdentity conflict: profile URL on {norm_domain} already belongs to author {owner_row.author_id}"
                )
            existing = owner_row

    changed = False
    for field_name, incoming_val in (
        ("platform", clean_platform),
        ("profile_slug", norm_slug),
        ("profile_url", norm_profile_url),
        ("profile_url_hash", url_hash),
        ("rsshub_route", clean_route),
        ("feed_url", clean_feed),
    ):
        if (incoming_val or (authoritative_snapshot and field_name in {"feed_url", "rsshub_route"})) and getattr(existing, field_name) != incoming_val:
            setattr(existing, field_name, incoming_val)
            changed = True
    if verified_at is not None and existing.verified_at != verified_at:
        existing.verified_at = verified_at
        changed = True
    if changed:
        existing.save()
    _sync_publisher_multi_author_signal(norm_domain)
    return existing, False


def _author_bibliography_evidence_url(
    author: AuthorProfile,
    entry: dict[str, Any] | None = None,
    *,
    identities: Iterable[AuthorIdentity] | None = None,
) -> str:
    """Best stable evidence URL for the already-approved acquisition channel of one work."""
    explicit = str((entry or {}).get("evidence_url") or "").strip()
    if explicit:
        return explicit

    source_domain = str((entry or {}).get("source_domain") or "").strip().lower()
    identity_rows = list(identities) if identities is not None else list(author.identities.all())
    if source_domain:
        matching = [identity for identity in identity_rows if identity.domain == source_domain]
        for identity in matching:
            if identity.feed_url:
                return identity.feed_url
        for identity in matching:
            if identity.profile_url:
                return identity.profile_url

    if author.feed_url:
        return author.feed_url
    identity = next((row for row in identity_rows if row.feed_url), None) or next(
        (row for row in identity_rows if row.profile_url), None
    )
    if identity is not None:
        return identity.feed_url or identity.profile_url
    if author.personal_website:
        return author.personal_website
    if author.primary_domain:
        return f"https://{author.primary_domain}/"
    return f"urn:readerpod:author:{author.id}:bibliography"


def _author_bibliography_source_key(evidence_url: str) -> str:
    """Stable logical channel key for one shared author/media acquisition entrance.

    `DiscoverySource.feed_url` is unique and non-null, so reusing the real feed URL here would
    collide with — or silently masquerade as — an existing daily curated source. The real feed,
    archive, or profile URL is preserved in `ArticleDiscoveryEvidence.evidence_url`; this URN is
    only a deterministic provenance-channel key shared by coauthors using the same entrance.
    """
    if evidence_url.startswith(("http://", "https://")):
        try:
            key_input = canonicalize_url(evidence_url)[0]
        except ValueError:
            key_input = evidence_url
    else:
        key_input = evidence_url
    digest = hashlib.sha256(key_input.encode("utf-8")).hexdigest()[:32]
    return f"urn:readerpod:author-bibliography:{digest}"


_BIBLIOGRAPHY_BATCH_SIZE = 250


def editorial_candidates():
    # The service imports registry helpers for ordinary Discover reads.
    from apps.discovery.service import _public_discover_inventory_qs

    manual = ArticleDecision.objects.filter(catalog_item_id=OuterRef("pk"), manually_overridden=True)
    return _public_discover_inventory_qs().select_related(None).filter(~Exists(manual))


@transaction.atomic
def refresh_editorial_facets(ids: list[UUID]) -> dict[str, int]:
    # Re-read the latest metadata under lock in the same order as author
    # ingestion. Only lock the catalog, never the nullable source join.
    rows = (
        editorial_candidates()
        .filter(pk__in=ids)
        .only("title", "summary", "ranking_features")
        .order_by("url_hash")
        .select_for_update(of=("self",))
    )
    changed = []
    with_subtopics = with_entities = 0
    for row in rows:
        features = row.ranking_features or {}
        previous = features.get("editorial_facets")
        if previous and (
            not isinstance(previous, dict)
            or previous.get("manual")
            or previous.get("manually_overridden")
            or previous.get("source") == "manual"
            or previous.get("version") == "manual"
        ):
            continue
        facets = build_facets(row.title, row.summary)
        with_subtopics += bool(facets["subtopics"])
        with_entities += bool(facets["entities"])
        if previous != facets:
            row.ranking_features = {**features, "editorial_facets": facets}
            changed.append(row)
    CatalogItem.objects.bulk_update(changed, ["ranking_features"], batch_size=_BIBLIOGRAPHY_BATCH_SIZE)
    return {
        "scanned": len(ids), "updated": len(changed),
        "with_subtopics": with_subtopics, "with_entities": with_entities,
    }


def _bibliography_sources(author: AuthorProfile, entries: list[dict[str, Any]]) -> dict[str, DiscoverySource]:
    """Keep independent provenance channels, even when many feeds share a publisher."""
    identities = list(author.identities.all())
    pending = {}
    for entry in entries:
        url = _author_bibliography_evidence_url(author, entry, identities=identities)
        entry["evidence_url"] = url
        key = _author_bibliography_source_key(url)
        entry["source_key"] = key
        if key in pending:
            continue
        domain = normalize_domain(url) or author.primary_domain or "authors.local"
        pending[key] = DiscoverySource(
            feed_url=key,
            name=f"Author bibliography: {domain}"[:255],
            site_domain=domain,
            discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
            daily_candidate_budget=1,
        )
    DiscoverySource.objects.bulk_create(
        [pending[key] for key in sorted(pending)], ignore_conflicts=True, batch_size=_BIBLIOGRAPHY_BATCH_SIZE
    )
    return DiscoverySource.objects.only("pk", "feed_url", "is_active", "is_withdrawn").in_bulk(
        pending, field_name="feed_url"
    )


def _catalog_content_kind_for_author_work(content_kind: str) -> str | None:
    if content_kind == "book":
        return None
    if content_kind == "podcast":
        return CatalogItem.ContentKind.PODCAST_EPISODE
    if content_kind == "x_article":
        return CatalogItem.ContentKind.X_ARTICLE
    if content_kind == "video":
        return CatalogItem.ContentKind.VIDEO
    return CatalogItem.ContentKind.ARTICLE


def _bulk_catalog_entries(
    author: AuthorProfile, entries: list[dict[str, Any]], *, append_only: bool = False,
) -> tuple[dict[str, CatalogItem], dict[str, CanonicalArticle]]:
    """Acquire shared rows in a stable order before merging coauthor bylines.

    Ignore uniqueness conflicts only on insert, then reload the actual winning
    rows under lock. Generated UUIDs on ignored inserts are never used as FKs.
    """
    sources = _bibliography_sources(author, entries)
    by_hash = {entry["url_hash"]: entry for entry in entries}
    hashes = sorted(by_hash)
    catalog_rows = (
        CatalogItem.objects.select_for_update().order_by("url_hash")
        .only("url_hash", "article_id", "source_id", "authors", "summary", "cover_image_url",
              "published_at", "audio_enclosure_url", "rights_state", "reading_time_minutes")
    )
    public_rows = (
        CanonicalArticle.objects.filter(visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        .select_for_update().order_by("url_hash")
        .only("url_hash", "visibility_zone", "access_state", "authors")
    )
    # In append-only mode never merge a concurrent publisher insert. A uniqueness
    # conflict rolls back the batch so the caller can recheck the winning rows.
    items = {} if append_only else {row.url_hash: row for row in catalog_rows.filter(url_hash__in=hashes)}
    articles = {} if append_only else {row.url_hash: row for row in public_rows.filter(url_hash__in=hashes)}
    missing_articles = []
    for key in hashes:
        entry = by_hash[key]
        if key in articles or entry["content_kind"] == "book":
            continue
        missing_articles.append(CanonicalArticle(
            url_hash=key,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            source_type=detect_source_type(entry["canonical_url"]),
            canonical_url=entry["canonical_url"],
            source_domain=entry["source_domain"],
            title=entry["title"],
            authors=[author.display_name],
            published_at=entry["published_at"],
            detected_language=entry["detected_language"],
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        ))
    if missing_articles:
        CanonicalArticle.objects.bulk_create(missing_articles, ignore_conflicts=not append_only, batch_size=_BIBLIOGRAPHY_BATCH_SIZE)
        created = public_rows.filter(url_hash__in=[row.url_hash for row in missing_articles])
        articles.update((row.url_hash, row) for row in created)

    byline = {"name": author.display_name, "slug": author_slug(author.display_name)}
    eligible = []
    missing_items = []
    for key in hashes:
        entry = by_hash[key]
        kind = _catalog_content_kind_for_author_work(entry["content_kind"])
        if kind is None:
            continue
        article = articles[key]
        if article.access_state not in {
            CanonicalArticle.AccessState.PUBLIC_FULL,
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.METADATA_ONLY,
        }:
            continue
        eligible.append(key)
        if key in items:
            continue
        item = CatalogItem(
            url_hash=key, article=article, source=sources[entry["source_key"]],
            canonical_url=entry["canonical_url"], title=entry["title"], summary=entry["summary"][:320],
            cover_image_url=entry["cover_image_url"] or None, authors=[byline],
            source_name=entry["source_name"] or entry["source_domain"], source_domain=entry["source_domain"],
            detected_language=entry["detected_language"], reading_time_minutes=entry["reading_time_minutes"],
            published_at=entry["published_at"], content_kind=kind,
            rights_state=CatalogItem.RightsState.METADATA_ONLY,
            rights_basis="author_feed_or_archive_metadata_only", content_hash=key,
            audio_enclosure_url=entry["audio_url"] if len(entry["audio_url"]) <= 1000 else "",
        )
        # bulk_create/update bypass CatalogItem.save's Zone A checks.
        item.clean()
        if item.source.is_active and not item.source.is_withdrawn:
            item.ranking_features = {"editorial_facets": build_facets(item.title, item.summary)}
        if append_only:
            # Full snapshots also use native_rss. Only a separately admitted
            # arrival owns its own lifetime, scoped to the accepting author.
            item.ranking_features["author_rss_owner"] = str(author.pk)
        missing_items.append(item)
    if missing_items:
        CatalogItem.objects.bulk_create(missing_items, ignore_conflicts=not append_only, batch_size=_BIBLIOGRAPHY_BATCH_SIZE)
        created = catalog_rows.filter(url_hash__in=[row.url_hash for row in missing_items])
        items.update((row.url_hash, row) for row in created)

    now = timezone.now()
    changed_items = []
    changed_articles = []
    revised_summaries = []
    evidence = []
    name = author.display_name.strip()
    for key in eligible:
        entry, item, article = by_hash[key], items[key], articles[key]
        if item.article_id != article.pk:
            raise ValueError("Catalog entry does not match the public canonical article")
        source = sources[entry["source_key"]]
        changed = False
        for field, value in (
            ("source_id", source.pk),
            ("summary", entry["summary"][:320]),
            ("cover_image_url", entry["cover_image_url"]),
            ("published_at", entry["published_at"]),
            ("reading_time_minutes", entry["reading_time_minutes"]),
            ("audio_enclosure_url", entry["audio_url"] if len(entry["audio_url"]) <= 1000 else ""),
        ):
            if value and not getattr(item, field):
                setattr(item, field, value)
                if field == "summary":
                    revised_summaries.append(item.pk)
                changed = True
        if name and not _author_name_matches(item.authors, name):
            item.authors = [*(item.authors or []), {"name": name, "slug": author_slug(name)}]
            changed = True
        if changed:
            item.article = article
            item.clean()
            item.updated_at = now
            changed_items.append(item)
        if name and not _author_name_matches(article.authors, name):
            article.authors = [*(article.authors or []), name]
            article.updated_at = now
            changed_articles.append(article)
        evidence.append(ArticleDiscoveryEvidence(
            catalog_item=item, source=source, daily_run_date=now.strftime("%Y-%m-%d"),
            evidence_url=entry["evidence_url"],
        ))
    CatalogItem.objects.bulk_update(
        changed_items, ["authors", "source", "summary", "cover_image_url", "published_at",
                        "audio_enclosure_url", "reading_time_minutes", "updated_at"], batch_size=_BIBLIOGRAPHY_BATCH_SIZE,
    )
    CanonicalArticle.objects.bulk_update(
        changed_articles, ["authors", "updated_at"], batch_size=_BIBLIOGRAPHY_BATCH_SIZE,
    )
    if revised_summaries:
        refresh_editorial_facets(revised_summaries)
    ArticleDiscoveryEvidence.objects.bulk_create(evidence, ignore_conflicts=True, batch_size=_BIBLIOGRAPHY_BATCH_SIZE)
    return items, articles


def _remove_author_attribution(item: CatalogItem, article: CanonicalArticle, display_name: str) -> bool:
    """Drop one author's attribution, returning True when no authors remain on the item."""
    clean_name = display_name.strip().casefold()
    remaining_item_authors = [
        entry
        for entry in item.authors or []
        if str(entry.get("name", "") if isinstance(entry, dict) else entry).strip().casefold() != clean_name
    ]
    remaining_article_authors = [
        entry for entry in article.authors or [] if str(entry).strip().casefold() != clean_name
    ]
    if len(remaining_item_authors) != len(item.authors or []):
        item.authors = remaining_item_authors
        item.save(update_fields=["authors", "updated_at"])
    if len(remaining_article_authors) != len(article.authors or []):
        article.authors = remaining_article_authors
        article.save(update_fields=["authors", "updated_at"])
    return not remaining_item_authors


def _heal_stale_author_bibliography_catalog_items(author: AuthorProfile, catalog_item_ids: list[Any]) -> None:
    """Remove catalog pollution superseded by an authoritative author bibliography snapshot.

    Rows created solely by the author-bibliography backfill channel are reproducible metadata-only
    projections of the author registry, not independent editorial evidence. When a healed snapshot
    drops them (for example date-archive index pages or wrong-author noise), the long-term catalog
    copy must be deleted or de-attributed as well — otherwise the catalog permanently contradicts
    the registry it mirrors. Independently corroborated rows and full-content rows retain their
    bylines. For bibliography-only projections, remove only the stale author's attribution and
    preserve the row when any coauthor remains.
    """
    if not catalog_item_ids:
        return
    items = (
        CatalogItem.objects.filter(pk__in=catalog_item_ids)
        .select_related("article")
        .prefetch_related("discovery_evidence__source")
    )
    for item in items:
        if item.rights_state != CatalogItem.RightsState.METADATA_ONLY:
            continue
        evidence_rows = list(item.discovery_evidence.all())
        externally_corroborated = any(
            row.curator_id is not None
            or row.source is None
            or row.source.discovery_method != AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
            for row in evidence_rows
        )
        if not evidence_rows:
            externally_corroborated = True
        article = item.article
        if externally_corroborated:
            # Independently sourced entries keep their byline and row: the stale-snapshot
            # prune must not strip attribution from evidence it does not own.
            continue
        attribution_empty = _remove_author_attribution(item, article, author.display_name)
        if not attribution_empty:
            continue
        article_id = article.pk
        item.delete()
        if not CatalogItem.objects.filter(article_id=article_id).exists():
            # Never delete an article a reader has saved: LibraryItem cascades on article
            # deletion, which would silently destroy library saves.
            if not LibraryItem.objects.filter(article_id=article_id).exists():
                CanonicalArticle.objects.filter(pk=article_id).delete()


def _author_name_matches(entries: Iterable[Any], display_name: str) -> bool:
    clean_name = display_name.strip().casefold()
    return any(
        str(entry.get("name", "") if isinstance(entry, dict) else entry).strip().casefold() == clean_name
        for entry in entries or []
    )


def substack_identity_domains(identities: Iterable[tuple[str, str]]) -> set[str]:
    """Source and native feed hosts can differ for custom publications."""
    domains: set[str] = set()
    for domain, feed in identities:
        norm = normalize_domain(domain)
        if norm:
            domains.add(norm)
        if feed and "/feed" in feed:
            try:
                parsed = urlsplit(feed)
            except ValueError:
                parsed = None
            if parsed is not None and parsed.path.rstrip("/") == "/feed":
                feed_domain = normalize_domain(feed)
                if feed_domain:
                    domains.add(feed_domain)
    return domains


def _substack_domains(author: AuthorProfile) -> set[str]:
    identities = author.identities.filter(platform="substack").values_list("domain", "feed_url")
    return substack_archive_domains(author.next_archive_urls or []) | substack_identity_domains(identities)


def _reconcile_author_article_snapshot(author: AuthorProfile, seen_hashes: set[str]) -> None:
    """Delete rows absent from an authoritative snapshot and heal their catalog projections."""
    # A rolling Substack feed cannot disprove an older work. Apply the same
    # source boundary to the catalog sweep, including custom publications.
    domains = _substack_domains(author)
    rolling_sources = (
        Q(source_domain="substack.com")
        | Q(source_domain__endswith=".substack.com")
        | Q(source_domain__in=domains | {f"www.{domain}" for domain in domains})
    )
    snapshot_rows = AuthorArticle.objects.filter(author=author).exclude(rolling_sources)
    if seen_hashes:
        snapshot_rows = snapshot_rows.exclude(url_hash__in=seen_hashes)
    stale_rows = list(snapshot_rows.values("catalog_item_id", "source_domain"))
    stale_catalog_item_ids = [row["catalog_item_id"] for row in stale_rows if row["catalog_item_id"]]
    stale_domains = {row["source_domain"] for row in stale_rows if row["source_domain"]}
    snapshot_rows.delete()
    _heal_stale_author_bibliography_catalog_items(author, stale_catalog_item_ids)

    # Orphan sweep: catalog rows orphaned by earlier pre-healing reconciles no longer have any
    # AuthorArticle link, but they remain metadata-only projections attributed to this author on
    # domains the authoritative snapshot covers. Anything the snapshot no longer contains on those
    # domains is superseded noise and must lose this author's attribution or be deleted.
    snapshot_domains = set(stale_domains)
    if seen_hashes:
        snapshot_domains.update(
            AuthorArticle.objects.filter(author=author).values_list("source_domain", flat=True).distinct()
        )
    if not snapshot_domains:
        return
    candidates = (
        CatalogItem.objects.filter(
            rights_state=CatalogItem.RightsState.METADATA_ONLY,
            source_domain__in=snapshot_domains,
            discovery_evidence__source__discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
        )
        .exclude(rolling_sources)
        .exclude(url_hash__in=seen_hashes)
        .distinct()
        .values_list("pk", "authors")
    )
    orphan_ids = [pk for pk, names in candidates if _author_name_matches(names, author.display_name)]
    _heal_stale_author_bibliography_catalog_items(author, orphan_ids)


@transaction.atomic
def upsert_author_articles(
    author: AuthorProfile,
    articles: Iterable[dict[str, Any]],
    *,
    acquisition_layer: str = "rsshub",
    max_articles: int = MAX_PERSISTED_AUTHOR_ARTICLES,
    reconcile_snapshot: bool = False,
    append_only: bool = False,
    snapshot_at: datetime | None = None,
) -> list[AuthorArticle]:
    """Deduplicate, SSRF-validate, and persist AuthorArticle rows for an author.

    Updates `author.article_count` from the canonical DB count and automatically links
    matching Zone A `CatalogItem` / `CanonicalArticle` records by `url_hash` when present.
    Rolling feeds can request append_only to omit existing public works entirely.
    """
    if append_only and reconcile_snapshot:
        raise ValueError("An append-only feed cannot be an authoritative snapshot.")
    normalized_entries: list[dict[str, Any]] = []
    seen_hashes: set[str] = set()

    for raw in articles or ():
        if len(normalized_entries) >= max_articles:
            break
        raw_url = str(raw.get("canonical_url") or raw.get("url") or "").strip()
        title = str(raw.get("title") or "").strip()
        if not raw_url or not title:
            continue
        try:
            safe_url = assert_safe_public_url(raw_url)
            canonical_url, url_hash = canonicalize_url(safe_url)
        except UnsafeURLError:
            continue
        if url_hash in seen_hashes:
            continue
        seen_hashes.add(url_hash)

        # source_domain ALWAYS reflects the article's OWN domain from canonical_url
        source_domain = (normalize_domain(canonical_url) or normalize_domain(raw.get("source_domain")))[:255]
        source_name = str(raw.get("source_name") or "").strip()[:255]
        summary = str(raw.get("summary") or "").strip()[:1000]
        cover_image_url = str(raw.get("cover_image_url") or "").strip()
        if cover_image_url and not cover_image_url.startswith(("http://", "https://")):
            cover_image_url = ""
        audio_url = str(raw.get("audio_url") or "").strip()
        if audio_url and not audio_url.startswith(("http://", "https://")):
            audio_url = ""
        evidence_url = ""
        raw_evidence_url = str(raw.get("evidence_url") or raw.get("acquisition_url") or "").strip()
        if raw_evidence_url.startswith(("http://", "https://")):
            try:
                evidence_url = canonicalize_url(assert_safe_public_url(raw_evidence_url))[0]
            except (UnsafeURLError, ValueError):
                evidence_url = ""
        content_kind = normalize_content_kind(
            raw.get("content_kind"),
            url=canonical_url,
            audio_url=audio_url,
        )
        published_at = _parse_optional_datetime(raw.get("published_at"))
        raw_rt = raw.get("reading_time_minutes")
        reading_time_minutes = raw_rt if type(raw_rt) is int and raw_rt > 0 else 0
        detected_language = str(raw.get("detected_language") or raw.get("language") or "und").strip()[:16] or "und"
        layer = str(raw.get("acquisition_layer") or acquisition_layer or "rsshub").strip()[:32]

        normalized_entries.append(
            {
                "canonical_url": canonical_url,
                "url_hash": url_hash,
                "title": title[:500],
                "summary": summary,
                "source_domain": source_domain,
                "source_name": source_name,
                "content_kind": content_kind,
                "audio_url": audio_url,
                "evidence_url": evidence_url,
                "cover_image_url": cover_image_url,
                "published_at": published_at,
                "reading_time_minutes": reading_time_minutes,
                "detected_language": detected_language,
                "acquisition_layer": layer,
            }
        )

    # Serialize whole-author snapshots, including the empty snapshot case.
    author.article_count = AuthorProfile.objects.select_for_update(no_key=True).values_list(
        "article_count", flat=True
    ).get(pk=author.pk)
    retained: set[str] = set()
    if reconcile_snapshot:
        # The snapshot and the daily feed share a catalog. Never overwrite
        # delivery provenance or let either stale-row sweep delete an arrival.
        independent = Q(acquisition_layer=SUBSTACK_RSS_LAYER) | Q(
            catalog_item__ranking_features__author_rss_owner=str(author.pk)
        )
        if snapshot_at is not None and timezone.is_aware(snapshot_at):
            # Legacy arrivals predate the ownership marker. A snapshot made
            # before their admission cannot disprove them.
            independent |= Q(acquisition_layer="native_rss", created_at__gt=snapshot_at)
        retained = set(
            AuthorArticle.objects.filter(independent, author=author).values_list("url_hash", flat=True)
        )
        if retained:
            normalized_entries = [entry for entry in normalized_entries if entry["url_hash"] not in retained]
            seen_hashes.difference_update(retained)
    if append_only and seen_hashes:
        # Public RSS intake must not inspect private library saves or refresh any
        # pre-existing metadata, bylines, editorial decisions or evidence rows.
        prior = AuthorArticle.objects.filter(url_hash__in=seen_hashes).values_list("url_hash", flat=True).union(
            CatalogItem.objects.filter(url_hash__in=seen_hashes).values_list("url_hash", flat=True),
            CanonicalArticle.objects.filter(
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, url_hash__in=seen_hashes
            ).values_list("url_hash", flat=True),
        )
        seen_hashes.difference_update(prior)
        normalized_entries = [entry for entry in normalized_entries if entry["url_hash"] in seen_hashes]
    if not normalized_entries:
        if reconcile_snapshot:
            _reconcile_author_article_snapshot(author, seen_hashes | retained)
            total_count = AuthorArticle.objects.filter(author=author).count()
            if author.article_count != total_count:
                author.article_count = total_count
                author.save(update_fields=["article_count", "updated_at"])
        return []

    catalog_by_hash, canonical_by_hash = _bulk_catalog_entries(author, normalized_entries, append_only=append_only)
    existing = {} if append_only else {
        row.url_hash: row for row in AuthorArticle.objects.select_for_update()
        .filter(author=author, url_hash__in=seen_hashes).order_by("url_hash")
    }
    # Optional empty fields are absent updates. Group by update mask so even
    # a concurrent insert cannot have its richer metadata erased by a replay.
    groups: dict[tuple[str, ...], list[AuthorArticle]] = {}
    for entry in sorted(normalized_entries, key=lambda row: row["url_hash"]):
        key = entry["url_hash"]
        defaults = {field: entry[field] for field in (
            "canonical_url", "title", "source_domain", "content_kind", "reading_time_minutes", "acquisition_layer",
        )}
        for field in ("source_name", "audio_url", "summary", "cover_image_url", "published_at"):
            if entry[field]:
                defaults[field] = entry[field]
        if key in catalog_by_hash:
            defaults["catalog_item_id"] = catalog_by_hash[key].pk
        if key in canonical_by_hash:
            defaults["canonical_article_id"] = canonical_by_hash[key].pk
        prior = existing.get(key)
        # A missing duration is zero on insert, not an update to an existing duration.
        update_fields = tuple(k for k in defaults if k != "reading_time_minutes" or defaults[k])
        if prior and all(getattr(prior, field) == defaults[field] for field in update_fields):
            continue
        groups.setdefault(update_fields, []).append(AuthorArticle(author=author, url_hash=key, **defaults))
    for fields, rows in groups.items():
        AuthorArticle.objects.bulk_create(
            rows, batch_size=_BIBLIOGRAPHY_BATCH_SIZE, update_conflicts=not append_only,
            unique_fields=["author", "url_hash"], update_fields=[*fields, "updated_at"],
        )
    if groups:
        existing = {row.url_hash: row for row in AuthorArticle.objects.filter(author=author, url_hash__in=seen_hashes)}
    persisted = [existing[entry["url_hash"]] for entry in normalized_entries]

    if reconcile_snapshot:
        # Edge/backend enrichment sends an authoritative bibliography snapshot, not a
        # pagination slice. Rows absent from that snapshot are stale healed noise and must not
        # survive forever in PostgreSQL. Incremental callers leave reconcile_snapshot=False.
        _reconcile_author_article_snapshot(author, seen_hashes | retained)

    total_count = AuthorArticle.objects.filter(author=author).count()
    if author.article_count != total_count:
        author.article_count = total_count
        author.save(update_fields=["article_count", "updated_at"])

    return persisted


def _candidate_conflicts_with_incoming(
    *,
    candidate: AuthorProfile,
    norm_domain: str,
    personal_website: str,
    profile_slug: str,
    norm_same_as: list[str],
) -> bool:
    """True when incoming evidence actively contradicts `candidate` (never merge)."""
    if _strong_identity_conflict(norm_same_as, candidate.same_as_urls or []):
        return True
    incoming_personal = _canonical_same_as_match_key(personal_website)
    existing_personal = _canonical_same_as_match_key(candidate.personal_website)
    if incoming_personal and existing_personal and incoming_personal != existing_personal:
        return True
    incoming_slug = normalize_profile_slug(profile_slug)
    if incoming_slug and norm_domain:
        existing_slugs = set(
            AuthorIdentity.objects.filter(author=candidate, domain=norm_domain)
            .exclude(profile_slug="")
            .values_list("profile_slug", flat=True)
        )
        if existing_slugs and incoming_slug not in existing_slugs:
            return True
    return False


def _multi_author_merge_allowed(
    *,
    candidate: AuthorProfile,
    norm_domain: str,
    personal_website: str,
    profile_slug: str,
    norm_same_as: list[str],
) -> bool:
    """Person-level merge gate for multi-author hosts.

    Same name + same multi-author host is never proof of same person. Merging is
    allowed only with person-level verifiable evidence: a matching stable identity
    (profile slug on this domain) or an overlapping strong cross-platform link —
    and never when the two sides carry conflicting personal pages or strong IDs.
    """
    if _candidate_conflicts_with_incoming(
        candidate=candidate,
        norm_domain=norm_domain,
        personal_website=personal_website,
        profile_slug=profile_slug,
        norm_same_as=norm_same_as,
    ):
        return False
    incoming_slug = normalize_profile_slug(profile_slug)
    if incoming_slug and AuthorIdentity.objects.filter(
        author=candidate, domain=norm_domain, profile_slug=incoming_slug
    ).exists():
        return True
    incoming_strong = _strong_same_as_key_set(norm_same_as)
    existing_strong = _strong_same_as_key_set(candidate.same_as_urls or [])
    return bool(incoming_strong and (incoming_strong & existing_strong))


@transaction.atomic
def resolve_or_upsert_author(
    *,
    display_name: str,
    author_id: UUID | str | None = None,
    primary_domain: str = "",
    personal_website: str = "",
    profile_url: str = "",
    profile_slug: str = "",
    platform: str = "web",
    rsshub_route: str = "",
    same_as_urls: Iterable[str] | None = None,
    social_handles: dict[str, str] | None = None,
    bio: str = "",
    avatar_source_url: str = "",
    avatar_r2_key: str = "",
    avatar_source: str = "",
    avatar_license: str = "",
    avatar_attribution: str = "",
    avatar_cache_allowed: bool | None = None,
    feed_url: str = "",
    enrichment_layer: str = "",
    enrichment_status: str = "",
    last_enriched_at: datetime | None = None,
    article_count: int | None = None,
    fetched_page_urls: Iterable[str] | None = None,
    next_archive_urls: Iterable[str] | None = None,
    verified_at: datetime | None = None,
) -> AuthorResolutionResult:
    """Resolve or upsert an AuthorProfile with deterministic Author Registry V2 disambiguation.

    Resolution priority:
      1. ``author_id`` UUID (exact canonical ID)
      2. ``AuthorIdentity`` (domain + profile_url_hash / profile_slug)
      3. Strong ``same_as_urls`` overlap (cross-domain verified identity link, compatible names)
      4. ``(normalized_name, primary_domain)`` match (gated by multi-author & conflict checks)
      5. ``normalized_name`` fallback (only when unambiguous and non-conflicting)

    If two distinct non-empty domains (or conflicting same-domain profiles) share the same
    ``normalized_name`` without overlapping strong ``same_as_urls``, a separate ``AuthorProfile``
    is created and ``identity_conflict`` is flagged on both records and in the returned result.
    """
    clean_display_name = (display_name or "").strip()[:255]
    if not clean_display_name:
        raise ValueError("display_name must not be empty")

    parsed_author_id = parse_uuid(author_id)
    norm_name = normalize_author_name(clean_display_name)[:255]
    norm_domain = normalize_domain(primary_domain or personal_website or profile_url)[:255]
    norm_same_as = _dedupe_urls(same_as_urls)
    clean_handles = _merge_social_handles(None, social_handles)
    init_fetched_urls, init_next_urls = merge_pagination_ledgers(
        incoming_fetched=fetched_page_urls,
        incoming_next=next_archive_urls,
    )

    update_kwargs: dict[str, Any] = {
        "display_name": clean_display_name,
        "primary_domain": norm_domain,
        "personal_website": (personal_website or "").strip()[:1000],
        "same_as_urls": norm_same_as,
        "social_handles": clean_handles,
        "bio": (bio or "").strip(),
        "avatar_source_url": (avatar_source_url or "").strip()[:1000],
        "avatar_r2_key": (avatar_r2_key or "").strip()[:512],
        "avatar_source": (avatar_source or "").strip()[:64],
        "avatar_license": (avatar_license or "").strip()[:128],
        "avatar_attribution": (avatar_attribution or "").strip()[:255],
        "avatar_cache_allowed": avatar_cache_allowed,
        "feed_url": (feed_url or "").strip()[:1000],
        "enrichment_layer": (enrichment_layer or "").strip()[:32],
        "enrichment_status": (enrichment_status or "").strip()[:32],
        "last_enriched_at": last_enriched_at,
        "article_count": article_count,
        "fetched_page_urls": fetched_page_urls,
        "next_archive_urls": next_archive_urls,
        "verified_at": verified_at,
    }

    def _maybe_attach_identity(target: AuthorProfile) -> None:
        if norm_domain and (profile_url or profile_slug or rsshub_route):
            upsert_author_identity(
                author=target,
                domain=norm_domain,
                profile_url=profile_url,
                profile_slug=profile_slug,
                platform=platform,
                rsshub_route=rsshub_route,
                feed_url=update_kwargs["feed_url"],
                verified_at=verified_at,
            )
        elif norm_domain:
            _sync_publisher_multi_author_signal(norm_domain)

    def _create_author_profile(*, identity_conflict: bool) -> AuthorProfile:
        create_kwargs: dict[str, Any] = {
            "display_name": clean_display_name,
            "normalized_name": norm_name,
            "bio": update_kwargs["bio"],
            "personal_website": update_kwargs["personal_website"],
            "primary_domain": norm_domain,
            "same_as_urls": norm_same_as,
            "social_handles": clean_handles,
            "avatar_source_url": update_kwargs["avatar_source_url"],
            "avatar_r2_key": update_kwargs["avatar_r2_key"],
            "avatar_source": update_kwargs["avatar_source"],
            "avatar_license": update_kwargs["avatar_license"],
            "avatar_attribution": update_kwargs["avatar_attribution"],
            "avatar_cache_allowed": bool(avatar_cache_allowed)
            if avatar_cache_allowed is not None
            else False,
            "feed_url": update_kwargs["feed_url"],
            "enrichment_layer": update_kwargs["enrichment_layer"] or "pending",
            "enrichment_status": update_kwargs["enrichment_status"] or "pending",
            "last_enriched_at": last_enriched_at,
            "article_count": max(0, article_count) if article_count is not None else 0,
            "fetched_page_urls": init_fetched_urls,
            "next_archive_urls": init_next_urls,
            "identity_conflict": identity_conflict,
            "verified_at": verified_at,
        }
        if parsed_author_id is not None and not AuthorProfile.objects.filter(id=parsed_author_id).exists():
            create_kwargs["id"] = parsed_author_id
        created = AuthorProfile.objects.create(**create_kwargs)
        _maybe_attach_identity(created)
        return created

    # 1. Exact canonical author_id UUID match
    if parsed_author_id is not None:
        by_id = AuthorProfile.objects.filter(id=parsed_author_id).first()
        if by_id is not None and by_id.normalized_name == norm_name:
            updated = _apply_author_updates(by_id, **update_kwargs)
            _maybe_attach_identity(updated)
            return AuthorResolutionResult(
                author=updated,
                created=False,
                matched_by="author_id",
                identity_conflict=updated.identity_conflict,
            )

    # 2. AuthorIdentity (domain + profile_url_hash / profile_slug)
    identity_match = _find_by_author_identity(
        domain=norm_domain,
        profile_url=profile_url,
        profile_slug=profile_slug,
        normalized_name=norm_name,
    )
    if identity_match is not None:
        updated = _apply_author_updates(identity_match, **update_kwargs)
        _maybe_attach_identity(updated)
        return AuthorResolutionResult(
            author=updated,
            created=False,
            matched_by="author_identity",
            identity_conflict=updated.identity_conflict,
        )

    # 3. Strongest cross-domain signal: overlapping strong same_as_urls (compatible names, zero strong conflict).
    # Do not treat an incoming unilateral alias as proof against a profile with no matching same_as_urls.
    same_as_match = _find_by_same_as_urls(norm_same_as, author_name=clean_display_name)
    if same_as_match is not None:
        updated = _apply_author_updates(same_as_match, **update_kwargs)
        _maybe_attach_identity(updated)
        other_ids = tuple(
            AuthorProfile.objects.filter(normalized_name=updated.normalized_name)
            .exclude(id=updated.id)
            .values_list("id", flat=True)
        )
        return AuthorResolutionResult(
            author=updated,
            created=False,
            matched_by="same_as_url",
            identity_conflict=updated.identity_conflict,
            conflicting_author_ids=other_ids if updated.identity_conflict else (),
        )

    same_name_qs = list(
        AuthorProfile.objects.filter(normalized_name=norm_name).order_by("created_at")
    )

    # 4. Match by primary_domain (+ normalized_name) or existing AuthorIdentity on norm_domain
    if norm_domain:
        multi_author_host = is_domain_multi_author(norm_domain)
        rejected_same_domain: list[AuthorProfile] = []
        for candidate in same_name_qs:
            if candidate.primary_domain == norm_domain:
                has_conflict = _candidate_conflicts_with_incoming(
                    candidate=candidate,
                    norm_domain=norm_domain,
                    personal_website=personal_website,
                    profile_slug=profile_slug,
                    norm_same_as=norm_same_as,
                )
                if has_conflict or (
                    multi_author_host
                    and not _multi_author_merge_allowed(
                        candidate=candidate,
                        norm_domain=norm_domain,
                        personal_website=personal_website,
                        profile_slug=profile_slug,
                        norm_same_as=norm_same_as,
                    )
                ):
                    rejected_same_domain.append(candidate)
                    continue
                updated = _apply_author_updates(candidate, **update_kwargs)
                _maybe_attach_identity(updated)
                conflicting_ids = tuple(
                    other.id
                    for other in same_name_qs
                    if other.id != updated.id
                    and other.primary_domain
                    and other.primary_domain != norm_domain
                )
                return AuthorResolutionResult(
                    author=updated,
                    created=False,
                    matched_by="primary_domain",
                    identity_conflict=updated.identity_conflict or bool(conflicting_ids),
                    conflicting_author_ids=conflicting_ids,
                )

        via_domain_identity = (
            AuthorIdentity.objects.select_related("author")
            .filter(domain=norm_domain, author__normalized_name=norm_name)
            .order_by("created_at")
            .first()
        )
        # Exact URL/slug matches were handled in step 2. A domain-only
        # identity must not bypass the shared-host or strong-conflict gate above.
        if (
            via_domain_identity is not None
            and not multi_author_host
            and not _candidate_conflicts_with_incoming(
                candidate=via_domain_identity.author,
                norm_domain=norm_domain,
                personal_website=personal_website,
                profile_slug=profile_slug,
                norm_same_as=norm_same_as,
            )
        ):
            updated = _apply_author_updates(via_domain_identity.author, **update_kwargs)
            _maybe_attach_identity(updated)
            return AuthorResolutionResult(
                author=updated,
                created=False,
                matched_by="author_identity",
                identity_conflict=updated.identity_conflict,
            )

        # Check for identity conflict: same normalized_name on a different non-empty domain,
        # plus same-domain candidates rejected by the multi-author or strong-conflict gate.
        conflicting = [
            candidate
            for candidate in same_name_qs
            if candidate.primary_domain and candidate.primary_domain != norm_domain
        ]
        for rejected in rejected_same_domain:
            if rejected not in conflicting:
                conflicting.append(rejected)
        if conflicting:
            conflicting_ids = tuple(c.id for c in conflicting)
            AuthorProfile.objects.filter(id__in=conflicting_ids).update(identity_conflict=True)
            created_author = _create_author_profile(identity_conflict=True)
            return AuthorResolutionResult(
                author=created_author,
                created=True,
                matched_by="created_conflict",
                identity_conflict=True,
                conflicting_author_ids=conflicting_ids,
            )

    # 5. Fallback to normalized_name when unambiguous — never into a conflicting or gated candidate.
    if len(same_name_qs) == 1:
        sole_candidate = same_name_qs[0]
        has_conflict = _candidate_conflicts_with_incoming(
            candidate=sole_candidate,
            norm_domain=norm_domain,
            personal_website=personal_website,
            profile_slug=profile_slug,
            norm_same_as=norm_same_as,
        )
        name_fallback_blocked = has_conflict or bool(
            norm_domain
            and sole_candidate.primary_domain == norm_domain
            and is_domain_multi_author(norm_domain)
            and not _multi_author_merge_allowed(
                candidate=sole_candidate,
                norm_domain=norm_domain,
                personal_website=personal_website,
                profile_slug=profile_slug,
                norm_same_as=norm_same_as,
            )
        )
        if not name_fallback_blocked:
            updated = _apply_author_updates(sole_candidate, **update_kwargs)
            _maybe_attach_identity(updated)
            return AuthorResolutionResult(
                author=updated,
                created=False,
                matched_by="normalized_name",
                identity_conflict=updated.identity_conflict,
            )
        AuthorProfile.objects.filter(id=sole_candidate.id).update(identity_conflict=True)
        created_author = _create_author_profile(identity_conflict=True)
        return AuthorResolutionResult(
            author=created_author,
            created=True,
            matched_by="created_conflict",
            identity_conflict=True,
            conflicting_author_ids=(sole_candidate.id,),
        )

    if len(same_name_qs) > 1:
        conflicting_ids = tuple(c.id for c in same_name_qs)
        AuthorProfile.objects.filter(id__in=conflicting_ids).update(identity_conflict=True)
        blank_domain_match = next(
            (
                c
                for c in same_name_qs
                if not c.primary_domain
                and not _candidate_conflicts_with_incoming(
                    candidate=c,
                    norm_domain=norm_domain,
                    personal_website=personal_website,
                    profile_slug=profile_slug,
                    norm_same_as=norm_same_as,
                )
            ),
            None,
        )
        if blank_domain_match is not None:
            updated = _apply_author_updates(
                blank_domain_match, mark_conflict=True, **update_kwargs
            )
            _maybe_attach_identity(updated)
            return AuthorResolutionResult(
                author=updated,
                created=False,
                matched_by="normalized_name",
                identity_conflict=True,
                conflicting_author_ids=tuple(c.id for c in same_name_qs if c.id != updated.id),
            )
        created_author = _create_author_profile(identity_conflict=True)
        return AuthorResolutionResult(
            author=created_author,
            created=True,
            matched_by="created_conflict",
            identity_conflict=True,
            conflicting_author_ids=conflicting_ids,
        )

    # No existing profile found -> create fresh
    created_author = _create_author_profile(identity_conflict=False)
    return AuthorResolutionResult(
        author=created_author,
        created=True,
        matched_by="created",
        identity_conflict=False,
    )


def serialize_author_article(row: AuthorArticle) -> dict[str, Any]:
    """Serialize an AuthorArticle with true per-item source_domain, content_kind, and audio_url."""
    own_domain = normalize_domain(row.canonical_url) or normalize_domain(row.source_domain)
    return {
        "title": row.title,
        "url": row.canonical_url,
        "published_at": row.published_at.isoformat() if row.published_at else None,
        "summary": row.summary or None,
        "cover_image_url": row.cover_image_url or None,
        "reading_time_minutes": row.reading_time_minutes,
        "source_domain": own_domain or None,
        "source_name": row.source_name or own_domain or None,
        "content_kind": normalize_content_kind(
            row.content_kind,
            url=row.canonical_url,
            audio_url=row.audio_url,
        ),
        "audio_url": row.audio_url or None,
        "acquisition_layer": row.acquisition_layer,
    }


def compute_author_article_facets(author: AuthorProfile) -> tuple[list[str], list[str]]:
    """Return distinct (content_kinds, source_domains) across ALL persisted works for an author."""
    rows = (
        AuthorArticle.objects.filter(author=author)
        .order_by(F("published_at").desc(nulls_last=True), "-created_at", "id")
        .values_list("content_kind", "canonical_url", "source_domain", "audio_url")
    )
    kind_set: set[str] = set()
    domains: list[str] = []
    domain_set: set[str] = set()
    for raw_kind, canonical_url, raw_domain, raw_audio in rows:
        kind_set.add(
            normalize_content_kind(raw_kind, url=canonical_url or "", audio_url=raw_audio or "")
        )
        own_domain = normalize_domain(canonical_url) or normalize_domain(raw_domain)
        if own_domain and own_domain not in domain_set:
            domain_set.add(own_domain)
            domains.append(own_domain)

    ordered_kinds = [k for k in CANONICAL_CONTENT_KIND_ORDER if k in kind_set]
    return ordered_kinds, domains


def _has_archive_work(author: AuthorProfile, urls: list[str]) -> bool:
    if not urls:
        return False
    custom = _substack_domains(author)
    return any(normalize_domain(url) not in custom for url in urls)


def serialize_author_registry_payload(
    author: AuthorProfile,
    *,
    requested_domain: str = "",
    stale_after_hours: int = DEFAULT_STALE_AFTER_HOURS,
    max_articles: int = DEFAULT_AUTHOR_PAGE_SIZE,
) -> dict[str, Any]:
    """Serialize an AuthorProfile + first-page AuthorArticles into the canonical wire contract."""
    norm_requested_domain = normalize_domain(requested_domain)
    effective_domain = author.primary_domain or norm_requested_domain
    is_personal = is_author_personal_site(author, effective_domain)

    # Prefer domain-specific AuthorIdentity feed_url when available, else AuthorProfile.feed_url
    effective_feed_url = (author.feed_url or "").strip()
    if not effective_feed_url and effective_domain:
        ident = (
            AuthorIdentity.objects.filter(author=author, domain=effective_domain)
            .exclude(feed_url="")
            .only("feed_url")
            .first()
        )
        if ident is not None:
            effective_feed_url = ident.feed_url.strip()

    db_article_count = AuthorArticle.objects.filter(author=author).count()
    page_size = max(1, min(MAX_AUTHOR_PAGE_SIZE, int(max_articles)))
    article_rows = list(
        AuthorArticle.objects.filter(author=author)
        .order_by(F("published_at").desc(nulls_last=True), "-created_at", "id")[:page_size]
    )
    serialized_articles = [serialize_author_article(row) for row in article_rows]

    content_kinds, source_domains = compute_author_article_facets(author)
    _, unseen_next_archives = merge_pagination_ledgers(
        existing_fetched=author.fetched_page_urls,
        existing_next=author.next_archive_urls,
    )
    has_more = db_article_count > len(serialized_articles) or _has_archive_work(author, unseen_next_archives)
    next_cursor = str(len(serialized_articles)) if has_more else None

    avatar_url = resolve_author_avatar_url(author)
    avatar_source = (author.avatar_source or "").strip()
    if not avatar_source:
        avatar_source = "none" if avatar_url is None else "registry_cache"

    now = timezone.now()
    is_stale = author.enrichment_status == "stale_refreshing" or (
        author.last_enriched_at is not None
        and (now - author.last_enriched_at) >= timedelta(hours=stale_after_hours)
    )
    cached_dt = author.last_enriched_at or author.updated_at

    source_value = (
        avatar_source
        if avatar_url
        else ("multi_author_publication" if not is_personal and effective_domain else "none")
    )

    return {
        "author_id": str(author.id),
        "domain": effective_domain,
        "display_name": author.display_name,
        "is_personal_site": is_personal,
        "avatar_url": avatar_url,
        "avatar_source": avatar_source,
        "avatar_license": author.avatar_license or None,
        "avatar_attribution": author.avatar_attribution or None,
        "feed_url": effective_feed_url or None,
        "bio": author.bio or None,
        "same_as": list(author.same_as_urls or []),
        "articles": serialized_articles,
        "article_count": max(author.article_count, db_article_count, len(serialized_articles)),
        "has_more": has_more,
        "next_cursor": next_cursor,
        "content_kinds": content_kinds,
        "source_domains": source_domains,
        "source": source_value,
        "enrichment_layer": author.enrichment_layer or "pending",
        "enrichment_status": author.enrichment_status or "pending",
        "stale_while_revalidate": is_stale,
        "cached_at": cached_dt.isoformat() if cached_dt else None,
        "identity_conflict": bool(author.identity_conflict),
    }


def get_author_articles_page(
    author: AuthorProfile,
    *,
    cursor: int = 0,
    limit: int = DEFAULT_AUTHOR_PAGE_SIZE,
    kind: str = "all",
) -> dict[str, Any]:
    """Return a cursor-paginated slice of persisted AuthorArticle works with facets."""
    offset = max(0, int(cursor))
    page_limit = max(1, min(MAX_AUTHOR_PAGE_SIZE, int(limit)))
    normalized_kind = (kind or "all").strip().lower() or "all"
    if normalized_kind != "all" and normalized_kind not in VALID_AUTHOR_CONTENT_KINDS:
        raise ValueError(f"Unsupported content kind filter: {kind!r}")

    base_qs = AuthorArticle.objects.filter(author=author)
    ordered_rows = list(base_qs.order_by(F("published_at").desc(nulls_last=True), "-created_at", "id"))

    def effective_kind(row: AuthorArticle) -> str:
        return normalize_content_kind(
            row.content_kind,
            url=row.canonical_url or "",
            audio_url=row.audio_url or "",
        )

    filtered_rows = (
        ordered_rows
        if normalized_kind == "all"
        else [row for row in ordered_rows if effective_kind(row) == normalized_kind]
    )

    all_total = len(ordered_rows)
    filtered_total = len(filtered_rows)
    rows = filtered_rows[offset : offset + page_limit]
    serialized = [serialize_author_article(row) for row in rows]

    content_kinds, source_domains = compute_author_article_facets(author)
    _, unseen_next_archives = merge_pagination_ledgers(
        existing_fetched=author.fetched_page_urls,
        existing_next=author.next_archive_urls,
    )
    has_more_in_db = (offset + len(serialized)) < filtered_total
    has_unseen_archives = normalized_kind != "podcast" and _has_archive_work(author, unseen_next_archives)
    has_more = has_more_in_db or has_unseen_archives
    next_cursor = str(offset + len(serialized)) if has_more else None

    return {
        "author_id": str(author.id),
        "articles": serialized,
        "article_count": max(author.article_count, all_total),
        "returned_count": len(serialized),
        "cursor": str(offset),
        "next_cursor": next_cursor,
        "has_more": has_more,
        "fetched_new_count": 0,
        "served_from_cache": True,
        "content_kinds": content_kinds,
        "source_domains": source_domains,
    }


def build_unmatched_author_payload(
    *,
    domain: str = "",
    display_name: str = "",
) -> dict[str, Any]:
    """Return a fail-closed, cross-author-isolated empty payload on Registry cold miss."""
    norm_domain = normalize_domain(domain)
    multi = is_domain_multi_author(norm_domain) if norm_domain else False
    clean_name = (display_name or "").strip() or norm_domain
    return {
        "author_id": None,
        "domain": norm_domain,
        "display_name": clean_name,
        "is_personal_site": bool(norm_domain) and not multi and not display_name.strip(),
        "avatar_url": None,
        "avatar_source": "multi_author_publication" if multi else "none",
        "avatar_license": None,
        "avatar_attribution": None,
        "feed_url": None,
        "bio": None,
        "same_as": [],
        "articles": [],
        "article_count": 0,
        "has_more": False,
        "next_cursor": None,
        "content_kinds": [],
        "source_domains": [],
        "source": "multi_author_publication" if multi else "none",
        "enrichment_layer": "pending",
        "enrichment_status": "pending",
        "stale_while_revalidate": False,
        "cached_at": None,
        "identity_conflict": False,
    }


def get_author_registry_payload(
    target: UUID | str | tuple[str, str] | AuthorProfile | None = None,
    *,
    author_id: UUID | str | None = None,
    author_name: str = "",
    domain: str = "",
    profile_url: str = "",
    profile_slug: str = "",
    same_as_urls: Iterable[str] | None = None,
    stale_after_hours: int = DEFAULT_STALE_AFTER_HOURS,
    max_articles: int = DEFAULT_AUTHOR_PAGE_SIZE,
) -> dict[str, Any] | None:
    """Resolve an author from the Author Registry SSOT and return the exact 19-key wire payload.

    Accepts either:
      - `get_author_registry_payload(author_id)` / `get_author_registry_payload(author_id=...)`
      - `get_author_registry_payload((author_name, domain))`
      - `get_author_registry_payload(author_name=..., domain=...)`
      - `get_author_registry_payload(author_profile_instance)`
    """
    author: AuthorProfile | None = None
    effective_domain = domain

    if isinstance(target, AuthorProfile):
        author = target
    elif isinstance(target, tuple) and len(target) == 2:
        t_name, t_domain = target
        effective_domain = domain or str(t_domain or "")
        author = lookup_author_profile(
            author_id=author_id,
            author_name=author_name or str(t_name or ""),
            domain=effective_domain,
            profile_url=profile_url,
            profile_slug=profile_slug,
            same_as_urls=same_as_urls,
        )
    else:
        effective_id = author_id if author_id is not None else target
        author = lookup_author_profile(
            author_id=effective_id,
            author_name=author_name,
            domain=effective_domain,
            profile_url=profile_url,
            profile_slug=profile_slug,
            same_as_urls=same_as_urls,
        )

    if author is None:
        return None
    return serialize_author_registry_payload(
        author,
        requested_domain=effective_domain,
        stale_after_hours=stale_after_hours,
        max_articles=max_articles,
    )


@transaction.atomic
def resolve_or_upsert_publisher(
    *,
    domain: str,
    display_name: str = "",
    is_multi_author: bool | None = None,
    rsshub_namespace: str = "",
    logo_source_url: str = "",
    logo_r2_key: str = "",
    logo_source: str = "",
    logo_cache_allowed: bool | None = None,
    feed_url: str = "",
    verified_at: datetime | str | None = None,
    brand_color_hex: str = "",
    brand_colors: Iterable[dict[str, Any]] | None = None,
    brand_color_source: str = "",
    logo_svg_r2_key: str = "",
    logo_dark_r2_key: str = "",
    logo_dark_svg_r2_key: str = "",
    symbol_svg_r2_key: str = "",
    icon_r2_key: str = "",
    brand_description: str = "",
    brand_industry: str = "",
    social_links: Iterable[str] | None = None,
    firecrawl_attempted_at: datetime | str | None = None,
) -> tuple[PublisherProfile, bool]:
    """Resolve or upsert a PublisherProfile keyed by normalized domain.

    Merges non-empty incoming fields without clobbering existing verified brand fields
    with empty or invalid values.
    """
    norm_domain = normalize_domain(domain)
    if not norm_domain:
        raise ValueError("domain must not be empty")

    raw_display_name = (display_name or "").strip()[:255]
    raw_brand_color_input = (brand_color_hex or "").strip()
    clean_brand_color_hex = normalize_brand_color_hex(raw_brand_color_input)
    invalid_color_supplied = bool(raw_brand_color_input) and not clean_brand_color_hex
    clean_brand_color_source = (
        "" if invalid_color_supplied else (brand_color_source or "").strip()[:64]
    )
    clean_brand_colors = _merge_brand_colors(None, brand_colors)
    clean_social_links = _merge_social_links(None, social_links)
    parsed_verified_at = _parse_optional_datetime(verified_at)
    parsed_firecrawl_at = _parse_optional_datetime(firecrawl_attempted_at)

    existing = PublisherProfile.objects.filter(domain=norm_domain).first()
    if existing is None:
        publisher = PublisherProfile.objects.create(
            domain=norm_domain,
            display_name=raw_display_name or norm_domain,
            is_multi_author=bool(is_multi_author) if is_multi_author is not None else False,
            rsshub_namespace=(rsshub_namespace or "").strip()[:128],
            logo_source_url=(logo_source_url or "").strip()[:1000],
            logo_r2_key=(logo_r2_key or "").strip()[:512],
            logo_source=(logo_source or "").strip()[:64],
            logo_cache_allowed=bool(logo_cache_allowed)
            if logo_cache_allowed is not None
            else False,
            brand_color_hex=clean_brand_color_hex,
            brand_colors=clean_brand_colors,
            brand_color_source=clean_brand_color_source,
            logo_svg_r2_key=(logo_svg_r2_key or "").strip()[:512],
            logo_dark_r2_key=(logo_dark_r2_key or "").strip()[:512],
            logo_dark_svg_r2_key=(logo_dark_svg_r2_key or "").strip()[:512],
            symbol_svg_r2_key=(symbol_svg_r2_key or "").strip()[:512],
            icon_r2_key=(icon_r2_key or "").strip()[:512],
            brand_description=(brand_description or "").strip(),
            brand_industry=(brand_industry or "").strip()[:128],
            social_links=clean_social_links,
            firecrawl_attempted_at=parsed_firecrawl_at,
            feed_url=(feed_url or "").strip()[:1000],
            verified_at=parsed_verified_at,
        )
        return publisher, True

    changed = False
    # Never downgrade an existing human display_name back to a bare domain or empty string.
    if raw_display_name:
        existing_is_domain_fallback = existing.display_name.strip().lower() == norm_domain
        incoming_is_domain_fallback = raw_display_name.lower() == norm_domain
        if (
            existing.display_name != raw_display_name
            and (not incoming_is_domain_fallback or existing_is_domain_fallback)
        ):
            existing.display_name = raw_display_name
            changed = True

    if is_multi_author is not None and existing.is_multi_author != is_multi_author:
        existing.is_multi_author = is_multi_author
        changed = True

    for field_name, incoming_value in (
        ("rsshub_namespace", (rsshub_namespace or "").strip()[:128]),
        ("logo_source_url", (logo_source_url or "").strip()[:1000]),
        ("logo_r2_key", (logo_r2_key or "").strip()[:512]),
        ("logo_source", (logo_source or "").strip()[:64]),
        ("logo_svg_r2_key", (logo_svg_r2_key or "").strip()[:512]),
        ("logo_dark_r2_key", (logo_dark_r2_key or "").strip()[:512]),
        ("logo_dark_svg_r2_key", (logo_dark_svg_r2_key or "").strip()[:512]),
        ("symbol_svg_r2_key", (symbol_svg_r2_key or "").strip()[:512]),
        ("icon_r2_key", (icon_r2_key or "").strip()[:512]),
        ("brand_description", (brand_description or "").strip()),
        ("brand_industry", (brand_industry or "").strip()[:128]),
        ("feed_url", (feed_url or "").strip()[:1000]),
    ):
        if incoming_value and getattr(existing, field_name) != incoming_value:
            setattr(existing, field_name, incoming_value)
            changed = True

    if clean_brand_color_hex and existing.brand_color_hex != clean_brand_color_hex:
        existing.brand_color_hex = clean_brand_color_hex
        changed = True

    if clean_brand_color_source:
        should_set_source = (
            clean_brand_color_source != "none"
            or (not existing.brand_color_hex and not existing.brand_color_source)
        )
        if should_set_source and existing.brand_color_source != clean_brand_color_source:
            existing.brand_color_source = clean_brand_color_source
            changed = True

    if clean_brand_colors:
        merged_colors = _merge_brand_colors(existing.brand_colors, clean_brand_colors)
        if merged_colors != (existing.brand_colors or []):
            existing.brand_colors = merged_colors
            changed = True

    if clean_social_links:
        merged_social = _merge_social_links(existing.social_links, clean_social_links)
        if merged_social != (existing.social_links or []):
            existing.social_links = merged_social
            changed = True

    if logo_cache_allowed is not None and existing.logo_cache_allowed != logo_cache_allowed:
        existing.logo_cache_allowed = logo_cache_allowed
        changed = True

    if parsed_verified_at is not None and existing.verified_at != parsed_verified_at:
        existing.verified_at = parsed_verified_at
        changed = True

    if (
        parsed_firecrawl_at is not None
        and existing.firecrawl_attempted_at != parsed_firecrawl_at
    ):
        existing.firecrawl_attempted_at = parsed_firecrawl_at
        changed = True

    if changed:
        existing.save()
    return existing, False


def serialize_publisher_brand_payload(publisher: PublisherProfile) -> dict[str, Any]:
    """Serialize a PublisherProfile into the canonical Publisher Brand Registry V2 payload."""
    clean_color_hex = normalize_brand_color_hex(publisher.brand_color_hex) or None
    clean_color_source = (publisher.brand_color_source or "").strip() or "none"
    return {
        "domain": publisher.domain,
        "site_name": (publisher.display_name or "").strip() or None,
        "brand_color_hex": clean_color_hex,
        "brand_color_source": clean_color_source,
        "brand_colors": _merge_brand_colors(publisher.brand_colors, None),
        "logo_r2_key": (publisher.logo_r2_key or "").strip() or None,
        "logo_dark_r2_key": (publisher.logo_dark_r2_key or "").strip() or None,
        "logo_svg_r2_key": (publisher.logo_svg_r2_key or "").strip() or None,
        "logo_dark_svg_r2_key": (publisher.logo_dark_svg_r2_key or "").strip() or None,
        "symbol_svg_r2_key": (publisher.symbol_svg_r2_key or "").strip() or None,
        "icon_r2_key": (publisher.icon_r2_key or "").strip() or None,
        "logo_source": (publisher.logo_source or "").strip() or None,
        "brand_description": (publisher.brand_description or "").strip() or None,
        "brand_industry": (publisher.brand_industry or "").strip() or None,
        "social_links": list(publisher.social_links or []),
        "firecrawl_attempted_at": (
            publisher.firecrawl_attempted_at.isoformat()
            if publisher.firecrawl_attempted_at
            else None
        ),
        "updated_at": publisher.updated_at.isoformat() if publisher.updated_at else None,
    }
