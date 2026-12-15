"""URL and identity checks shared by public catalog projections."""

from urllib.parse import urlsplit

from apps.discovery.registry import is_valid_publisher_domain, normalize_domain
from apps.extraction.security import assert_safe_public_url


def publisher_domain(raw: str) -> str:
    """Domains are stored both with and without www. A URL here is never a domain."""
    normalized = normalize_domain(raw)
    if raw.lower() not in {normalized, "www." + normalized} or not is_valid_publisher_domain(raw):
        return ""
    return normalized


def public_host(url: str) -> str:
    # Reject credentials and query strings before canonicalization can discard them.
    if not url or len(url) > 2048 or any(c in url for c in ("?", "#", "\\")):
        return ""
    try:
        parts = urlsplit(url)
        if parts.scheme != "https" or not parts.hostname or parts.netloc != parts.hostname:
            return ""
        if any(c.isspace() or ord(c) < 32 for c in url) or assert_safe_public_url(url) != url:
            return ""
        return publisher_domain(parts.hostname)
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
