import hashlib
import ipaddress
import re
import socket
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from apps.extraction.policy import (
    DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS,
    DEFAULT_PAYWALL_ALLOWLIST_DOMAINS,
    KNOWN_PAYWALLED_DOMAINS,
    PAYWALL_ALLOWLIST_DOMAINS,
    ExtractionPolicyDecision,
    evaluate_extraction_policy,
    get_extraction_blocklist_domains,
    get_paywall_allowlist_domains,
    is_blocklisted_extraction_domain,
    is_known_paywalled_domain,
    is_paywall_allowlisted_domain,
)

TRACKING_PARAMS = {
    "fbclid",
    "gclid",
    "lrh",
    "refid",
    "mc_cid",
    "mc_eid",
    "ref",
    "ref_src",
    "s",
    "si",
    "spm",
    # Verified feed/share attribution parameters (parity with infra/workers/article-identity.ts)
    "maca",
    "smid",
    "ocid",
    "taid",
    "link_source",
    "pk_campaign",
    "pk_kwd",
    # Share/gift tokens stripped so aggregator/shared links canonicalize to clean public URLs
    # (never forward gift tokens to bypass paywalls).
    "unlocked_article_code",
    "accesstoken",
    "view_token",
    "gift_code",
}

_BBC_HOST_RE = re.compile(r"^(?:www\.)?bbc\.(?:co\.uk|com)$", re.IGNORECASE)
_BBC_ARTICLE_PATH_RE = re.compile(
    r"^/(?:news|weather|sport|business|innovation|culture|arts|travel|earth|future|worklife)"
    r"(?:/[a-z0-9-]+)*/(?:articles?|resources)/[a-z0-9][a-z0-9-]*$"
    r"|^/(?:news|sport)/[a-z][a-z0-9-]*-\d{6,}$",
    re.IGNORECASE,
)
_BBC_PREVIEW_PATH_RE = re.compile(r"/preview(?:/|$)", re.IGNORECASE)


def _is_bbc_news_rss_attribution(
    scheme: str,
    host: str,
    port: str,
    username: str | None,
    password: str | None,
    path: str,
    raw_query_pairs: list[tuple[str, str]],
) -> bool:
    """Mirror infra/workers/article-identity.ts isBbcNewsRssAttribution."""
    if (
        scheme != "https"
        or port
        or username
        or password
        or not _BBC_HOST_RE.match(host)
        or _BBC_PREVIEW_PATH_RE.search(path)
        or not _BBC_ARTICLE_PATH_RE.match(path)
    ):
        return False
    if len(raw_query_pairs) != 2:
        return False
    params = dict(raw_query_pairs)
    return params.get("at_medium") == "RSS" and params.get("at_campaign") == "rss"


class UnsafeURLError(ValueError):
    """Raised when a URL fails scheme, host, or SSRF validation."""


def _remove_dot_segments(path: str) -> str:
    """RFC 3986 dot-segment removal that preserves significant repeated slashes."""
    remaining = path
    output = ""
    while remaining:
        if remaining.startswith("../"):
            remaining = remaining[3:]
        elif remaining.startswith("./"):
            remaining = remaining[2:]
        elif remaining.startswith("/./"):
            remaining = "/" + remaining[3:]
        elif remaining == "/.":
            remaining = "/"
        elif remaining.startswith("/../"):
            remaining = "/" + remaining[4:]
            output = output.rsplit("/", 1)[0]
        elif remaining == "/..":
            remaining = "/"
            output = output.rsplit("/", 1)[0]
        elif remaining in {".", ".."}:
            remaining = ""
        else:
            if remaining.startswith("/"):
                first = "/" + remaining[1:].split("/", 1)[0]
            else:
                first = remaining.split("/", 1)[0]
            output += first
            remaining = remaining[len(first) :]
    return output or "/"


def canonicalize_url(raw_url: str) -> tuple[str, str]:
    """Normalize a URL, strip known tracking parameters, and return (canonical_url, sha256_hash)."""
    try:
        parsed = urlsplit(raw_url.strip())
    except ValueError as exc:
        raise UnsafeURLError(f"Malformed URL: {exc}") from exc
    scheme = parsed.scheme.lower()
    if scheme not in {"http", "https"}:
        raise UnsafeURLError(f"Unsupported URL scheme: {scheme or '<empty>'}")
    if not parsed.hostname:
        raise UnsafeURLError("URL missing hostname")

    try:
        parsed_port = parsed.port
    except ValueError as exc:
        raise UnsafeURLError(f"Invalid URL port: {exc}") from exc

    host = parsed.hostname.lower()
    formatted_host = f"[{host}]" if ":" in host else host
    port = (
        f":{parsed_port}"
        if parsed_port
        and not ((scheme == "http" and parsed_port == 80) or (scheme == "https" and parsed_port == 443))
        else ""
    )
    path = parsed.path or "/"
    # Match WHATWG/Edge dot-segment normalization without treating a leading "//" in the path
    # as a hostname or collapsing significant repeated slashes inside the path.
    path = _remove_dot_segments(path)
    if path != "/" and path.endswith("/"):
        path = path.rstrip("/")

    raw_query_pairs = parse_qsl(parsed.query, keep_blank_values=True)
    if _is_bbc_news_rss_attribution(
        scheme, host, port, parsed.username, parsed.password, path, raw_query_pairs
    ):
        filtered_query: list[tuple[str, str]] = []
    else:
        filtered_query = [
            (k, v)
            for k, v in parse_qsl(parsed.query, keep_blank_values=False)
            if not (k.lower().startswith("utm_") or k.lower() in TRACKING_PARAMS)
        ]
    filtered_query.sort()
    query = urlencode(filtered_query, doseq=True)

    canonical = urlunsplit((scheme, f"{formatted_host}{port}", path, query, ""))
    url_hash = hashlib.sha256(canonical.encode("utf-8")).hexdigest()
    return canonical, url_hash


def assert_safe_public_url(raw_url: str, resolve_dns: bool = False) -> str:
    """Block loopback, private, link-local, multicast, and reserved IP targets (SSRF guard)."""
    canonical, _ = canonicalize_url(raw_url)
    host = urlsplit(canonical).hostname or ""
    if "%" in host:
        raise UnsafeURLError(f"Blocked scoped IPv6 hostname: {host}")
    host_clean = host.rstrip(".")

    if (
        host_clean in {"localhost", "localhost.localdomain"}
        or host_clean.endswith(".localhost")
        or host_clean.endswith(".local")
        or host_clean.endswith(".internal")
    ):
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
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        return _is_disallowed_ip(ip.ipv4_mapped)
    return (
        not ip.is_global
        or ip.is_private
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


__all__ = [
    "DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS",
    "DEFAULT_PAYWALL_ALLOWLIST_DOMAINS",
    "ExtractionPolicyDecision",
    "KNOWN_PAYWALLED_DOMAINS",
    "PAYWALL_ALLOWLIST_DOMAINS",
    "TRACKING_PARAMS",
    "UnsafeURLError",
    "assert_safe_public_url",
    "canonicalize_url",
    "detect_source_type",
    "evaluate_extraction_policy",
    "get_extraction_blocklist_domains",
    "get_paywall_allowlist_domains",
    "is_blocklisted_extraction_domain",
    "is_known_paywalled_domain",
    "is_paywall_allowlisted_domain",
]
