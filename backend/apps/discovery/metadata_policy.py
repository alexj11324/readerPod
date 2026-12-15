"""Projected Discover owner paywall policy, independent of extraction.

The prelaunch version is the approved empty reset. After database approval is
mounted, this build artifact may only be generated from that authority.
"""

import json
import re
from pathlib import Path
from urllib.parse import urlsplit

from django.db.models import Q, QuerySet

_DOMAIN = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")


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


def discover_owner_paywall_held(url_or_host: str) -> bool:
    try:
        parsed = urlsplit(url_or_host if "://" in url_or_host else f"//{url_or_host}")
        host = (parsed.hostname or "").lower().removesuffix(".")
    except ValueError:
        return False
    return any(host == domain or host.endswith(f".{domain}") for domain in DISCOVER_OWNER_PAYWALL_DOMAINS)


def exclude_owner_paywall_domains(rows: QuerySet) -> QuerySet:
    """One projection applies to SQL recall too, before any rank/page limit."""
    for domain in sorted(DISCOVER_OWNER_PAYWALL_DOMAINS):
        host = re.escape(domain)
        rows = rows.exclude(
            Q(source_domain__iexact=domain)
            | Q(source_domain__iendswith=f".{domain}")
            | Q(source__site_domain__iexact=domain)
            | Q(source__site_domain__iendswith=f".{domain}")
            | Q(article__source_domain__iexact=domain)
            | Q(article__source_domain__iendswith=f".{domain}")
            | Q(canonical_url__iregex=rf"^https?://(?:[^./:@?#]+\.)*{host}(?:\.?(?:[/:?#]|$))")
        )
    return rows
