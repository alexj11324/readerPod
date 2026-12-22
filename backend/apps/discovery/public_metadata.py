"""URL and identity checks shared by public catalog projections."""

from urllib.parse import urlsplit

from apps.discovery.models import DiscoverySource
from apps.discovery.registry import (
    _PLAIN_ASCII_HOST_RE,
    is_valid_normalized_publisher_domain,
)
from apps.extraction.security import _remove_dot_segments


def publisher_domain(raw: str) -> str:
    """Domains are stored both with and without www. A URL here is never a domain."""
    if not raw or not _PLAIN_ASCII_HOST_RE.fullmatch(raw):
        return ""
    lower = raw.lower()
    normalized = lower[4:] if lower.startswith("www.") else lower
    if normalized.endswith(".") or not is_valid_normalized_publisher_domain(normalized):
        return ""
    return normalized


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


def adapter_for_source(source: DiscoverySource) -> str:
    if source.source_kind == DiscoverySource.SourceKind.HN_API:
        host = urlsplit(source.feed_url).hostname or ""
        return "hn_algolia" if host.lower() == "hn.algolia.com" else "hn_api"
    if source.source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
        return "apple_podcasts_episodes"
    if source.source_kind == DiscoverySource.SourceKind.X_RANKING_FEED:
        return "xworkmind_ranking"
    return "rss"
