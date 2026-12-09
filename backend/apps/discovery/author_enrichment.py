"""Two-Layer Author Registry V2 Enrichment Engine (ADR 0020).

Architecture:
  - Layer 1 (Primary, Open-Source): RSSHub / RSSHub Radar / Native RSS & Atom / JSON Feed
    discovery + HTML JSON-LD / IndieWeb rel="me" signal extraction.
  - Layer 2 (Fallback ONLY when Layer 1 is unsupported or insufficient — missing avatar OR
    fewer than 3 articles): Firecrawl Cloud (`https://api.firecrawl.dev/v1/` with Bearer
    `FIRECRAWL_API_KEY`): Search, Scrape (JSON Mode), Map, Batch Scrape, Crawl, and Monitor
    change-tracking hook metadata.
  - Layer 3 (Persistence): PostgreSQL Author Registry SSOT (`AuthorProfile`, `AuthorIdentity`,
    `AuthorArticle`, `AuthorEnrichmentJob`).

STRICT INVARIANTS (AGENTS.md D9 & ADR 0020):
  - ZERO Exa dependencies or API calls.
  - ZERO Firecrawl Local (`localhost` / container) endpoints.
  - ZERO per-publisher API clients.
  - ZERO hardcoded newspaper / publication domain whitelists (100% signal-driven).
  - Fail-closed cleanly when `FIRECRAWL_API_KEY` or `RSSHUB_BASE_URL` is unset.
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
from typing import Any
from urllib.parse import urljoin, urlsplit
from uuid import UUID

import feedparser
import httpx
from bs4 import BeautifulSoup
from django.conf import settings
from django.db import IntegrityError
from django.utils import timezone

from apps.discovery.models import AuthorEnrichmentJob, AuthorIdentity, PublisherProfile
from apps.discovery.registry import (
    get_author_registry_payload,
    is_domain_multi_author,
    lookup_author_profile,
    normalize_author_name,
    normalize_domain,
    normalize_identity_url,
    normalize_profile_slug,
    resolve_or_upsert_author,
    upsert_author_articles,
    upsert_author_identity,
)
from apps.extraction.security import UnsafeURLError, assert_safe_public_url

logger = logging.getLogger(__name__)

FIRECRAWL_CLOUD_API_BASE = "https://api.firecrawl.dev/v1"
CF_AIG_GATEWAY_HOST = "gateway.ai.cloudflare.com"
DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace"
DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway"
_CF_AIG_PROVIDER_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
MIN_SUFFICIENT_ARTICLES = 3
MAX_ARTICLES_PER_AUTHOR = 30
DEFAULT_HTTP_TIMEOUT_SECONDS = 12.0
MAX_HTML_BYTES = 750_000
USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)"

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
    layer_used: str = ""
    firecrawl_endpoints_used: list[str] = field(default_factory=list)
    monitor_metadata: dict[str, Any] = field(default_factory=dict)
    errors: list[str] = field(default_factory=list)

    @property
    def has_avatar(self) -> bool:
        return bool(self.avatar_url.strip())

    @property
    def is_sufficient(self) -> bool:
        return self.has_avatar and len(self.articles) >= MIN_SUFFICIENT_ARTICLES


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


def _safe_http_get(
    client: httpx.Client,
    url: str,
    *,
    allow_configured_base: bool = False,
    timeout: float = DEFAULT_HTTP_TIMEOUT_SECONDS,
) -> httpx.Response | None:
    try:
        target = url.strip()
        if not allow_configured_base:
            assert_safe_public_url(target)
        resp = client.get(
            target,
            headers={"User-Agent": USER_AGENT, "Accept": "*/*"},
            timeout=timeout,
            follow_redirects=True,
        )
        if not allow_configured_base:
            assert_safe_public_url(str(resp.url))
        if 200 <= resp.status_code < 300:
            return resp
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

    # Extract profile_slug from profile_url if present
    if signals["profile_url"]:
        slug_match = _AUTHOR_PATH_SEGMENT_RE.search(urlsplit(signals["profile_url"]).path)
        if slug_match:
            signals["profile_slug"] = normalize_profile_slug(slug_match.group(1))
            signals["is_multi_author"] = True

    # Portrait <img> hint (alt matching author name or avatar filename on personal/profile pages)
    if not signals["avatar_url"] and effective_name:
        for img in soup.find_all("img", src=True):
            alt_norm = normalize_author_name(str(img.get("alt") or ""))
            src_val = str(img.get("src") or "").strip()
            if not src_val or src_val.startswith("data:"):
                continue
            if (alt_norm and effective_name in alt_norm) or _AVATAR_URL_HINT_RE.search(src_val):
                signals["avatar_url"] = urljoin(page_url, src_val)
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


def _clean_summary_text(raw: str) -> str:
    text = re.sub(r"<[^>]+>", " ", raw or "")
    return re.sub(r"\s+", " ", text).strip()[:400]


def parse_feed_payload(
    raw_body: str,
    *,
    feed_url: str,
    requested_author: str = "",
    is_author_scoped_feed: bool = False,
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
            for item in data["items"][:MAX_ARTICLES_PER_AUTHOR]:
                if not isinstance(item, dict):
                    continue
                item_url = str(item.get("url") or item.get("external_url") or "").strip()
                item_title = str(item.get("title") or "").strip()
                if not item_url or not item_title:
                    continue
                item_authors: list[str] = []
                for a in item.get("authors") or ([item["author"]] if isinstance(item.get("author"), dict) else []):
                    if isinstance(a, dict) and a.get("name"):
                        item_authors.append(normalize_author_name(str(a["name"])))
                distinct_authors.update(a for a in item_authors if a)
                if norm_requested and not is_author_scoped_feed and item_authors and norm_requested not in item_authors:
                    continue
                parsed_articles.append(
                    {
                        "title": item_title,
                        "url": urljoin(feed_url, item_url),
                        "summary": _clean_summary_text(str(item.get("summary") or item.get("content_text") or "")),
                        "published_at": _parse_feed_datetime(item),
                        "cover_image_url": str(item.get("image") or item.get("banner_image") or "").strip(),
                        "acquisition_layer": acquisition_layer,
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
    for entry in entries:
        if len(articles) >= MAX_ARTICLES_PER_AUTHOR:
            break
        link = str(entry.get("link") or "").strip()
        title = str(entry.get("title") or "").strip()
        if not link or not title:
            continue

        # Multi-author feed isolation: never attribute another writer's article to requested_author!
        if norm_requested and not is_author_scoped_feed:
            e_authors: set[str] = set()
            if entry.get("author"):
                e_authors.add(normalize_author_name(str(entry.get("author"))))
            for a in entry.get("authors") or []:
                if isinstance(a, dict) and a.get("name"):
                    e_authors.add(normalize_author_name(str(a["name"])))
            if e_authors and norm_requested not in e_authors:
                continue
            if multi_author_feed and not e_authors:
                continue

        summary = _clean_summary_text(str(entry.get("summary") or entry.get("description") or ""))
        articles.append(
            {
                "title": title,
                "url": urljoin(feed_url, link),
                "summary": summary,
                "published_at": _parse_feed_datetime(entry),
                "cover_image_url": _extract_entry_cover_image(entry),
                "acquisition_layer": acquisition_layer,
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


def run_layer1_rsshub_and_native(
    *,
    author_name: str = "",
    domain: str = "",
    article_url: str = "",
    profile_url: str = "",
    rsshub_base_url: str | None = None,
    radar_rules: dict[str, Any] | None = None,
    http_client: httpx.Client | None = None,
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
        discovered_feeds: list[tuple[str, bool, str]] = []  # (feed_url, is_author_scoped, layer)

        # 1A. Extract HTML signals from article_url / profile_url / personal-site homepage
        if article_url:
            resp = _safe_http_get(client, article_url)
            if resp is not None and "html" in (resp.headers.get("content-type", "text/html").lower()):
                sig = _extract_html_signals(resp.text, str(resp.url), requested_author=author_name)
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
                if sig["is_multi_author"]:
                    result.is_multi_author_signal = True
                for u in sig["same_as"]:
                    if u not in result.same_as:
                        result.same_as.append(u)
                for f_url in sig["feed_urls"]:
                    discovered_feeds.append((f_url, not result.is_multi_author_signal, "native_rss"))

        # Fetch author profile page when discovered or supplied
        if result.profile_url:
            resp = _safe_http_get(client, result.profile_url)
            if resp is not None and "html" in (resp.headers.get("content-type", "text/html").lower()):
                sig = _extract_html_signals(resp.text, str(resp.url), requested_author=author_name)
                if sig["display_name"] and not result.display_name:
                    result.display_name = sig["display_name"]
                if sig["bio"] and not result.bio:
                    result.bio = sig["bio"] or sig["meta_description"]
                elif sig["meta_description"] and not result.bio:
                    result.bio = sig["meta_description"]
                if sig["avatar_url"] and not result.avatar_url:
                    result.avatar_url = sig["avatar_url"]
                    result.avatar_source = sig["avatar_source"]
                elif sig["og_image"] and not result.avatar_url:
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
                    elif sig["og_image"] and not result.avatar_url:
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
            parsed_feed = parse_feed_payload(
                resp.text,
                feed_url=f_url,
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

        if not result.layer_used and (result.avatar_url or result.bio or result.feed_url):
            result.layer_used = "rsshub" if result.rsshub_route else "native_rss"

        return result
    finally:
        if owns_client:
            client.close()


class FirecrawlCloudAuthorClient:
    """Layer 2 Firecrawl Cloud fallback client (Cloudflare AI Gateway BYOK primary + direct fallback).

    Routing priority:
      1. Cloudflare AI Gateway Custom Provider BYOK when `CF_AIG_TOKEN` and
         `CF_AIG_FIRECRAWL_PROVIDER` (e.g. `custom-firecrawl`) are configured:
         `https://gateway.ai.cloudflare.com/v1/{account_id}/{gateway_id}/{provider}/v1/{path}`
         with `cf-aig-authorization: Bearer <token>` (and optional `cf-aig-byok-alias`) —
         strictly OMITS `Authorization` header so Cloudflare AI Gateway injects the stored BYOK key.
      2. Direct Firecrawl Cloud (`https://api.firecrawl.dev/v1/{path}`) with
         `Authorization: Bearer <FIRECRAWL_API_KEY>` when `FIRECRAWL_API_KEY` is configured.
      3. Fail-closed cleanly when neither is configured (zero network calls).

    Supports Search, Scrape (JSON Mode), Map, Batch Scrape, Crawl, and Monitor hook metadata.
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
                "FirecrawlCloudAuthorClient strictly requires https://api.firecrawl.dev/v1 or Cloudflare AI Gateway (Firecrawl Local prohibited)."
            )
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
                f"{self.cf_aig_gateway_id}/{self.cf_aig_firecrawl_provider}/v1"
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

    def _request_json(
        self,
        method: str,
        path: str,
        *,
        payload: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        if not self.is_configured:
            return None
        owns_client = self._client is None
        client = self._client or httpx.Client(timeout=self.timeout)
        try:
            url = f"{self.base_url}/{path.lstrip('/')}"
            resp = client.request(
                method,
                url,
                headers=self._headers(),
                json=payload,
                timeout=self.timeout,
            )
            if 200 <= resp.status_code < 300:
                data = resp.json()
                return data if isinstance(data, dict) else None
            logger.warning("Firecrawl Cloud %s %s returned HTTP %s", method, path, resp.status_code)
            return None
        except (httpx.HTTPError, ValueError) as exc:
            logger.warning("Firecrawl Cloud %s %s failed: %s", method, path, exc)
            return None
        finally:
            if owns_client:
                client.close()

    def search(
        self,
        *,
        query: str,
        domain: str = "",
        limit: int = 8,
        tbs: str | None = None,
        categories: list[str] | None = None,
        scrape_options: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        """Firecrawl Cloud `/v1/search` with domain, time (`tbs`), news/image categories & optional scrapeOptions."""
        if not self.is_configured or not query.strip():
            return None
        norm_domain = normalize_domain(domain)
        effective_query = query.strip()
        if norm_domain and f"site:{norm_domain}" not in effective_query.lower():
            effective_query = f"{effective_query} site:{norm_domain}"
        body: dict[str, Any] = {
            "query": effective_query,
            "limit": max(1, min(limit, 20)),
        }
        if tbs:
            body["tbs"] = tbs
        if categories:
            body["categories"] = categories
        if scrape_options:
            body["scrapeOptions"] = scrape_options
        return self._request_json("POST", "/search", payload=body)

    def scrape_author(
        self,
        url: str,
        *,
        author_name: str = "",
        include_change_tracking: bool = False,
        monitor_tag: str = "",
    ) -> dict[str, Any] | None:
        """Firecrawl Cloud `/v1/scrape` using JSON Mode structured author + articles extraction."""
        if not self.is_configured:
            return None
        safe_url = assert_safe_public_url(url)
        formats: list[Any] = ["json"]
        if include_change_tracking:
            formats.append("markdown")
            formats.append("changeTracking")
        prompt = (
            f"Extract canonical author profile metadata (display_name, bio, portrait avatar_url, "
            f"feed_url, profile_url, same_as links) and list of articles authored by '{author_name}' "
            f"from this page. Never attribute articles written by other authors."
            if author_name
            else "Extract canonical author profile metadata and authored articles list from this page."
        )
        body: dict[str, Any] = {
            "url": safe_url,
            "formats": formats,
            "jsonOptions": {
                "schema": FIRECRAWL_AUTHOR_JSON_SCHEMA,
                "prompt": prompt,
            },
        }
        if include_change_tracking:
            body["changeTrackingOptions"] = {
                "modes": ["git-diff", "json"],
                **({"tag": monitor_tag} if monitor_tag else {}),
            }
        return self._request_json("POST", "/scrape", payload=body)

    def map_urls(
        self,
        url: str,
        *,
        search: str = "",
        limit: int = 25,
    ) -> list[str]:
        """Firecrawl Cloud `/v1/map` for discovering author profile & paginated archive URLs."""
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
        max_polls: int = 2,
    ) -> list[dict[str, Any]]:
        """Firecrawl Cloud `/v1/batch/scrape` for extracting paginated author archive pages."""
        if not self.is_configured or not urls:
            return []
        safe_urls: list[str] = []
        for u in urls[:10]:
            try:
                safe_urls.append(assert_safe_public_url(u))
            except UnsafeURLError:
                continue
        if not safe_urls:
            return []

        body: dict[str, Any] = {
            "urls": safe_urls,
            "formats": ["json"],
            "jsonOptions": {
                "schema": FIRECRAWL_AUTHOR_JSON_SCHEMA,
                "prompt": f"Extract articles authored by '{author_name}' and author metadata.",
            },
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
        limit: int = 10,
        max_polls: int = 2,
    ) -> list[dict[str, Any]]:
        """Firecrawl Cloud `/v1/crawl` for multi-page author archives."""
        if not self.is_configured:
            return []
        safe_url = assert_safe_public_url(url)
        body: dict[str, Any] = {
            "url": safe_url,
            "limit": max(1, min(limit, 25)),
            "scrapeOptions": {
                "formats": ["json"],
                "jsonOptions": {"schema": FIRECRAWL_AUTHOR_JSON_SCHEMA},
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
        """Build Firecrawl Monitor / Change-Tracking hook configuration for author page updates."""
        norm_domain = normalize_domain(domain or target_url)
        norm_name = normalize_author_name(author_name)
        tag = f"author:{norm_domain}:{norm_name}" if norm_name else f"author:{norm_domain}"
        config: dict[str, Any] = {
            "provider": "firecrawl_cloud_monitor",
            "endpoint": f"{FIRECRAWL_CLOUD_API_BASE}/scrape",
            "url": target_url,
            "formats": ["markdown", "changeTracking"],
            "changeTrackingOptions": {
                "modes": ["git-diff", "json"],
                "tag": tag[:128],
            },
            "schedule_hint": "daily",
        }
        if webhook_url.strip():
            config["webhook_url"] = webhook_url.strip()
        return config


def _extract_structured_from_firecrawl_item(item: dict[str, Any]) -> dict[str, Any]:
    """Normalize a Firecrawl v1 scrape/batch/crawl item into a flat structured dict."""
    if isinstance(item.get("json"), dict):
        return item["json"]
    if isinstance(item.get("extract"), dict):
        return item["extract"]
    data = item.get("data")
    if isinstance(data, dict):
        if isinstance(data.get("json"), dict):
            return data["json"]
        if isinstance(data.get("extract"), dict):
            return data["extract"]
        return data
    return item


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
            target.avatar_source = "firecrawl_json_extract"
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
    incoming_articles: list[dict[str, Any]] = []
    for raw_art in structured.get("articles") or []:
        if not isinstance(raw_art, dict):
            continue
        url = str(raw_art.get("url") or "").strip()
        title = str(raw_art.get("title") or "").strip()
        if url.startswith(("http://", "https://")) and title:
            incoming_articles.append(
                {
                    "title": title,
                    "url": url,
                    "summary": str(raw_art.get("summary") or "").strip(),
                    "published_at": raw_art.get("published_at"),
                    "cover_image_url": str(raw_art.get("cover_image_url") or "").strip(),
                    "acquisition_layer": "firecrawl",
                }
            )
    if incoming_articles:
        target.articles = _dedupe_article_dicts([*target.articles, *incoming_articles])


def run_layer2_firecrawl(
    *,
    layer1: AuthorAcquisitionResult,
    author_name: str = "",
    domain: str = "",
    firecrawl_client: FirecrawlCloudAuthorClient | None = None,
) -> AuthorAcquisitionResult:
    """Layer 2: Firecrawl Cloud fallback invoked ONLY when Layer 1 is unsupported or insufficient."""
    client = firecrawl_client or FirecrawlCloudAuthorClient()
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
    )

    if not client.is_configured:
        merged.errors.append("Firecrawl Cloud API key not configured (fail-closed).")
        return merged

    endpoints_used: list[str] = []
    effective_name = merged.display_name or author_name
    effective_domain = merged.domain

    # 2A. Search (/v1/search) to discover author profile URL & fallback candidates
    buffered_search_articles: list[dict[str, Any]] = []
    if effective_name:
        search_resp = client.search(
            query=f'"{effective_name}"',
            domain=effective_domain,
            limit=8,
            tbs="qdr:y",
            categories=["news"],
            scrape_options={"formats": ["markdown"]},
        )
        endpoints_used.append("search")
        if search_resp:
            rows = search_resp.get("data")
            if isinstance(rows, dict):
                rows = rows.get("web") or rows.get("news") or []
            if isinstance(rows, list):
                escaped_name = re.escape(effective_name.strip())
                by_review_re = re.compile(rf"\bby\s+{escaped_name}\b[^\n]{{0,28}}\breview\b", re.I)
                review_by_re = re.compile(rf"\breview\b[^\n]{{0,40}}\bby\s+{escaped_name}\b", re.I)
                non_article_path_re = re.compile(
                    r"(?:^|/)(?:profile|profiles|author|authors|writer|writers|contributor|contributors|index/contributors|topics?|tags?|category|categories|section|sections|search|about|contact|subscribe)(?:/|$)",
                    re.I,
                )
                for row in rows:
                    if not isinstance(row, dict):
                        continue
                    r_url = str(row.get("url") or "").strip()
                    r_title = str(row.get("title") or "").strip()
                    if not r_url.startswith(("http://", "https://")):
                        continue
                    r_path = urlsplit(r_url).path
                    if not merged.profile_url and _AUTHOR_PATH_SEGMENT_RE.search(r_path):
                        merged.profile_url = r_url
                        slug_match = _AUTHOR_PATH_SEGMENT_RE.search(r_path)
                        if slug_match and not merged.profile_slug:
                            merged.profile_slug = normalize_profile_slug(slug_match.group(1))
                        continue
                    if not r_title or non_article_path_re.search(r_path):
                        continue
                    if "| contributor" in r_title.lower() or by_review_re.search(r_title) or review_by_re.search(r_title):
                        continue
                    buffered_search_articles.append(
                        {
                            "title": r_title,
                            "url": r_url,
                            "summary": str(row.get("description") or "").strip(),
                            "published_at": row.get("published_at") or row.get("date"),
                            "cover_image_url": str(row.get("imageUrl") or "").strip(),
                            "acquisition_layer": "firecrawl",
                        }
                    )

    # 2B. Scrape (/v1/scrape with JSON Mode) on profile_url FIRST so verified author-written
    #     works take priority over generic search hits.
    scrape_target = merged.profile_url or (
        f"https://{effective_domain}/"
        if effective_domain and not merged.is_multi_author_signal
        else ""
    )
    if scrape_target and not merged.is_sufficient:
        scrape_resp = client.scrape_author(scrape_target, author_name=effective_name)
        endpoints_used.append("scrape")
        if scrape_resp:
            _merge_firecrawl_structured(merged, _extract_structured_from_firecrawl_item(scrape_resp))

    if buffered_search_articles and len(merged.articles) < MIN_SUFFICIENT_ARTICLES:
        merged.articles = _dedupe_article_dicts([*merged.articles, *buffered_search_articles])

    # 2C. Map (/v1/map) + Batch Scrape (/v1/batch/scrape) / Crawl (/v1/crawl) when still < 3 articles
    map_base = merged.profile_url or (
        f"https://{effective_domain}/"
        if effective_domain and not merged.is_multi_author_signal
        else ""
    )
    if map_base and len(merged.articles) < MIN_SUFFICIENT_ARTICLES:
        mapped_urls = client.map_urls(map_base, search=effective_name, limit=15)
        endpoints_used.append("map")
        paginated_urls = [u for u in mapped_urls if u != map_base][:6]
        if paginated_urls:
            batch_items = client.batch_scrape(paginated_urls, author_name=effective_name)
            endpoints_used.append("batch_scrape")
            for b_item in batch_items:
                _merge_firecrawl_structured(merged, _extract_structured_from_firecrawl_item(b_item))

        if len(merged.articles) < MIN_SUFFICIENT_ARTICLES and any(
            _PAGINATION_HINT_RE.search(u) for u in mapped_urls
        ):
            parsed_map = urlsplit(map_base)
            include_paths = [f"{parsed_map.path.rstrip('/')}/*"] if parsed_map.path not in {"", "/"} else None
            crawled_items = client.crawl_archive(map_base, include_paths=include_paths, limit=8)
            endpoints_used.append("crawl")
            for c_item in crawled_items:
                _merge_firecrawl_structured(merged, _extract_structured_from_firecrawl_item(c_item))

    # 2D. Attach Monitor / Change-Tracking hook metadata for future updates
    monitor_target = merged.profile_url or (
        f"https://{effective_domain}/" if effective_domain and not merged.is_multi_author_signal else ""
    )
    if monitor_target:
        merged.monitor_metadata = client.build_monitor_hook_metadata(
            target_url=monitor_target,
            author_name=effective_name,
            domain=effective_domain,
        )
        endpoints_used.append("monitor")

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
        )

        # Layer 2: Firecrawl Cloud fallback ONLY when Layer 1 is unsupported or insufficient
        if layer1.is_sufficient:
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
                if fc_unconfigured or len(final_result.articles) < MIN_SUFFICIENT_ARTICLES or not final_result.has_avatar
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
