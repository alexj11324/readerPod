"""Apply the approved owner paywall projection and independent extraction safety blocks."""

from __future__ import annotations

import os
from collections.abc import Iterable
from dataclasses import dataclass
from typing import Literal
from urllib.parse import urlsplit

from apps.discovery.metadata_policy import discover_owner_paywall_held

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

PolicyDecisionKind = Literal["blocklisted", "paywall_handoff", "open"]
PaywallPolicyLabel = Literal["domain_blocklisted", "owner_paywall", "open_web"]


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


def evaluate_extraction_policy(
    url_or_host: str,
    *,
    extra_blocklist: Iterable[str] | None = None,
) -> ExtractionPolicyDecision:
    """Evaluate the full extraction policy for a URL or hostname."""
    host = normalize_domain_or_host(url_or_host)
    is_known_paywalled = discover_owner_paywall_held(host)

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
        return ExtractionPolicyDecision(
            decision="paywall_handoff",
            domain=host,
            is_known_paywalled=True,
            is_paywall_allowlisted=False,
            is_blocklisted=False,
            paywall_policy="owner_paywall",
            should_scrape=False,
            matched_publisher_domain=host.removeprefix("www."),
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
