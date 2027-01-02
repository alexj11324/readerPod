"""Held policy oracle only; a BodyWitness is NOT an authority factory."""

import hashlib
import re
from dataclasses import dataclass
from datetime import datetime
from enum import StrEnum

from django.utils import timezone

from apps.discovery.models import ArticleDecision, CatalogItem, DiscoverySource
from apps.discovery.public_metadata import public_host, publisher_domain
from apps.library.models import CanonicalArticle


class Result(StrEnum):
    OWNER_PATH = "owner_path"
    NO_CATALOG_AUTHORITY = "no_catalog_authority"
    HOLD = "hold"
    CATALOG_PROVEN = "catalog_proven"


@dataclass(frozen=True)
class BodyWitness:
    catalog_item_id: str
    article_id: str
    source_id: str
    source_domain: str
    canonical_url: str
    feed_sha256: str
    feed_verified_at: datetime
    content_version: int
    body_sha256: str


def check_catalog_copy(article, *, owner_id, proof=None):
    """Only a separately verified authoritative issuer may supply proof.

    Does not authorize historical generic/owner paths (positive scope is
    catalog-proven only); never guesses provenance from a URL or provider label.
    """
    if article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE:
        return Result.OWNER_PATH if article.owner_user_id == owner_id and owner_id else Result.HOLD
    if article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC or article.owner_user_id:
        return Result.HOLD
    q = CatalogItem.objects.select_related("source", "article").filter(article_id=article.pk)
    row = q.first()
    if row is None:
        return Result.NO_CATALOG_AUTHORITY
    current = row.article
    source = row.source
    host = publisher_domain(source.site_domain) if source else ""
    if (
        not isinstance(proof, BodyWitness)
        or row.content_kind != CatalogItem.ContentKind.ARTICLE
        or not source
        or not source.is_active
        or source.is_withdrawn
        or not host
        or not public_host(source.feed_url)
        or public_host(current.canonical_url) != host
        or publisher_domain(row.source_domain) != host
        or publisher_domain(current.source_domain) != host
        or source.display_scope != DiscoverySource.DisplayScope.PUBLIC_FULL_AUTHORIZED
        or not source.feed_verified_at
        or source.feed_verified_at > timezone.now()
        or current.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
        or current.owner_user_id
        or current.access_state != CanonicalArticle.AccessState.PUBLIC_FULL
        or row.rights_state != CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
        or not row.rights_basis
        or row.is_suppressed
        or row.is_dead_link
        or row.canonical_duplicate_of_id
        or row.triage_action != CatalogItem.TriageAction.PASS
        or (row.published_at is not None and row.published_at > timezone.now())
        or row.canonical_url != current.canonical_url
        or row.url_hash != current.url_hash
        or row.content_version != current.content_version
        or article.content_version != current.content_version
        or article.content_sha256 != current.content_sha256
        or not re.fullmatch(r"[0-9a-f]{64}", current.content_sha256)
        or proof
        != BodyWitness(
            str(row.pk),
            str(current.pk),
            str(source.pk),
            host,
            current.canonical_url,
            hashlib.sha256(source.feed_url.encode()).hexdigest(),
            source.feed_verified_at,
            current.content_version,
            current.content_sha256,
        )
        or ArticleDecision.objects.filter(catalog_item=row, manually_overridden=True).exists()
    ):
        return Result.HOLD
    return Result.CATALOG_PROVEN
