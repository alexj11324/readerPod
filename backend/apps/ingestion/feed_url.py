"""Canonicalization & validation for RSS/Atom HTTP(S) AND strict `rsshub://` feed URLs.

Keeps `apps.extraction.security.canonicalize_url` strictly HTTP(S)-only for web articles while
allowing `FeedSource.canonical_feed_url` (already a `TextField(unique=True)` — zero DB migration)
to store validated `rsshub://<namespace>/<path>` routes safely.
"""

from __future__ import annotations

import hashlib
import re
from urllib.parse import unquote

from apps.extraction.security import UnsafeURLError, canonicalize_url
from apps.library.api import validate_safe_public_url

RSSHUB_SCHEME_PREFIX = "rsshub://"
RSSHUB_RAW_R2_CACHE_PREFIX = "feeds/rsshub-raw/v1/"

_RSSHUB_GRAMMAR_RE = re.compile(r"^rsshub://([a-z0-9][a-z0-9_-]{0,48})/([^\s#<>]{1,512})$", re.IGNORECASE)
_CONTROL_OR_BACKSLASH_RE = re.compile(r"[\x00-\x1f\x7f\\]")

_BLOCKED_RSSHUB_NAMESPACES = frozenset(
    {
        "api",
        "__internal",
        "internal",
        "healthz",
        "metrics",
        "robots.txt",
        "favicon.ico",
    }
)

RSSHUB_NAMESPACE_SITE_URLS: dict[str, str] = {
    "sspai": "https://sspai.com/",
    "github": "https://github.com/",
    "youtube": "https://www.youtube.com/",
    "telegram": "https://t.me/",
    "bilibili": "https://www.bilibili.com/",
    "zhihu": "https://www.zhihu.com/",
    "36kr": "https://36kr.com/",
    "v2ex": "https://www.v2ex.com/",
    "ithome": "https://www.ithome.com/",
    "juejin": "https://juejin.cn/",
    "nasa": "https://apod.nasa.gov/",
    "reddit": "https://www.reddit.com/",
    "twitter": "https://x.com/",
    "medium": "https://medium.com/",
    "substack": "https://substack.com/",
    "guokr": "https://www.guokr.com/",
    "woshipm": "https://www.woshipm.com/",
    "douban": "https://www.douban.com/",
    "cls": "https://www.cls.cn/",
    "wallstreetcn": "https://wallstreetcn.com/",
    "thepaper": "https://www.thepaper.cn/",
    "ptt": "https://www.ptt.cc/",
    "note": "https://note.com/",
    "velog": "https://velog.io/",
    "weibo": "https://weibo.com/",
    "xiaohongshu": "https://www.xiaohongshu.com/",
    "arxiv": "https://arxiv.org/",
    "hackernews": "https://news.ycombinator.com/",
    "producthunt": "https://www.producthunt.com/",
    "huggingface": "https://huggingface.co/",
    "mastodon": "https://mastodon.social/",
    "bsky": "https://bsky.app/",
}


def is_rsshub_url(raw_url: str | None) -> bool:
    """Return True when the URL uses the `rsshub://` scheme."""
    if not raw_url:
        return False
    return raw_url.strip().lower().startswith(RSSHUB_SCHEME_PREFIX)


def _has_unsafe_rsshub_segments(pathname: str) -> bool:
    if not pathname or "//" in pathname:
        return True
    for raw_seg in pathname.split("/"):
        if not raw_seg or raw_seg in {".", ".."}:
            return True
        decoded = unquote(raw_seg)
        if (
            decoded in {".", ".."}
            or "/" in decoded
            or "\\" in decoded
            or bool(_CONTROL_OR_BACKSLASH_RE.search(decoded))
        ):
            return True
    return False


def parse_rsshub_feed_url(raw_url: str) -> tuple[str, str, str]:
    """Validate and normalize an `rsshub://<ns>/<path>` URL.

    Returns `(canonical_url, namespace, route_path)` or raises `UnsafeURLError`.
    """
    trimmed = (raw_url or "").strip()
    if not trimmed or _CONTROL_OR_BACKSLASH_RE.search(trimmed):
        raise UnsafeURLError("Malformed rsshub:// feed URL")

    match = _RSSHUB_GRAMMAR_RE.match(trimmed)
    if not match:
        raise UnsafeURLError("Invalid rsshub:// route grammar; expected rsshub://<namespace>/<path>")

    namespace = match.group(1).lower()
    if namespace in _BLOCKED_RSSHUB_NAMESPACES:
        raise UnsafeURLError(f"Disallowed rsshub:// namespace: {namespace}")

    raw_rest = match.group(2)
    if "?" in raw_rest:
        raw_pathname, raw_query = raw_rest.split("?", 1)
    else:
        raw_pathname, raw_query = raw_rest, ""

    normalized_pathname = raw_pathname.rstrip("/")
    if not normalized_pathname or _has_unsafe_rsshub_segments(normalized_pathname):
        raise UnsafeURLError("Disallowed path traversal or empty segment in rsshub:// URL")

    first_segment = normalized_pathname.split("/", 1)[0].lower()
    if first_segment == "__internal":
        raise UnsafeURLError("Disallowed internal path in rsshub:// URL")

    if "?" in raw_rest:
        if not raw_query or _CONTROL_OR_BACKSLASH_RE.search(raw_query) or any(ch.isspace() for ch in raw_query):
            raise UnsafeURLError("Invalid query string in rsshub:// URL")
        normalized_query = f"?{raw_query}"
    else:
        normalized_query = ""

    route_path = f"/{namespace}/{normalized_pathname}{normalized_query}"
    canonical_url = f"{RSSHUB_SCHEME_PREFIX}{namespace}/{normalized_pathname}{normalized_query}"
    return canonical_url, namespace, route_path


def canonicalize_feed_url(raw_url: str, *, resolve_dns: bool = False) -> tuple[str, str]:
    """Canonicalize either a safe public `http(s)://` feed URL or a strict `rsshub://<ns>/<path>` URL.

    Returns `(canonical_feed_url, sha256_hash)`. Raises `UnsafeURLError` on invalid/SSRF URLs.
    """
    trimmed = (raw_url or "").strip()
    if is_rsshub_url(trimmed):
        canonical, _namespace, _route_path = parse_rsshub_feed_url(trimmed)
        digest = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
        return canonical, digest

    safe_url = validate_safe_public_url(trimmed, resolve_dns=resolve_dns)
    return canonicalize_url(safe_url)


def rsshub_raw_r2_key(canonical_rsshub_url: str) -> str:
    """Return the R2 key where `RssIngestionWorkflow` stages raw RSSHub XML before internal poll."""
    digest = hashlib.sha256(canonical_rsshub_url.lower().encode("utf-8")).hexdigest()
    return f"{RSSHUB_RAW_R2_CACHE_PREFIX}{digest}.xml"


def resolve_rsshub_site_url(canonical_rsshub_url: str) -> str:
    """Return a canonical HTTPS site origin for known RSSHub namespaces (empty string if unknown)."""
    if not is_rsshub_url(canonical_rsshub_url):
        return ""
    try:
        _canonical, namespace, _route_path = parse_rsshub_feed_url(canonical_rsshub_url)
    except UnsafeURLError:
        return ""
    return RSSHUB_NAMESPACE_SITE_URLS.get(namespace, "")
