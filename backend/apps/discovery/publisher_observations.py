"""Non-serving publisher metadata intake. No router, grant issuer or provider."""

from __future__ import annotations

import hashlib
from collections.abc import Callable
from datetime import datetime
from typing import Literal
from uuid import UUID

from django.db import transaction
from django.utils import timezone
from pydantic import BaseModel, ConfigDict, Field

from apps.discovery.author_arrivals import _public_path_host
from apps.discovery.metadata_policy import DISCOVER_OWNER_PAYWALL_DOMAINS
from apps.discovery.models import CatalogItem, DiscoverySource
from apps.discovery.public_metadata import feed_identity_key, public_host, publisher_domain
from apps.discovery.registry import is_substack_host
from apps.discovery.service import _upsert_public_catalog_item
from apps.extraction.security import (
    canonicalize_url,
    get_extraction_blocklist_domains,
)
from apps.library.models import CanonicalArticle


class PublisherScope(BaseModel):
    """The trusted owner issues the generation. The batch cannot authorize itself."""

    model_config = ConfigDict(extra="forbid", frozen=True)
    source_id: UUID
    revision: str = Field(pattern=r"^[0-9a-f]{64}$")
    feed_url: str = Field(max_length=2048)
    domain: str = Field(max_length=253)
    display_scope: Literal["metadata_only", "metadata_and_excerpt", "public_full_authorized"]


class _Observation(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)
    canonical_url: str = Field(max_length=2048)
    title: str = Field(min_length=4, max_length=500)
    summary: str = Field(max_length=260)
    author_name: str = Field(max_length=255)
    published_at: datetime | None


class _Page(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)
    scope: PublisherScope
    items: list[_Observation] = Field(min_length=1, max_length=25)


class PublisherReceipt(BaseModel):
    digest: str
    source_id: UUID
    revision: str
    received: int


@transaction.atomic
def observe_publisher_metadata(
    raw: bytes,
    *,
    authority: Callable[[DiscoverySource], PublisherScope | None],
) -> PublisherReceipt:
    """Validate current enrollment inside the write boundary on every retry.

    Authority is a transaction-local, non-network capability; it must also
    intersect verified directory aliases, restrictive channels and revocations.
    This project has no production issuer yet. Never adapt the sample ledger.
    """
    if len(raw) > 512_000:
        raise ValueError("publisher_metadata_oversize")
    page = _Page.model_validate_json(raw)
    scope = page.scope
    source = DiscoverySource.objects.select_for_update().filter(
        pk=scope.source_id,
        is_active=True,
        is_withdrawn=False,
        feed_verified_at__isnull=False,
        feed_url=scope.feed_url,
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category__in=[
            DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
            DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        ],
        display_scope=scope.display_scope,
    ).first()
    denied = get_extraction_blocklist_domains() | DISCOVER_OWNER_PAYWALL_DOMAINS
    if (
        not source or not scope.domain or publisher_domain(source.site_domain) != scope.domain
        or public_host(source.feed_url.removesuffix("/")) != scope.domain
        or is_substack_host(source.feed_url)
        or any(scope.domain == d or scope.domain.endswith("." + d) for d in denied)
        or authority(source) != scope
    ):
        raise ValueError("publisher_authority_changed")
    now = timezone.now()
    seen: set[str] = set()
    for row in page.items:
        url = row.canonical_url
        if (
            _public_path_host(url) != scope.domain or feed_identity_key(url) == feed_identity_key(scope.feed_url)
            or url in seen or not row.title.strip() or "\x00" in row.title + row.summary + row.author_name
            or (row.summary and scope.display_scope == DiscoverySource.DisplayScope.METADATA_ONLY)
            or (row.published_at and (timezone.is_naive(row.published_at) or row.published_at > now))
        ):
            raise ValueError("publisher_metadata_unverified")
        seen.add(url)
        _, url_hash = canonicalize_url(url)
        # Existing decisions, grant, attribution and editorial content never
        # belong to an arrival. Their current state is revisited by the sweep.
        if CatalogItem.objects.filter(url_hash=url_hash).exists():
            continue
        _upsert_public_catalog_item(
            raw_url=url, title=row.title, summary=row.summary,
            authors=[row.author_name] if row.author_name else [],
            source=source, published_at=row.published_at, word_count=0,
            article_access_state=CanonicalArticle.AccessState.METADATA_ONLY,
            fill_missing_metadata=False,
            initial_rights_basis="publisher_observation_metadata_only",
            initial_triage=CatalogItem.TriageAction.UNCERTAIN,
        )
    return PublisherReceipt(
        digest=hashlib.sha256(raw).hexdigest(), source_id=scope.source_id,
        revision=scope.revision, received=len(page.items),
    )
