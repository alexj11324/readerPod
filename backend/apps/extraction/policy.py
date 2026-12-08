"""Extraction domain policy: Known Paywalled Publishers, Paywall Allowlist, and Admin Blocklist.

Implements ADR 0004 (Paywall Allowlist Policy):
- Open/free sites proceed through normal lawful extraction (`Readability -> Exa -> Firecrawl -> Apify`).
- Curated known paywalled publishers (`KNOWN_PAYWALLED_DOMAINS`) are NOT scraped unless explicitly
  present in `PAYWALL_ALLOWLIST_DOMAINS` (configurable via env var, defaulting to `nytimes.com`).
- Non-allowlisted paywalled publishers short-circuit cleanly to `paywall_handoff` without invoking
  managed scraping providers (Firecrawl, Exa Contents, Apify).
- Explicit admin blocklist overrides (`EXTRACTION_DOMAIN_BLOCKLIST` / legacy `EXTRACTION_BLOCKLIST_EXTRA`)
  remain supported and take highest precedence (`DOMAIN_BLOCKLISTED`).
"""

from __future__ import annotations

import os
from collections.abc import Iterable
from dataclasses import dataclass
from typing import Literal
from urllib.parse import urlsplit

KNOWN_PAYWALLED_DOMAINS: frozenset[str] = frozenset(
    {
        "wsj.com",
        "washingtonpost.com",
        "ft.com",
        "economist.com",
        "bloomberg.com",
        "barrons.com",
        "theathletic.com",
        "theinformation.com",
        "newyorker.com",
        "theatlantic.com",
        "wired.com",
        "hbr.org",
        "stratechery.com",
        "nytimes.com",
        "scmp.com",
        "nikkei.com",
        "caixin.com",
    }
)

DEFAULT_PAYWALL_ALLOWLIST_DOMAINS: frozenset[str] = frozenset({"nytimes.com"})
PAYWALL_ALLOWLIST_DOMAINS: tuple[str, ...] = ("nytimes.com",)

# Explicit admin blocklist is empty by default; paywalled publishers are governed by
# KNOWN_PAYWALLED_DOMAINS + PAYWALL_ALLOWLIST_DOMAINS unless explicitly blocklisted via env.
DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS: frozenset[str] = frozenset()

PUBLISHER_DISPLAY_NAMES: dict[str, str] = {
    "wsj.com": "The Wall Street Journal",
    "washingtonpost.com": "The Washington Post",
    "ft.com": "Financial Times",
    "economist.com": "The Economist",
    "bloomberg.com": "Bloomberg",
    "barrons.com": "Barron's",
    "theathletic.com": "The Athletic",
    "theinformation.com": "The Information",
    "newyorker.com": "The New Yorker",
    "theatlantic.com": "The Atlantic",
    "wired.com": "WIRED",
    "hbr.org": "Harvard Business Review",
    "stratechery.com": "Stratechery",
    "nytimes.com": "The New York Times",
    "scmp.com": "South China Morning Post",
    "nikkei.com": "Nikkei Asia",
    "caixin.com": "Caixin",
}

PolicyDecisionKind = Literal["blocklisted", "paywall_handoff", "allowlisted_paywall", "open"]
PaywallPolicyLabel = Literal["domain_blocklisted", "allowlist_handoff", "allowlisted", "open_web"]


@dataclass(frozen=True)
class ExtractionPolicyDecision:
    """Resolved extraction policy for a URL or hostname."""

    decision: PolicyDecisionKind
    domain: str
    is_known_paywalled: bool
    is_paywall_allowlisted: bool
    is_blocklisted: bool
    paywall_policy: PaywallPolicyLabel
    should_scrape: bool
    matched_publisher_domain: str | None = None


def normalize_domain_or_host(url_or_host: str) -> str:
    """Extract a normalized lowercase hostname without trailing dot from a URL or bare host."""
    raw = (url_or_host or "").strip()
    if not raw:
        return ""
    if "://" in raw:
        host = urlsplit(raw).hostname or ""
    else:
        host = urlsplit(f"https://{raw.lstrip('.')}").hostname or ""
    return host.rstrip(".").lower()


def _normalize_configured_apex(entry: str) -> str:
    host = normalize_domain_or_host(entry)
    if host.startswith("www."):
        host = host[4:]
    return host


def _parse_csv_domains(raw_csv: str) -> set[str]:
    result: set[str] = set()
    for part in raw_csv.split(","):
        normalized = _normalize_configured_apex(part)
        if normalized:
            result.add(normalized)
    return result


def _match_domain(host: str, domain_set: Iterable[str]) -> str | None:
    """Return the matched apex domain if host equals it or is a subdomain of it."""
    if not host:
        return None
    for domain in domain_set:
        if host == domain or host.endswith(f".{domain}"):
            return domain
    return None


def get_extraction_blocklist_domains(extra_domains: Iterable[str] | None = None) -> frozenset[str]:
    """Return active explicit admin blocklist domains.

    Reads ``EXTRACTION_DOMAIN_BLOCKLIST`` and legacy ``EXTRACTION_BLOCKLIST_EXTRA``,
    unioned with any caller-supplied ``extra_domains``.
    """
    domains = set(DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS)

    for env_key in ("EXTRACTION_DOMAIN_BLOCKLIST", "EXTRACTION_BLOCKLIST_EXTRA"):
        raw = os.environ.get(env_key, "")
        if raw:
            domains.update(_parse_csv_domains(raw))

    if extra_domains:
        for entry in extra_domains:
            normalized = _normalize_configured_apex(entry)
            if normalized:
                domains.add(normalized)

    return frozenset(domains)


def get_paywall_allowlist_domains(allowlist_override: Iterable[str] | None = None) -> frozenset[str]:
    """Return active paywall allowlist domains (defaults to ``nytimes.com``)."""
    if allowlist_override is not None:
        return frozenset(
            normalized
            for entry in allowlist_override
            if (normalized := _normalize_configured_apex(entry))
        )

    raw = os.environ.get("PAYWALL_ALLOWLIST_DOMAINS")
    if raw is None:
        return DEFAULT_PAYWALL_ALLOWLIST_DOMAINS
    return frozenset(_parse_csv_domains(raw))


def is_blocklisted_extraction_domain(
    url_or_host: str,
    extra_domains: Iterable[str] | None = None,
) -> bool:
    """Return True if url_or_host matches an explicitly blocklisted domain (apex or subdomain)."""
    host = normalize_domain_or_host(url_or_host)
    if not host:
        return False
    blocklist = get_extraction_blocklist_domains(extra_domains=extra_domains)
    return _match_domain(host, blocklist) is not None


def is_known_paywalled_domain(url_or_host: str) -> bool:
    """Return True if url_or_host belongs to a curated known paywalled publisher."""
    host = normalize_domain_or_host(url_or_host)
    return _match_domain(host, KNOWN_PAYWALLED_DOMAINS) is not None


def is_paywall_allowlisted_domain(
    url_or_host: str,
    allowlist_override: Iterable[str] | None = None,
) -> bool:
    """Return True if url_or_host is explicitly allowlisted for paywalled publisher extraction."""
    host = normalize_domain_or_host(url_or_host)
    allowlist = get_paywall_allowlist_domains(allowlist_override=allowlist_override)
    return _match_domain(host, allowlist) is not None


def evaluate_extraction_policy(
    url_or_host: str,
    *,
    extra_blocklist: Iterable[str] | None = None,
    allowlist_override: Iterable[str] | None = None,
) -> ExtractionPolicyDecision:
    """Evaluate the full extraction policy for a URL or hostname."""
    host = normalize_domain_or_host(url_or_host)
    matched_paywall = _match_domain(host, KNOWN_PAYWALLED_DOMAINS)
    is_known_paywalled = matched_paywall is not None

    blocklist = get_extraction_blocklist_domains(extra_domains=extra_blocklist)
    matched_block = _match_domain(host, blocklist)
    if matched_block is not None:
        return ExtractionPolicyDecision(
            decision="blocklisted",
            domain=host,
            is_known_paywalled=is_known_paywalled,
            is_paywall_allowlisted=False,
            is_blocklisted=True,
            paywall_policy="domain_blocklisted",
            should_scrape=False,
            matched_publisher_domain=matched_block,
        )

    if is_known_paywalled:
        allowlist = get_paywall_allowlist_domains(allowlist_override=allowlist_override)
        if _match_domain(host, allowlist) is not None:
            return ExtractionPolicyDecision(
                decision="allowlisted_paywall",
                domain=host,
                is_known_paywalled=True,
                is_paywall_allowlisted=True,
                is_blocklisted=False,
                paywall_policy="allowlisted",
                should_scrape=True,
                matched_publisher_domain=matched_paywall,
            )
        return ExtractionPolicyDecision(
            decision="paywall_handoff",
            domain=host,
            is_known_paywalled=True,
            is_paywall_allowlisted=False,
            is_blocklisted=False,
            paywall_policy="allowlist_handoff",
            should_scrape=False,
            matched_publisher_domain=matched_paywall,
        )

    return ExtractionPolicyDecision(
        decision="open",
        domain=host,
        is_known_paywalled=False,
        is_paywall_allowlisted=False,
        is_blocklisted=False,
        paywall_policy="open_web",
        should_scrape=True,
        matched_publisher_domain=None,
    )
