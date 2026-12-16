"""Exact Discover Save/Link proof, with no fallback from an unknown source."""

from __future__ import annotations

import hashlib
import re
import time

from pydantic import BaseModel, ConfigDict, Field, StrictInt, ValidationError, model_validator

from apps.discovery.models import AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD, CatalogItem, DiscoverySource
from apps.discovery.public_metadata import public_host
from apps.discovery.service import _WRITTEN_CONTENT
from apps.library.discover_save_witness import trusted_witness
from apps.library.import_processing import article_has_stored_content
from apps.library.models import CanonicalArticle, LibraryItem
from apps.sync.models import ErasureRequest


def checked_source_feed(row: CatalogItem, source: DiscoverySource) -> str:
    feed = source.feed_url
    return feed if (
        row.source_id == source.pk and source.is_active and not source.is_withdrawn
        and source.discovery_method != AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
        and isinstance(feed, str) and feed.startswith("https://") and public_host(feed)
    ) else ""


_DIGEST = r"^[0-9a-f]{64}$"
_MAX_PROOF_AGE = 26 * 60 * 60
PENDING = "discover_sync_pending"
UNAVAILABLE = "discover_unavailable"
OFFER_LINK = "discover_link_only"
LINK_KEY = re.compile(r"discover-link-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
# These known, public-by-catalog metadata origins are not reader-copy
# licenses. Unknown or provisional dispositions do not get an offer.
_LINK_ORIGINS = frozenset({"author_feed_or_archive_metadata_only", ""})


class PublishedProof(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    version: StrictInt = Field(ge=1, le=2)
    url_hash: str = Field(pattern=_DIGEST)
    publication_version: str = Field(pattern=_DIGEST)
    catalog_item_id: str = Field(max_length=36)
    source_id: str = Field(max_length=36)
    catalog_feed_sha256: str | None = Field(default=None, pattern=_DIGEST)
    content_version: StrictInt = Field(gt=0)
    generation: str = Field(pattern=_DIGEST)
    content_sha256: str = Field(pattern=_DIGEST)
    expires_at: StrictInt
    rendition_sha256: str | None = Field(default=None, pattern=_DIGEST)

    @model_validator(mode="after")
    def exact_rendition(self):
        if (self.version == 2) != (self.rendition_sha256 is not None):
            raise ValueError("invalid_rendition")
        return self

    def matches_source(self, row):
        # A source UUID survives some feed moves. Recheck the exact feed
        # jointly witnessed at approval; neither today's remapped URL nor
        # an unpinned v2 anchor may authorize a different publisher.
        # Unwitnessed prototypes remain visible as bookmarks, not
        # positive evidence even for an unexpired original generation.
        feed = checked_source_feed(row, row.source)
        return bool(feed and self.catalog_feed_sha256 == hashlib.sha256(feed.encode()).hexdigest())

    def matches(self, row, *, historical_anchor=False, link=False):
        article = row.article
        now = time.time()
        return (
            self.expires_at <= now + _MAX_PROOF_AGE
            and (now < self.expires_at or (historical_anchor and self.version == 2))
            and row.content_kind in _WRITTEN_CONTENT
            and row.rights_state == CatalogItem.RightsState.METADATA_ONLY
            and (
                row.rights_basis in _LINK_ORIGINS if link else row.rights_basis == "edge_discover_metadata_only"
            )
            and article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
            and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
            and not article.owner_user_id
            and article.source_type
            not in {CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.YOUTUBE}
            and str(row.pk) == self.catalog_item_id
            and str(row.source_id) == self.source_id
            and self.matches_source(row)
            and row.content_version == self.content_version == article.content_version
            and self.url_hash == row.url_hash == article.url_hash
            and hashlib.sha256(row.canonical_url.encode()).hexdigest() == self.url_hash
            and article.canonical_url == row.canonical_url
        )


class BoundProof(PublishedProof):
    owner: str
    item: str
    article: str


def check_save(request, user, key, payload, row, *, link=False):
    """Return proof and error for an already locked, current catalog row."""
    proof = payload.discover_proof
    bookmark = row.rights_state == CatalogItem.RightsState.METADATA_ONLY and row.rights_basis in _LINK_ORIGINS
    if link and not bookmark:
        return None, UNAVAILABLE
    if row.content_kind not in _WRITTEN_CONTENT:
        return (None, UNAVAILABLE) if proof or payload.publication_version else (None, None)
    if (
        row.rights_state == CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
        and row.article.permits_full_content
    ):
        # Full SQL copies already have independent authority. Never confirm
        # that an arbitrary SQL rendition is the body from an opened edition.
        if not article_has_stored_content(row.article):
            return None, PENDING
        if not payload.publication_version and proof is None:
            return None, None
        if (
            proof is None
            or proof.content_sha256 != row.article.content_sha256
            or row.content_version != proof.content_version
            or str(row.pk) != proof.catalog_item_id
            or str(row.source_id) != proof.source_id
            or not proof.matches_source(row)
            or row.url_hash != proof.url_hash
            or not time.time() < proof.expires_at <= time.time() + _MAX_PROOF_AGE
        ):
            return None, UNAVAILABLE
    elif (
        row.rights_state != CatalogItem.RightsState.METADATA_ONLY
        or row.article.access_state != CanonicalArticle.AccessState.METADATA_ONLY
        or (not bookmark and row.rights_basis != "edge_discover_metadata_only")
    ):
        return None, UNAVAILABLE
    elif proof is None:
        return None, PENDING
    elif (bookmark and proof.version != 2) or not proof.matches(row, link=bookmark):
        return None, UNAVAILABLE
    if (
        payload.publication_version != proof.publication_version
        or trusted_witness(request, user, key) != "edge-discover-v1"
        or ErasureRequest.objects.filter(user_id=user.pk).exists()
    ):
        return None, UNAVAILABLE
    if bookmark and not link:
        return proof, OFFER_LINK
    return proof, None


def link_receipt(user, item, proof):
    # Discriminated private bookmark in the existing nullable metadata
    # slot. No body keys, generation, expiry extension or text authority.
    # This cannot parse as BoundProof, even on an older backend.
    return {
        "save_mode": "link_only", "owner": str(user.pk), "item": str(item.pk),
        "article": str(item.article_id), "url_hash": proof.url_hash,
        "publication_version": proof.publication_version, "content_version": proof.content_version,
        "source_id": proof.source_id, "catalog_item_id": proof.catalog_item_id,
        "catalog_feed_sha256": proof.catalog_feed_sha256,
    }


def exact_bookmark(item: LibraryItem) -> bool:
    """The private marker binds a bookmark, never a readable copy or a visit."""
    if not item.is_discover_link:
        return False
    mark = item.discover_read_grant
    article = item.article
    return bool(
        item.import_status == LibraryItem.ImportStatus.FALLBACK
        and item.saved_via == LibraryItem.SavedVia.MANUAL
        and LINK_KEY.fullmatch(item.idempotency_key or "")
        and mark.get("owner") == str(item.user_id)
        and mark.get("item") == str(item.pk)
        and mark.get("article") == str(article.pk)
        and type(mark.get("content_version")) is int
        and mark["content_version"] == article.content_version
        and mark.get("url_hash") == article.url_hash == hashlib.sha256(article.canonical_url.encode()).hexdigest()
        and isinstance(mark.get("publication_version"), str)
        and re.fullmatch(_DIGEST, mark["publication_version"])
        and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
        and not article.owner_user_id
    )


def same_published_bookmark(item: LibraryItem, row: CatalogItem) -> bool:
    """Relate a freshly proved public visit to an owner bookmark, not a full save.

    The original saved pin never authorizes today's visit. The paired Worker
    already checked its current exact body; this only establishes association
    and excludes a current independent full Library copy from this pathway.
    """
    if may_try_saved_body(item):
        try:
            proof = BoundProof.model_validate(item.discover_read_grant)
        except ValidationError:
            return False
        return (
            row.article_id == item.article_id
            and proof.matches(row, historical_anchor=True)
            and not ErasureRequest.objects.filter(user_id=item.user_id).exists()
        )
    if (
        not exact_bookmark(item)
        or not row.source_id
        or row.rights_basis not in _LINK_ORIGINS
        or row.rights_state != CatalogItem.RightsState.METADATA_ONLY
        or row.article_id != item.article_id
        or row.canonical_url != item.article.canonical_url
        or row.article.access_state != CanonicalArticle.AccessState.METADATA_ONLY
        or row.article.source_type in {CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.YOUTUBE}
        or ErasureRequest.objects.filter(user_id=item.user_id).exists()
    ):
        return False
    source = DiscoverySource.objects.select_for_update().filter(
        pk=row.source_id, is_active=True, is_withdrawn=False,
    ).only("feed_url", "discovery_method").first()
    receipt = item.discover_read_grant
    feed = checked_source_feed(row, source) if source else ""
    return bool(
        source and feed
        and receipt.get("source_id") == str(source.pk)
        and receipt.get("catalog_item_id") == str(row.pk)
        and receipt.get("catalog_feed_sha256") == hashlib.sha256(feed.encode()).hexdigest()
    )


def bind(user, item, proof):
    return {
        **proof.model_dump(exclude_none=True),
        "owner": str(user.pk),
        "item": str(item.pk),
        "article": str(item.article_id),
    }




def project_saved_binding(user, item):
    """Private, single-reader GET challenge for a previously authorized save.

    The challenge alone is never a body grant. The paired Worker must use
    the current approved object as part of this same explicit open.
    """
    if (
        item.user_id != user.pk
        or item.is_discover_link
        or not item.discover_read_grant
        or item.import_status != LibraryItem.ImportStatus.FALLBACK
        or ErasureRequest.objects.filter(user_id=user.pk).exists()
    ):
        return None
    try:
        grant = BoundProof.model_validate(item.discover_read_grant)
    except ValidationError:
        return None
    if (
        grant.version != 2 or grant.owner != str(user.pk) or grant.item != str(item.pk)
        or grant.article != str(item.article_id) or grant.content_version != item.article.content_version
        or grant.expires_at < item.saved_at.timestamp()
    ):
        return None
    # No second catalogue lookup. The paired Worker will verify current
    # source, feed, rights and exact rendering in its one existing body check.
    if grant.url_hash != hashlib.sha256(item.article.canonical_url.encode()).hexdigest():
        return None
    return {
        **grant.model_dump(exclude={"owner","item","article"},exclude_none=True),
        "library_item_id":str(item.pk),
        "article_id":str(item.article_id),
        "canonical_url":item.article.canonical_url,
        "detected_language":item.article.detected_language or "en",
    }


def may_try_saved_body(item: LibraryItem) -> bool:
    """An on-open cue only; inventory does not attest that text is currently readable."""
    if (
        item.is_discover_link or not item.discover_read_grant
        or item.import_status != LibraryItem.ImportStatus.FALLBACK
    ):
        return False
    try:
        grant = BoundProof.model_validate(item.discover_read_grant)
    except ValidationError:
        return False
    return (
        grant.version == 2 and grant.owner == str(item.user_id)
        and grant.article == str(item.article_id) and grant.item == str(item.pk)
        and grant.expires_at >= item.saved_at.timestamp()
    )
