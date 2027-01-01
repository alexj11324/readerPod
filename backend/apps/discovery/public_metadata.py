"""URL and identity checks shared by public catalog projections."""

import re
from urllib.parse import unquote, urlsplit

from apps.discovery.models import DiscoverySource
from apps.discovery.registry import (
    _PLAIN_ASCII_HOST_RE,
    is_valid_normalized_publisher_domain,
)
from apps.extraction.security import _remove_dot_segments

# Single-source verified first-party publisher host aliases (parity-tested with
# infra/workers/article-address.ts). Never rewrite canonical URLs in place; use
# this strictly for first-party host authority.
VERIFIED_PUBLISHER_HOST_ALIASES: dict[str, str] = {
    "bbc.co.uk": "bbc.com",
    "news.bbc.co.uk": "bbc.com",
    "edition.cnn.com": "cnn.com",
    "amp.cnn.com": "cnn.com",
    "uk.reuters.com": "reuters.com",
    "ca.reuters.com": "reuters.com",
    "vitalik.eth.limo": "vitalik.ca",
}

# Shared multi-tenant hosting roots must never grant first-party authority over
# arbitrary tenant subdomains.
SHARED_MULTI_TENANT_HOSTS: frozenset[str] = frozenset(
    {
        "substack.com",
        "medium.com",
        "github.io",
        "wordpress.com",
        "blogspot.com",
        "ghost.io",
        "beehiiv.com",
        "notion.site",
        "pages.dev",
        "vercel.app",
        "netlify.app",
        "feedburner.com",
    }
)

_SECOND_LEVEL_TLDS: frozenset[str] = frozenset(
    {"co", "com", "org", "net", "gov", "edu", "ac", "ne", "or"}
)
_UNSAFE_PERCENT_RE = re.compile(
    r"%(?![0-9a-f]{2})|%25|%2f|%5c|%00|%2e|%0[0-9a-f]|%1[0-9a-f]|%7f",
    re.IGNORECASE,
)
_DISALLOWED_PUBLIC_PATH_RE = re.compile(
    r"//|/(?:account|auth|admin|api|checkout|join|login|members?|paywall|preview|pricing|private|register|signin|sign-in|subscribe|subscriptions?|unlock|wp-admin)(?:/|$)",
    re.IGNORECASE,
)


def _is_bare_public_suffix(host: str) -> bool:
    labels = host.split(".")
    return len(labels) < 2 or (
        len(labels) == 2 and len(labels[1]) == 2 and labels[0] in _SECOND_LEVEL_TLDS
    )


def _has_safe_public_path_encoding(path: str) -> bool:
    if "%" in path:
        if _UNSAFE_PERCENT_RE.search(path):
            return False
        try:
            decoded = unquote(path, errors="strict")
        except UnicodeDecodeError:
            return False
        if any(ord(ch) < 32 or ord(ch) == 127 or ch in ("?", "#", "\\") for ch in decoded):
            return False
        if "/." in decoded and _remove_dot_segments(decoded) != decoded:
            return False
        if _DISALLOWED_PUBLIC_PATH_RE.search(decoded):
            return False
    if _DISALLOWED_PUBLIC_PATH_RE.search(path):
        return False
    return True


def publisher_domain(raw: str) -> str:
    """Domains are stored both with and without www. A URL here is never a domain."""
    if not raw or not _PLAIN_ASCII_HOST_RE.fullmatch(raw):
        return ""
    lower = raw.lower()
    normalized = lower[4:] if lower.startswith("www.") else lower
    if normalized.endswith(".") or not is_valid_normalized_publisher_domain(normalized):
        return ""
    return normalized


def canonical_publisher_domain(raw: str) -> str:
    """Resolve verified first-party host aliases without altering canonical URLs."""
    normalized = publisher_domain(raw)
    if not normalized:
        return ""
    return VERIFIED_PUBLISHER_HOST_ALIASES.get(normalized, normalized)


def first_party_host_matches(article_host_raw: str, publisher_domain_raw: str) -> bool:
    """Return True when article_host belongs to publisher_domain via exact match,
    verified host alias, or a safe non-shared first-party subdomain."""
    article_host = publisher_domain(article_host_raw)
    base_domain = publisher_domain(publisher_domain_raw)
    if not article_host or not base_domain:
        return False
    article_canonical = VERIFIED_PUBLISHER_HOST_ALIASES.get(article_host, article_host)
    domain_canonical = VERIFIED_PUBLISHER_HOST_ALIASES.get(base_domain, base_domain)
    if article_canonical == domain_canonical:
        return True
    if (
        base_domain in SHARED_MULTI_TENANT_HOSTS
        or domain_canonical in SHARED_MULTI_TENANT_HOSTS
        or _is_bare_public_suffix(base_domain)
        or _is_bare_public_suffix(domain_canonical)
    ):
        return False
    return article_canonical.endswith(f".{domain_canonical}") or article_host.endswith(
        f".{base_domain}"
    )


def public_host(url: str) -> str:
    # Reject credentials and query strings before canonicalization can discard them.
    if (
        not url
        or len(url) > 2048
        or not url.startswith("https://")
        or any(c in url for c in ("?", "#", "\\"))
        or any(c.isspace() or ord(c) < 32 for c in url)
    ):
        return ""
    try:
        parts = urlsplit(url)
        host = parts.hostname
        if parts.scheme != "https" or not host or parts.netloc != host:
            return ""
        path = parts.path
        if not path or (path != "/" and path.endswith("/")):
            return ""
        if "/." in path and _remove_dot_segments(path) != path:
            return ""
        if not _has_safe_public_path_encoding(path):
            return ""
        if (
            host in {"localhost", "localhost.localdomain"}
            or host.endswith(".local")
            or host.endswith(".internal")
        ):
            return ""
        return publisher_domain(host)
    except ValueError:
        return ""


def feed_identity_key(raw_url: str) -> str:
    try:
        parsed = urlsplit((raw_url or "").strip())
    except ValueError:
        return ""
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return ""
    host = parsed.hostname.lower().removeprefix("www.")
    path = parsed.path.rstrip("/").lower()
    return f"{host}{path}"


def directory_feed_key(raw_url: str) -> str:
    """Positive byline binding, not the broader veto/overlap key above."""
    try:
        value = urlsplit((raw_url or "").strip())
        if (
            value.scheme not in {"http", "https"} or not value.hostname
            or value.username is not None or value.password is not None
        ):
            return ""
        port = value.port
        default_port = 443 if value.scheme == "https" else 80
        host = value.hostname.lower()
        if ":" in host:
            host = f"[{host}]"
        suffix = "" if port is None or port == default_port else f":{port}"
        path = value.path.rstrip("/") or "/"
        return f"{value.scheme}://{host}{suffix}{path}" + (f"?{value.query}" if value.query else "")
    except ValueError:
        return ""


def adapter_for_source_fields(source_kind: str, feed_url: str) -> str:
    if source_kind == DiscoverySource.SourceKind.HN_API:
        host = urlsplit(feed_url).hostname or ""
        return "hn_algolia" if host.lower() == "hn.algolia.com" else "hn_api"
    if source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
        return "apple_podcasts_episodes"
    if source_kind == DiscoverySource.SourceKind.X_RANKING_FEED:
        return "xworkmind_ranking"
    return "rss"


def adapter_for_source(source: DiscoverySource) -> str:
    return adapter_for_source_fields(source.source_kind, source.feed_url)
