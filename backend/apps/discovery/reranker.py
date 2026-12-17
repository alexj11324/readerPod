"""Discover V2 ranking utilities.

The legacy Google Ranking API / embedding-vector reranker was removed in favor of
TypeSafe Jev plus deterministic SQL rules. This module intentionally contains only
provider-neutral ordering helpers used by the Discover V2 pipeline.
"""

from __future__ import annotations

from collections.abc import Sequence
from typing import Any

from apps.discovery.models import CatalogItem

DEFAULT_MAX_PER_PUBLISHER = 2


def apply_publisher_diversity_cap(
    candidates: Sequence[tuple[CatalogItem, dict[str, Any]]],
    *,
    limit: int | None = None,
    max_per_publisher: int = DEFAULT_MAX_PER_PUBLISHER,
) -> list[tuple[CatalogItem, dict[str, Any]]]:
    """Enforce max N items per publisher (`source_domain`) while preserving relative rank."""
    if max_per_publisher <= 0:
        return list(candidates[:limit]) if limit is not None else list(candidates)

    publisher_counts: dict[str, int] = {}
    selected: list[tuple[CatalogItem, dict[str, Any]]] = []
    seen_ids: set[Any] = set()

    for item, reason in candidates:
        if item.id in seen_ids:
            continue
        domain = (item.source_domain or "").strip().lower()
        if domain and publisher_counts.get(domain, 0) >= max_per_publisher:
            continue
        seen_ids.add(item.id)
        if domain:
            publisher_counts[domain] = publisher_counts.get(domain, 0) + 1
        selected.append((item, reason))
        if limit is not None and len(selected) >= limit:
            break
    return selected
