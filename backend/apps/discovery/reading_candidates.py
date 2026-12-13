"""Bounded, read-only public article inventory for the scheduled Worker."""

from __future__ import annotations

from datetime import datetime, timedelta
from typing import Annotated, Literal, Self
from urllib.parse import urlsplit
from uuid import UUID

from django.db.models import F, Q
from django.utils import timezone
from ninja import Schema
from pydantic import ConfigDict, Field, model_validator

from apps.discovery.models import AuthorIdentity, AuthorProfile, CatalogItem, DiscoverySource
from apps.discovery.registry import (
    editorial_candidates,
    is_substack_host,
    is_valid_publisher_domain,
    normalize_domain,
    substack_archive_domains,
    substack_identity_domains,
)
from apps.extraction.security import (
    KNOWN_PAYWALLED_DOMAINS,
    assert_safe_public_url,
    get_extraction_blocklist_domains,
)
from apps.library.models import CanonicalArticle

_PAGE_SIZE = 250


class ReadingCandidateRequest(Schema):
    model_config = ConfigDict(extra="forbid")

    lane: Literal["recent", "priority", "archive", "verify"]
    cursor: str = Field(default="", max_length=36)
    limit: int = Field(default=100, ge=1, le=_PAGE_SIZE, strict=True)
    ids: list[UUID] = Field(default_factory=list, max_length=_PAGE_SIZE)
    exclude_domains: list[Annotated[str, Field(max_length=253)]] = Field(
        default_factory=list, max_length=100
    )

    @model_validator(mode="after")
    def check_selection(self) -> Self:
        if self.lane == "verify":
            if not self.ids or self.cursor:
                raise ValueError("Verification requires catalog IDs and no cursor.")
        elif self.ids:
            raise ValueError("IDs are only accepted for verification.")
        if self.cursor and str(UUID(self.cursor)) != self.cursor:
            raise ValueError("Expected a canonical UUID cursor.")
        for domain in self.exclude_domains:
            if not _domain(domain):
                raise ValueError("Expected bare domain names.")
        return self


class ReadingCandidate(Schema):
    id: UUID
    canonical_url: str
    title: str
    summary: str
    source_name: str
    source_domain: str
    source_id: UUID
    author_name: str
    published_at: datetime | None
    discovered_at: datetime
    topics: list[str]
    reading_time_minutes: int
    cover_image_url: str | None
    detected_language: str
    quality_score: float | None


class ReadingCandidatePage(Schema):
    items: list[ReadingCandidate]
    next_cursor: str
    scanned: int


def _domain(raw: str) -> str:
    """Domains are stored both with and without www. A URL here is never a domain."""
    normalized = normalize_domain(raw)
    if raw.lower() not in {normalized, "www." + normalized} or not is_valid_publisher_domain(raw):
        return ""
    return normalized


def _public_host(url: str) -> str:
    # Reject credentials and query strings before canonicalization can discard them.
    if not url or len(url) > 2048 or any(c in url for c in ("?", "#", "\\")):
        return ""
    try:
        parts = urlsplit(url)
        if parts.scheme != "https" or not parts.hostname or parts.netloc != parts.hostname:
            return ""
        if any(c.isspace() or ord(c) < 32 for c in url) or assert_safe_public_url(url) != url:
            return ""
        return _domain(parts.hostname)
    except ValueError:
        return ""


def _rolling_publications(domains: set[str]) -> set[str]:
    """Resolve custom RSS-only publications in bulk, including legacy archive ledgers."""
    hosts = domains | {f"www.{domain}" for domain in domains}
    identities = AuthorIdentity.objects.filter(platform="substack").values_list(
        "domain", "feed_url"
    )
    found = substack_identity_domains(identities)
    # A work can also have a bibliography source under a separate provenance UUID.
    feeds = DiscoverySource.objects.filter(
        Q(source_category=DiscoverySource.SourceCategory.SUBSTACK)
        | Q(source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED),
        site_domain__in=hosts,
    )
    found.update(normalize_domain(d) for d in feeds.values_list("site_domain", flat=True))
    for urls in (
        AuthorProfile.objects.filter(primary_domain__in=hosts)
        .exclude(next_archive_urls=[])
        .values_list("next_archive_urls", flat=True)
    ):
        found.update(substack_archive_domains(urls))
    return found


def _candidate(row: dict, excluded: set[str]) -> ReadingCandidate | None:
    url = row["canonical_url"]
    domain = _public_host(url)
    # Source names may be publisher aliases or author registry labels. The active
    # provenance UUID and the catalog, source and article hosts must all agree.
    if not domain or any(
        domain != _domain(row[key])
        for key in ("source_domain", "source__site_domain", "article__source_domain")
    ):
        return None
    if is_substack_host(row["source__feed_url"]) or is_substack_host(domain):
        return None
    if any(domain == d or domain.endswith("." + d) for d in excluded):
        return None
    title = row["title"].strip()
    if not title:
        return None
    authors = row["authors"]
    author = authors[0] if isinstance(authors, list) and authors else ""
    if isinstance(author, dict):
        author = author.get("name", "")
    topics = row["topics"] if isinstance(row["topics"], list) else []
    cover = row["cover_image_url"]
    return ReadingCandidate(
        id=row["id"],
        canonical_url=url,
        title=title[:500],
        summary=row["summary"][:420],
        source_name=row["source_name"].strip() or domain,
        source_domain=domain,
        source_id=row["source_id"],
        author_name=author[:255] if isinstance(author, str) else "",
        published_at=row["published_at"],
        discovered_at=row["discovered_at"],
        topics=[t[:64] for t in topics[:20] if isinstance(t, str)],
        reading_time_minutes=row["reading_time_minutes"],
        cover_image_url=cover if cover and _public_host(cover) else None,
        detected_language=row["detected_language"],
        quality_score=row["quality_score"],
    )


def reading_candidate_page(payload: ReadingCandidateRequest) -> ReadingCandidatePage:
    """Verification and discovery share the same fail-closed eligibility checks."""
    now = timezone.now()
    cutoff = now - timedelta(days=7)
    excluded = (
        set(get_extraction_blocklist_domains(payload.exclude_domains)) | KNOWN_PAYWALLED_DOMAINS
    )
    # Filter common blocked hosts in SQL, then check subdomains and stored host
    # provenance on each bounded page. Never project any article body or user data.
    rows = (
        editorial_candidates()
        .filter(
            content_kind=CatalogItem.ContentKind.ARTICLE,
            triage_action=CatalogItem.TriageAction.PASS,
            source__is_active=True,
            source__is_withdrawn=False,
            article__source_type=CanonicalArticle.SourceType.WEB,
            article__owner_user__isnull=True,
            article__canonical_url=F("canonical_url"),
            article__url_hash=F("url_hash"),
        )
        .exclude(published_at__gt=now)
        .exclude(source__source_category=DiscoverySource.SourceCategory.SUBSTACK)
        .exclude(source__source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED)
        .exclude(source_domain__in=excluded | {f"www.{domain}" for domain in excluded})
        .exclude(Q(source_domain="substack.com") | Q(source_domain__endswith=".substack.com"))
        .filter(Q(quality_score__isnull=True) | Q(quality_score__range=(0.0, 1.0)))
        .order_by("pk")
    )
    if payload.lane == "recent":
        rows = rows.filter(
            rights_basis="author_feed_or_archive_metadata_only",
            published_at__gte=cutoff,
        )
    elif payload.lane == "verify":
        rows = rows.filter(pk__in=payload.ids)
    else:
        rows = rows.filter(Q(published_at__lt=cutoff) | Q(published_at__isnull=True))
        if payload.lane == "priority":
            rows = rows.filter(quality_score__gte=0.75)
        else:
            rows = rows.exclude(quality_score__gte=0.75)

    if payload.cursor:
        rows = rows.filter(pk__gt=payload.cursor)
    limit = len(payload.ids) if payload.lane == "verify" else payload.limit
    page = list(
        rows.values(
            "id",
            "canonical_url",
            "title",
            "summary",
            "source_name",
            "source_domain",
            "source_id",
            "source__site_domain",
            "source__feed_url",
            "article__source_domain",
            "authors",
            "published_at",
            "discovered_at",
            "topics",
            "reading_time_minutes",
            "cover_image_url",
            "detected_language",
            "quality_score",
        )[: limit + 1]
    )
    # Progress reflects examined rows, even when every destination fails verification.
    next_cursor = str(page[limit - 1]["id"]) if len(page) > limit else ""
    page = page[:limit]
    if page:
        excluded.update(
            _rolling_publications({normalize_domain(row["source_domain"]) for row in page})
        )
    return ReadingCandidatePage(
        items=[item for row in page if (item := _candidate(row, excluded))],
        next_cursor=next_cursor,
        scanned=len(page),
    )
