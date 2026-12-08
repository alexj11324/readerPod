import hashlib
import ipaddress
import os
import socket
from collections.abc import Iterable
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS: frozenset[str] = frozenset(
    {
        "washingtonpost.com",
        "wsj.com",
    }
)

TRACKING_PARAMS = {
    "fbclid",
    "gclid",
    "mc_cid",
    "mc_eid",
    "ref",
    "ref_src",
    "s",
    "si",
    "spm",
}


class UnsafeURLError(ValueError):
    """Raised when a URL fails scheme, host, or SSRF validation."""


def canonicalize_url(raw_url: str) -> tuple[str, str]:
    """Normalize a URL, strip known tracking parameters, and return (canonical_url, sha256_hash)."""
    parsed = urlsplit(raw_url.strip())
    scheme = parsed.scheme.lower()
    if scheme not in {"http", "https"}:
        raise UnsafeURLError(f"Unsupported URL scheme: {scheme or '<empty>'}")
    if not parsed.hostname:
        raise UnsafeURLError("URL missing hostname")

    host = parsed.hostname.lower()
    port = f":{parsed.port}" if parsed.port and not ((scheme == "http" and parsed.port == 80) or (scheme == "https" and parsed.port == 443)) else ""
    path = parsed.path or "/"
    if path != "/" and path.endswith("/"):
        path = path.rstrip("/")

    filtered_query = [
        (k, v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=False)
        if not (k.lower().startswith("utm_") or k.lower() in TRACKING_PARAMS)
    ]
    filtered_query.sort()
    query = urlencode(filtered_query, doseq=True)

    canonical = urlunsplit((scheme, f"{host}{port}", path, query, ""))
    url_hash = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
    return canonical, url_hash


def assert_safe_public_url(raw_url: str, resolve_dns: bool = False) -> str:
    """Block loopback, private, link-local, multicast, and reserved IP targets (SSRF guard)."""
    canonical, _ = canonicalize_url(raw_url)
    host = urlsplit(canonical).hostname or ""

    if host in {"localhost", "localhost.localdomain"} or host.endswith(".local") or host.endswith(".internal"):
        raise UnsafeURLError(f"Blocked internal hostname: {host}")

    # Direct IP literal check
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        ip = None

    if ip is not None:
        if _is_disallowed_ip(ip):
            raise UnsafeURLError(f"Blocked non-public IP address: {host}")
        return canonical

    if resolve_dns:
        try:
            infos = socket.getaddrinfo(host, None)
        except socket.gaierror as exc:
            raise UnsafeURLError(f"Failed to resolve host: {host}") from exc
        for info in infos:
            addr = info[4][0]
            ip = ipaddress.ip_address(addr)
            if _is_disallowed_ip(ip):
                raise UnsafeURLError(f"Host {host} resolved to non-public IP: {addr}")

    return canonical


def _is_disallowed_ip(ip: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    return (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    )


def detect_source_type(canonical_url: str) -> str:
    """Classify a canonical URL into ReaderPod's P0 source_type taxonomy (ADR 0005)."""
    parsed = urlsplit(canonical_url)
    host = (parsed.hostname or "").lower()
    path = parsed.path.lower()

    if host in {"x.com", "www.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"}:
        if "/article/" in path or "/i/articles/" in path:
            return "x_article"
        return "x_post"
    if host == "mp.weixin.qq.com":
        return "wechat"
    if host in {"youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"}:
        return "youtube"
    if host in {"podcasts.apple.com", "open.spotify.com"} and ("/episode/" in path or "/podcast/" in path):
        return "podcast"
    return "web"


def _normalize_domain_or_host(url_or_host: str) -> str:
    """Extract a normalized lowercase hostname without trailing dot from a URL or bare host."""
    raw = (url_or_host or "").strip()
    if not raw:
        return ""
    if "://" in raw:
        host = urlsplit(raw).hostname or ""
    else:
        host = urlsplit(f"https://{raw.lstrip('.')}").hostname or ""
    return host.rstrip(".").lower()


def get_extraction_blocklist_domains(extra_domains: Iterable[str] | None = None) -> frozenset[str]:
    """Return the active set of blocklisted apex domains (defaults + EXTRACTION_BLOCKLIST_EXTRA + extra_domains)."""
    domains = set(DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS)

    env_extra = os.environ.get("EXTRACTION_BLOCKLIST_EXTRA", "")
    if env_extra:
        for entry in env_extra.split(","):
            normalized = _normalize_domain_or_host(entry)
            if normalized:
                domains.add(normalized)

    if extra_domains:
        for entry in extra_domains:
            normalized = _normalize_domain_or_host(entry)
            if normalized:
                domains.add(normalized)

    return frozenset(domains)


def is_blocklisted_extraction_domain(
    url_or_host: str,
    extra_domains: set[str] | None = None,
) -> bool:
    """Return True if url_or_host matches any blocklisted domain (apex or subdomain).

    Matches exact apex (e.g. ``wsj.com``) and subdomains (e.g. ``www.wsj.com``,
    ``blogs.wsj.com``), while rejecting suffix collisions like ``notwsj.com``.
    """
    host = _normalize_domain_or_host(url_or_host)
    if not host:
        return False

    blocklist = get_extraction_blocklist_domains(extra_domains=extra_domains)
    return any(host == domain or host.endswith(f".{domain}") for domain in blocklist)
