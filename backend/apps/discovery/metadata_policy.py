"""Projected Discover owner paywall policy, independent of extraction.

After database approval is mounted, this build artifact may only be
generated from that authority.
"""

import json
import re
from collections.abc import Collection
from pathlib import Path
from typing import Literal
from urllib.parse import urlsplit

from django.db.models import Q, QuerySet

_DOMAIN = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")

SourcePollingDisposition = Literal["active", "withdrawn", "paused", "policy_hold"]


def validate_owner_paywall_projection(value: object) -> frozenset[str]:
    if not isinstance(value, dict) or set(value) != {"version", "domains"}:
        raise ValueError("Invalid Discover owner paywall projection")
    version, domains = value["version"], value["domains"]
    if type(version) is not int or version != 1 or not isinstance(domains, list):
        raise ValueError("Invalid Discover owner paywall projection")
    if any(not isinstance(domain, str) or len(domain) > 253 or not _DOMAIN.fullmatch(domain)
           for domain in domains) or len(set(domains)) != len(domains):
        raise ValueError("Invalid Discover owner paywall domains")
    return frozenset(domains)


DISCOVER_OWNER_PAYWALL_DOMAINS = validate_owner_paywall_projection(
    json.loads(Path(__file__).with_name("discover_owner_paywall.json").read_text(encoding="utf-8"))
)


def discover_owner_paywall_held(url_or_host: str, policy: Collection[str] | None = None) -> bool:
    domains = DISCOVER_OWNER_PAYWALL_DOMAINS if policy is None else policy
    raw = (url_or_host or "").strip()
    if not raw:
        return False
    try:
        parsed = urlsplit(raw if "://" in raw else f"//{raw}")
        host = (parsed.hostname or "").lower().removesuffix(".")
    except ValueError:
        return False
    if not host:
        return False
    return any(host == domain or host.endswith(f".{domain}") for domain in domains)


def source_polling_disposition(
    *,
    site_domain: str,
    feed_url: str,
    is_active: bool,
    is_withdrawn: bool,
    policy: Collection[str] | None = None,
) -> SourcePollingDisposition:
    """Read-only source eligibility overlay matching Worker sourcePollingDisposition.

    Durable lifecycle flags (`is_withdrawn`, `is_active`) take precedence over the
    reversible owner paywall overlay so paused or withdrawn sources are never
    mislabeled `policy_hold` or restored when paywall membership is removed.
    """
    if is_withdrawn:
        return "withdrawn"
    if not is_active:
        return "paused"
    if discover_owner_paywall_held(site_domain, policy) or discover_owner_paywall_held(feed_url, policy):
        return "policy_hold"
    return "active"


def exclude_owner_paywall_domains(rows: QuerySet, policy: Collection[str] | None = None) -> QuerySet:
    """One projection applies to SQL recall too, before any rank/page limit."""
    domains = DISCOVER_OWNER_PAYWALL_DOMAINS if policy is None else policy
    for domain in sorted(domains):
        host = re.escape(domain)
        rows = rows.exclude(
            Q(source_domain__iexact=domain)
            | Q(source_domain__iendswith=f".{domain}")
            | Q(source__site_domain__iexact=domain)
            | Q(source__site_domain__iendswith=f".{domain}")
            | Q(source__feed_url__iregex=rf"^https?://(?:[^./:@?#]+\.)*{host}(?:\.?(?:[/:?#]|$))")
            | Q(article__source_domain__iexact=domain)
            | Q(article__source_domain__iendswith=f".{domain}")
            | Q(canonical_url__iregex=rf"^https?://(?:[^./:@?#]+\.)*{host}(?:\.?(?:[/:?#]|$))")
        )
    return rows
