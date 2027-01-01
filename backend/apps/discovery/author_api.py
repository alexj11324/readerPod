"""Django Ninja API endpoints for Author Registry V2 (`/v1/authors/*`)."""

from __future__ import annotations

import hmac
import re
import time
from datetime import datetime
from typing import Any
from urllib.parse import urlsplit
from uuid import UUID

from django.db import OperationalError, transaction
from django.utils import timezone
from ninja import Query, Router, Schema, Status
from ninja.security.base import AuthBase
from pydantic import Field

from apps.accounts.auth import ClerkBearerAuth, _extract_header, _get_worker_shared_secret
from apps.accounts.models import UserProfile
from apps.discovery.api import optional_clerk_auth
from apps.discovery.author_enrichment import enrich_author
from apps.discovery.author_provenance import screen_author_snapshot
from apps.discovery.models import (
    ArticleDiscoveryEvidence,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
)
from apps.discovery.registry import (
    DEFAULT_AUTHOR_PAGE_SIZE,
    MAX_AUTHOR_PAGE_SIZE,
    VALID_AUTHOR_CONTENT_KINDS,
    AuthorIdentityConflict,
    build_unmatched_author_payload,
    get_author_articles_page,
    get_author_registry_payload,
    is_substack_host,
    merge_identity_overlap_duplicates,
    normalize_domain,
    parse_uuid,
    resolve_or_upsert_author,
    resolve_or_upsert_publisher,
    upsert_author_articles,
    upsert_author_identity,
)
from apps.discovery.slugs import author_slug
from apps.library.api import ErrorResponseSchema

router = Router(tags=["authors"])


class _WorkerServicePrincipal:
    """Authenticated Edge Worker service principal verified via X-Worker-Secret."""

    is_worker_service = True


WORKER_SERVICE = _WorkerServicePrincipal()


class WorkerSecretAuth(AuthBase):
    """Fail-closed service-to-service auth accepting only the Edge Worker shared secret."""

    openapi_type = "apiKey"
    openapi_scheme = "workerSecret"

    def __call__(self, request: Any) -> _WorkerServicePrincipal | None:
        expected_secret = _get_worker_shared_secret()
        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        forwarded_user_id = _extract_header(
            request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID"
        )
        # The public Edge gateway intentionally attaches the Worker secret when proxying a
        # verified personal API token so ordinary user routes can trust the forwarded user id.
        # Service-only endpoints must reject that user-proxied shape even though the shared
        # secret itself is valid; genuine service-to-service sync never carries a user context.
        if forwarded_user_id:
            return None
        if expected_secret and provided_secret and hmac.compare_digest(provided_secret, expected_secret):
            return WORKER_SERVICE
        return None


class WorkerSecretOrClerkAuth(AuthBase):
    """Fail-closed auth accepting Edge Worker shared secret (X-Worker-Secret) or Clerk Bearer JWT."""

    openapi_type = "http"
    openapi_scheme = "bearer"

    def __init__(self) -> None:
        self._clerk = ClerkBearerAuth()

    def __call__(self, request: Any) -> UserProfile | _WorkerServicePrincipal | None:
        expected_secret = _get_worker_shared_secret()
        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        if expected_secret and provided_secret and hmac.compare_digest(provided_secret, expected_secret):
            return WORKER_SERVICE
        return self._clerk(request)


worker_secret_auth = WorkerSecretAuth()
worker_or_clerk_auth = WorkerSecretOrClerkAuth()


class AuthorArticleSchema(Schema):
    title: str
    url: str
    published_at: str | None = None
    summary: str | None = None
    cover_image_url: str | None = None
    reading_time_minutes: int = 0
    source_domain: str | None = None
    source_name: str | None = None
    content_kind: str = "article"
    audio_url: str | None = None
    acquisition_layer: str = "rsshub"


class AuthorRegistryResponseSchema(Schema):
    """Canonical Author Registry V2 wire contract shared by Django, Edge Worker, and iOS."""

    author_id: str | None = None
    domain: str
    display_name: str
    is_personal_site: bool
    avatar_url: str | None = None
    avatar_source: str
    avatar_license: str | None = None
    avatar_attribution: str | None = None
    feed_url: str | None = None
    bio: str | None = None
    same_as: list[str] = Field(default_factory=list)
    articles: list[AuthorArticleSchema] = Field(default_factory=list)
    article_count: int = 0
    has_more: bool = False
    next_cursor: str | None = None
    content_kinds: list[str] = Field(default_factory=list)
    source_domains: list[str] = Field(default_factory=list)
    source: str
    enrichment_layer: str
    enrichment_status: str
    stale_while_revalidate: bool = False
    cached_at: str | None = None
    identity_conflict: bool = False


class AuthorArticlesPageResponseSchema(Schema):
    """Paginated response contract for GET /v1/authors/{author_id}/articles."""

    author_id: str
    articles: list[AuthorArticleSchema] = Field(default_factory=list)
    article_count: int = 0
    returned_count: int = 0
    cursor: str = "0"
    next_cursor: str | None = None
    has_more: bool = False
    fetched_new_count: int = 0
    served_from_cache: bool = True
    content_kinds: list[str] = Field(default_factory=list)
    source_domains: list[str] = Field(default_factory=list)


class AuthorColdStartEvidenceSchema(Schema):
    canonical_url: str
    title: str
    source_feed_url: str | None = None
    source_category: str | None = None
    content_kind: str | None = None
    source_name: str | None = None
    published_at: datetime | None = None
    curation_at: datetime | None = None
    discovered_at: datetime | None = None


class AuthorColdStartCatalogCandidateSchema(Schema):
    seed_key: str
    author_name: str
    author_slug: str
    primary_domain: str
    categories: list[str] = Field(default_factory=list)
    distinct_article_count: int
    independent_source_count: int
    latest_published_at: datetime | None = None
    evidence: list[AuthorColdStartEvidenceSchema] = Field(default_factory=list)


class AuthorColdStartCatalogCandidatesResponseSchema(Schema):
    generated_at: datetime
    candidate_count: int
    category_counts: dict[str, int]
    candidates: list[AuthorColdStartCatalogCandidateSchema]
    source_category_by_domain: dict[str, str] = Field(default_factory=dict)



class AuthorArticleUpsertSchema(Schema):
    author_name: str | None = None
    byline_authors: list[str] | None = None
    title: str = Field(min_length=1, max_length=500)
    url: str = Field(min_length=1, max_length=2000)
    summary: str | None = None
    source_domain: str | None = None
    source_name: str | None = None
    content_kind: str | None = "article"
    audio_url: str | None = None
    cover_image_url: str | None = None
    published_at: datetime | str | None = None
    reading_time_minutes: int | None = Field(default=None, ge=0, le=240)
    acquisition_layer: str | None = None
    evidence_url: str | None = Field(default=None, max_length=2000)


class AuthorSourceFeedUpsertSchema(Schema):
    source_url: str = Field(min_length=1, max_length=2000)
    feed_url: str | None = Field(default=None, max_length=2000)
    rsshub_route: str | None = Field(default=None, max_length=512)
    rsshub_route_source_url: str | None = Field(default=None, max_length=2000)
    platform: str | None = Field(default=None, max_length=32)


class AuthorUpsertRequestSchema(Schema):
    cached_at: datetime | None = None
    author_id: UUID | None = None
    display_name: str = Field(min_length=1, max_length=255)
    domain: str = ""
    personal_website: str | None = None
    is_personal_site: bool | None = None
    is_multi_author: bool | None = None
    profile_url: str | None = None
    profile_slug: str | None = None
    platform: str | None = "web"
    rsshub_route: str | None = None
    bio: str | None = None
    avatar_url: str | None = None
    avatar_source_url: str | None = None
    avatar_r2_key: str | None = None
    avatar_source: str | None = None
    avatar_license: str | None = None
    avatar_attribution: str | None = None
    avatar_cache_allowed: bool | None = None
    feed_url: str | None = None
    same_as: list[str] = Field(default_factory=list)
    source_feeds: list[AuthorSourceFeedUpsertSchema] = Field(default_factory=list)
    social_handles: dict[str, str] = Field(default_factory=dict)
    articles: list[AuthorArticleUpsertSchema] = Field(default_factory=list)
    fetched_page_urls: list[str] = Field(default_factory=list)
    next_archive_urls: list[str] = Field(default_factory=list)
    enrichment_layer: str = "edge_sync"
    enrichment_status: str = "ready"
    bibliography_incomplete: bool = False
    verified_at: datetime | None = None
    last_enriched_at: datetime | None = None


class AuthorEnrichRequestSchema(Schema):
    author_id: UUID | None = None
    author: str = ""
    display_name: str = ""
    domain: str = ""
    url: str = ""
    article_url: str = ""
    profile_url: str = ""
    idempotency_key: str | None = None
    force_refresh: bool = False


class AuthorEnrichResponseSchema(Schema):
    job_id: UUID
    status: str
    layer_used: str
    firecrawl_endpoints_used: list[str] = Field(default_factory=list)
    articles_discovered: int = 0
    error_message: str = ""
    idempotency_key: str
    author: AuthorRegistryResponseSchema | None = None


def _identity_platform_and_slug(profile_url: str) -> tuple[str, str]:
    try:
        parsed = urlsplit(profile_url)
    except ValueError:
        return "web", ""
    host = (parsed.hostname or "").lower().removeprefix("www.")
    segments = [segment for segment in parsed.path.split("/") if segment]
    slug = segments[-1].lstrip("@") if segments else ""
    if host in {"x.com", "twitter.com"}:
        return "x", slug
    if host == "wikidata.org":
        return "wikidata", slug
    if host == "medium.com":
        return "medium", slug
    if host == "substack.com" or host.endswith(".substack.com"):
        return "substack", slug
    if host.endswith(".wikipedia.org"):
        return "wikipedia", slug
    return "web", slug


def _parse_bool_query(value: str | bool | None) -> bool:
    if isinstance(value, bool):
        return value
    raw = str(value or "").strip().lower()
    return raw in {"1", "true", "yes", "on"}



def _normalized_author_name_key(name: str) -> str:
    return " ".join(name.casefold().split())


def _canonical_url_host(raw_url: str) -> str:
    try:
        return (urlsplit(raw_url).hostname or "").lower().removeprefix("www.")
    except ValueError:
        return ""


def _is_probable_natural_person_byline(name: str, *, source_name: str, source_domain: str) -> bool:
    clean = " ".join((name or "").split()).strip()
    if len(clean) < 2 or not any(ch.isalpha() for ch in clean):
        return False
    lowered = clean.casefold()
    organization_markers = (
        "editorial board",
        "editorial team",
        "staff writer",
        "staff writers",
        "newsroom",
        "the editors",
        "magazine",
        "review of books",
        "associated press",
        "wire service",
        "publishing",
        "foundation",
        "institute",
        "news desk",
    )
    if any(marker in lowered for marker in organization_markers):
        return False
    if source_name and lowered == _normalized_author_name_key(source_name):
        return False
    domain_core = (normalize_domain(source_domain).split(".")[0] or "").strip()
    compact_name = "".join(ch for ch in lowered.removeprefix("the ") if ch.isalnum())
    if domain_core and len(domain_core) >= 4 and compact_name == domain_core and " " not in clean:
        return False
    return True


def _catalog_item_author_entries(raw_authors: Any) -> list[str]:
    names: list[str] = []
    for entry in raw_authors or []:
        raw = entry.get("name") if isinstance(entry, dict) else entry
        name = " ".join(str(raw or "").split()).strip()
        if name and name not in names:
            names.append(name)
    return names


def _candidate_sort_key(candidate: dict[str, Any]) -> tuple[Any, ...]:
    latest = candidate.get("latest_published_at")
    latest_ts = latest.timestamp() if isinstance(latest, datetime) else 0.0
    return (
        -int(candidate["independent_source_count"]),
        -int(candidate["distinct_article_count"]),
        -latest_ts,
        str(candidate["seed_key"]),
    )



@router.get(
    "/cold-start/catalog-candidates",
    auth=worker_secret_auth,
    response={200: AuthorColdStartCatalogCandidatesResponseSchema},
    operation_id="listAuthorColdStartCatalogCandidates",
)
def list_author_cold_start_catalog_candidates(request: Any, limit: int = Query(default=2000)):
    """Worker-only aggregated long-term catalog byline evidence for cold-start author selection.

    This endpoint intentionally returns evidence, not admissions: the Edge selector must still
    verify identity/source validity through the canonical Author Registry before counting an
    author toward the 1,000-author target.
    """
    grouped: dict[tuple[str, str], dict[str, Any]] = {}
    rows = (
        CatalogItem.objects.filter(
            is_dead_link=False,
            is_suppressed=False,
            content_kind__in=[CatalogItem.ContentKind.ARTICLE, CatalogItem.ContentKind.X_ARTICLE],
        )
        .select_related("source")
        .order_by("-published_at", "-discovered_at", "canonical_url")
        .values(
            "canonical_url",
            "title",
            "authors",
            "content_kind",
            "source_name",
            "source_domain",
            "published_at",
            "discovered_at",
            "created_at",
            "source__feed_url",
            "source__source_category",
            "source__name",
        )
    )
    # Budget before I/O: the scan is bounded regardless of how large the catalog grows.
    # Rows arrive recency-first, so the freshest evidence wins the budget; a limit=1
    # preview never scans the whole catalog plus every source record.
    CATALOG_SCAN_BUDGET = 30000
    article_candidate_keys: dict[str, set[tuple[str, str]]] = {}
    scanned_rows = 0
    for row in rows.iterator():
        scanned_rows += 1
        if scanned_rows > CATALOG_SCAN_BUDGET:
            break
        host = _canonical_url_host(str(row["canonical_url"] or "")) or str(row["source_domain"] or "")
        if not host:
            continue
        names = _catalog_item_author_entries(row["authors"])
        for name in names:
            if not _is_probable_natural_person_byline(
                name,
                source_name=str(row["source_name"] or row["source__name"] or ""),
                source_domain=host,
            ):
                continue
            key = (_normalized_author_name_key(name), host)
            candidate = grouped.setdefault(
                key,
                {
                    "seed_key": f"catalog:{host}:{author_slug(name)}",
                    "author_name": name,
                    "author_slug": author_slug(name),
                    "primary_domain": host,
                    "categories": set(),
                    "article_urls": set(),
                    "source_feed_urls": set(),
                    "latest_published_at": None,
                    "evidence": [],
                    "evidence_urls": set(),
                },
            )
            category = str(row["source__source_category"] or "")
            if category:
                candidate["categories"].add(category)
            if row["source__feed_url"]:
                candidate["source_feed_urls"].add(str(row["source__feed_url"]))
            canonical_url_key = str(row["canonical_url"])
            candidate["article_urls"].add(canonical_url_key)
            article_candidate_keys.setdefault(canonical_url_key, set()).add(key)
            observed_at = row["published_at"] or row["discovered_at"] or row["created_at"]
            if observed_at and (
                candidate["latest_published_at"] is None or observed_at > candidate["latest_published_at"]
            ):
                candidate["latest_published_at"] = observed_at
            canonical_url = str(row["canonical_url"])
            if canonical_url not in candidate["evidence_urls"] and len(candidate["evidence"]) < 6:
                candidate["evidence_urls"].add(canonical_url)
                candidate["evidence"].append(
                    {
                        "canonical_url": canonical_url,
                        "title": str(row["title"] or ""),
                        "source_feed_url": row["source__feed_url"],
                        "source_category": category or None,
                        "content_kind": row["content_kind"],
                        "source_name": row["source_name"] or row["source__name"],
                        "published_at": row["published_at"],
                        "curation_at": None,
                        "discovered_at": row["discovered_at"],
                    }
                )

    host_author_counts: dict[str, int] = {}
    for _author_key, host in grouped.keys():
        host_author_counts[host] = host_author_counts.get(host, 0) + 1

    candidates: list[dict[str, Any]] = []
    for candidate in grouped.values():
        host = str(candidate["primary_domain"] or "")
        if (
            host
            and host not in {"medium.com", "substack.com", "x.com", "twitter.com"}
            and not host.endswith(".medium.com")
            and not host.endswith(".substack.com")
            and host_author_counts.get(host, 0) >= 3
        ):
            candidate["categories"].add("traditional_media")
        serialized = {
            "seed_key": candidate["seed_key"],
            "author_name": candidate["author_name"],
            "author_slug": candidate["author_slug"],
            "primary_domain": candidate["primary_domain"],
            "categories": sorted(candidate["categories"]),
            "distinct_article_count": len(candidate["article_urls"]),
            "independent_source_count": len(candidate["source_feed_urls"]),
            "latest_published_at": candidate["latest_published_at"],
            "evidence": candidate["evidence"],
        }
        candidates.append(serialized)
    candidates.sort(key=_candidate_sort_key)
    page_limit = max(1, min(5000, int(limit)))
    shortlisted = candidates[:page_limit]

    # Budget before I/O, phase 2: evidence/source records are fetched ONLY for urls that
    # belong to shortlisted candidates — never the full evidence table. The serialized
    # candidate dicts no longer carry the grouping sets, so re-derive url membership
    # from article_candidate_keys filtered to shortlisted keys.
    shortlisted_keys = {
        ( _normalized_author_name_key(c["author_name"]), str(c["primary_domain"] or "") )
        for c in shortlisted
    }
    shortlisted_urls = [
        url
        for url, keys in article_candidate_keys.items()
        if keys & shortlisted_keys
    ]
    if shortlisted_urls:
        for chunk_start in range(0, len(shortlisted_urls), 500):
            url_chunk = shortlisted_urls[chunk_start : chunk_start + 500]
            evidence_rows = (
                ArticleDiscoveryEvidence.objects.filter(catalog_item__canonical_url__in=url_chunk)
                .select_related("source")
                .order_by("-captured_at")[:2000]
                .values(
                    "catalog_item__canonical_url",
                    "source__feed_url",
                    "source__source_category",
                )
            )
            for evidence_row in evidence_rows.iterator():
                keys = article_candidate_keys.get(str(evidence_row["catalog_item__canonical_url"] or ""))
                if not keys:
                    continue
                feed_url = str(evidence_row["source__feed_url"] or "")
                category = str(evidence_row["source__source_category"] or "")
                for key in keys:
                    candidate = grouped.get(key)
                    if not candidate:
                        continue
                    if feed_url:
                        candidate["source_feed_urls"].add(feed_url)
                    if category:
                        candidate["categories"].add(category)

        # Apply the combined evidence once, after the final batch.
        for candidate in shortlisted:
            key = (_normalized_author_name_key(candidate["author_name"]), candidate["primary_domain"])
            group = grouped[key]
            candidate["categories"] = sorted(group["categories"])
            candidate["independent_source_count"] = len(group["source_feed_urls"])

    # Keep the same population as candidate_count, including candidates outside
    # the page, and count each candidate once per category after enrichment.
    category_counts: dict[str, int] = {}
    for candidate in candidates:
        for category in candidate["categories"] or ["uncategorized"]:
            category_counts[category] = category_counts.get(category, 0) + 1

    category_priority = {
        DiscoverySource.SourceCategory.X_ARTICLES: 60,
        DiscoverySource.SourceCategory.SUBSTACK: 50,
        DiscoverySource.SourceCategory.MEDIUM: 50,
        DiscoverySource.SourceCategory.TRADITIONAL_MEDIA: 40,
        DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED: 30,
        DiscoverySource.SourceCategory.TECH_COMMUNITY: 20,
        DiscoverySource.SourceCategory.PODCAST_EPISODES: 10,
        DiscoverySource.SourceCategory.INDEPENDENT_BLOG: 0,
    }
    source_category_by_domain: dict[str, str] = {}
    source_category_rank: dict[str, int] = {}
    for source in DiscoverySource.objects.filter(is_withdrawn=False).only("feed_url", "site_domain", "source_category"):
        # Author-bibliography URNs are provenance channels, not publication-category truth.
        if urlsplit(source.feed_url).scheme not in {"http", "https"}:
            continue
        host = normalize_domain(source.site_domain) or normalize_domain(source.feed_url)
        if not host:
            continue
        rank = category_priority.get(source.source_category, 0)
        if host not in source_category_by_domain or rank >= source_category_rank.get(host, -1):
            source_category_by_domain[host] = source.source_category
            source_category_rank[host] = rank

    return Status(
        200,
        AuthorColdStartCatalogCandidatesResponseSchema(
            generated_at=timezone.now(),
            candidate_count=len(candidates),
            category_counts=dict(sorted(category_counts.items())),
            candidates=candidates[:page_limit],
            source_category_by_domain=dict(sorted(source_category_by_domain.items())),
        ),
    )


@router.get(
    "/resolve",
    auth=optional_clerk_auth,
    response={200: AuthorRegistryResponseSchema, 400: ErrorResponseSchema},
    operation_id="resolveAuthorProfile",
)
def resolve_author(
    request: Any,
    domain: str | None = Query(default=None),
    author: str | None = Query(default=None),
    author_id: str | None = Query(default=None),
    url: str | None = Query(default=None),
    refresh: str | None = Query(default=None),
):
    """Read-through Author Registry V2 lookup with strict cross-author isolation."""
    norm_domain = normalize_domain(domain or url)
    clean_author = (author or "").strip()
    raw_author_id = (author_id or "").strip()
    parsed_author_id: UUID | None = None
    if raw_author_id:
        parsed_author_id = parse_uuid(raw_author_id)
        if parsed_author_id is None:
            return Status(
                400,
                ErrorResponseSchema(
                    code="invalid_author_id",
                    message="author_id must be a valid UUID.",
                ),
            )

    if parsed_author_id is None and not clean_author and not norm_domain:
        return Status(
            400,
            ErrorResponseSchema(
                code="missing_author_identifier",
                message="Provide at least one of author_id, author, domain, or url.",
            ),
        )

    should_refresh = _parse_bool_query(refresh)
    if should_refresh:
        _, enriched_payload = enrich_author(
            author_id=parsed_author_id,
            author_name=clean_author,
            domain=norm_domain,
            article_url=(url or "").strip(),
            force_refresh=True,
        )
        if enriched_payload is not None:
            return Status(200, AuthorRegistryResponseSchema(**enriched_payload))
        return Status(
            200,
            AuthorRegistryResponseSchema(
                **build_unmatched_author_payload(domain=norm_domain, display_name=clean_author)
            ),
        )

    cached = get_author_registry_payload(
        author_id=parsed_author_id,
        author_name=clean_author,
        domain=norm_domain,
    )
    if cached is not None:
        return Status(200, AuthorRegistryResponseSchema(**cached))

    return Status(
        200,
        AuthorRegistryResponseSchema(
            **build_unmatched_author_payload(domain=norm_domain, display_name=clean_author)
        ),
    )


_AUTHOR_UPSERT_MAX_ATTEMPTS = 3
_TRANSIENT_LOCK_ERROR_MARKERS = (
    "deadlock",
    "lock timeout",
    "lock wait timeout",
    "try restarting transaction",
    "could not serialize access",
)


def _is_transient_db_lock_error(exc: OperationalError) -> bool:
    """Return True for transient database deadlock/lock/serialization conflicts."""
    msg = str(exc).lower()
    return any(marker in msg for marker in _TRANSIENT_LOCK_ERROR_MARKERS)


@router.post(
    "/upsert",
    auth=worker_or_clerk_auth,
    response={200: AuthorRegistryResponseSchema, 400: ErrorResponseSchema, 409: ErrorResponseSchema},
    operation_id="upsertAuthorRegistry",
)
def upsert_author_registry(request: Any, payload: AuthorUpsertRequestSchema):
    """Sync/write endpoint for Edge Worker -> PostgreSQL Author Registry SSOT."""
    for attempt in range(1, _AUTHOR_UPSERT_MAX_ATTEMPTS + 1):
        try:
            with transaction.atomic():
                return _apply_author_snapshot(screen_author_snapshot(payload))
        except AuthorIdentityConflict:
            return Status(409, ErrorResponseSchema(
                code="author_identity_unverified", message="Unable to verify ownership of this author snapshot."
            ))
        except OperationalError as exc:
            if attempt >= _AUTHOR_UPSERT_MAX_ATTEMPTS or not _is_transient_db_lock_error(exc):
                raise
            time.sleep(0.05 * attempt)


_CONTROL_CHAR_RE = re.compile(r"[\x00-\x1f\x7f]+")


def _apply_author_snapshot(payload: AuthorUpsertRequestSchema):
    clean_personal_website = (payload.personal_website or "").strip()[:1000]
    clean_profile_url = (payload.profile_url or "").strip()
    clean_profile_slug = (payload.profile_slug or "").strip()[:255]
    clean_platform = (payload.platform or "web").strip()[:32] or "web"
    clean_rsshub_route = (payload.rsshub_route or "").strip()[:512]
    clean_bio = (payload.bio or "").strip()
    clean_feed_url = (payload.feed_url or "").strip()[:1000]

    norm_domain = normalize_domain(payload.domain or clean_personal_website or clean_profile_url)[:255]
    if clean_platform.lower() == "substack" or is_substack_host(norm_domain):
        clean_platform = "substack"
    clean_display_name = _CONTROL_CHAR_RE.sub(" ", payload.display_name).strip()[:255]
    if not clean_display_name:
        return Status(
            400,
            ErrorResponseSchema(code="invalid_author", message="display_name must not be empty."),
        )

    # Record multi-author publisher signal immediately when indicated by Edge web signals
    if norm_domain and (payload.is_multi_author is True or payload.is_personal_site is False):
        resolve_or_upsert_publisher(
            domain=norm_domain,
            display_name=norm_domain,
            is_multi_author=True,
        )

    raw_avatar_url = (payload.avatar_url or "").strip()
    effective_avatar_source_url = (
        (payload.avatar_source_url or "").strip()
        or (raw_avatar_url if raw_avatar_url.startswith(("http://", "https://")) else "")
    )[:1000]
    effective_avatar_r2_key = (
        (payload.avatar_r2_key or "").strip()
        or (raw_avatar_url if raw_avatar_url.startswith("/v1/authors/avatar/") else "")
    )[:512]

    now = timezone.now()
    resolution = resolve_or_upsert_author(
        display_name=clean_display_name,
        author_id=payload.author_id,
        primary_domain=norm_domain,
        personal_website=clean_personal_website,
        profile_url=clean_profile_url,
        profile_slug=clean_profile_slug,
        platform=clean_platform,
        rsshub_route=clean_rsshub_route,
        same_as_urls=payload.same_as,
        social_handles=payload.social_handles,
        bio=clean_bio,
        avatar_source_url=effective_avatar_source_url,
        avatar_r2_key=effective_avatar_r2_key,
        avatar_source=(payload.avatar_source or "").strip()[:64],
        avatar_license=(payload.avatar_license or "").strip()[:128],
        avatar_attribution=(payload.avatar_attribution or "").strip()[:255],
        avatar_cache_allowed=payload.avatar_cache_allowed,
        feed_url=clean_feed_url,
        enrichment_layer=(payload.enrichment_layer.strip() or "edge_sync")[:32],
        enrichment_status=(payload.enrichment_status.strip() or "ready")[:32],
        last_enriched_at=payload.last_enriched_at or now,
        fetched_page_urls=payload.fetched_page_urls or None,
        next_archive_urls=payload.next_archive_urls or None,
        verified_at=payload.verified_at,
    )
    author = resolution.author

    authoritative_same_as: list[str] = []
    seen_same_as: set[str] = set()
    for identity_url in payload.same_as:
        clean_identity_url = (identity_url or "").strip()
        if clean_identity_url and clean_identity_url not in seen_same_as:
            seen_same_as.add(clean_identity_url)
            authoritative_same_as.append(clean_identity_url)

    snapshot_update_fields: list[str] = []
    if (author.same_as_urls or []) != authoritative_same_as:
        author.same_as_urls = authoritative_same_as
        snapshot_update_fields.append("same_as_urls")
    if (author.feed_url or "") != clean_feed_url:
        author.feed_url = clean_feed_url
        snapshot_update_fields.append("feed_url")
    if (author.personal_website or "") != clean_personal_website:
        author.personal_website = clean_personal_website
        snapshot_update_fields.append("personal_website")
    if snapshot_update_fields:
        author.save(update_fields=[*snapshot_update_fields, "updated_at"])

    authoritative_identity_ids: set[UUID] = set()

    def record_identity_conflict() -> None:
        if not author.identity_conflict:
            author.identity_conflict = True
            author.save(update_fields=["identity_conflict", "updated_at"])

    if norm_domain and (
        clean_profile_url or clean_profile_slug or clean_rsshub_route or clean_feed_url or clean_platform == "substack"
    ):
        try:
            identity_row, _ = upsert_author_identity(
                author=author,
                domain=norm_domain,
                profile_url=clean_profile_url,
                profile_slug=clean_profile_slug,
                platform=clean_platform,
                rsshub_route=clean_rsshub_route,
                feed_url=clean_feed_url,
                verified_at=payload.verified_at,
                authoritative_snapshot=True,
            )
            authoritative_identity_ids.add(identity_row.id)
        except AuthorIdentityConflict:
            raise
        except ValueError:
            record_identity_conflict()

    for identity_url in payload.same_as[:25]:
        clean_identity_url = (identity_url or "").strip()
        if not clean_identity_url.startswith(("http://", "https://")):
            continue
        identity_platform, identity_slug = _identity_platform_and_slug(clean_identity_url)
        try:
            identity_row, _ = upsert_author_identity(
                author=author,
                domain=clean_identity_url,
                profile_url=clean_identity_url,
                profile_slug=identity_slug,
                platform=identity_platform,
                verified_at=payload.verified_at,
                authoritative_snapshot=True,
            )
            authoritative_identity_ids.add(identity_row.id)
        except AuthorIdentityConflict:
            # A new independent bibliography can still be admitted when
            # only an unrelated external alias conflicts. Never replace
            # existing identities or use that URL as evidence for a work.
            alias_domain = normalize_domain(clean_identity_url)
            if (
                not resolution.created
                or not payload.articles
                or not norm_domain
                or alias_domain == norm_domain
                or any(
                    normalize_domain(work.url) != norm_domain
                    or normalize_domain(work.evidence_url) == alias_domain
                    for work in payload.articles
                )
            ):
                raise
            author.same_as_urls = [url for url in author.same_as_urls if url != clean_identity_url]
            author.save(update_fields=["same_as_urls", "updated_at"])
            record_identity_conflict()
        except ValueError:
            record_identity_conflict()

    for source_feed in payload.source_feeds[:25]:
        clean_source_url = (source_feed.source_url or "").strip()
        if not clean_source_url.startswith(("http://", "https://")):
            continue
        source_platform, source_slug = _identity_platform_and_slug(clean_source_url)
        try:
            identity_row, _ = upsert_author_identity(
                author=author,
                domain=clean_source_url,
                profile_url=clean_source_url,
                profile_slug=source_slug,
                platform=(source_feed.platform or source_platform).strip()[:32] or source_platform,
                rsshub_route=(source_feed.rsshub_route or "").strip(),
                feed_url=(source_feed.feed_url or "").strip(),
                verified_at=payload.verified_at,
                authoritative_snapshot=True,
            )
            authoritative_identity_ids.add(identity_row.id)
        except AuthorIdentityConflict:
            raise
        except ValueError:
            record_identity_conflict()

    # The authoritative same_as snapshot is now in place: any stale same-name profile whose
    # first-party identity URLs overlap it is the same person under an older representation
    # and must be merged away rather than survive as a duplicate in the unified directory.
    merge_identity_overlap_duplicates(author)

    # Identity snapshots remain authoritative. Substack bibliographies are
    # rolling windows, so reconciliation protects their older works separately.
    if clean_platform == "substack" and norm_domain:
        # Later same_as/source rows may have supplied a generic web platform.
        author.identities.filter(domain=norm_domain).update(platform="substack")
    author.identities.exclude(id__in=authoritative_identity_ids).delete()

    upsert_author_articles(
        author,
        [a.model_dump() for a in payload.articles],
        acquisition_layer=payload.enrichment_layer.strip() or "edge_sync",
        # A filtered or still-paginating bibliography cannot disprove older credits.
        reconcile_snapshot=not payload.bibliography_incomplete,
        snapshot_at=payload.cached_at,
    )

    response_payload = get_author_registry_payload(author, domain=norm_domain)
    assert response_payload is not None
    return Status(200, AuthorRegistryResponseSchema(**response_payload))


@router.post(
    "/enrich",
    auth=worker_or_clerk_auth,
    response={200: AuthorEnrichResponseSchema, 400: ErrorResponseSchema},
    operation_id="enrichAuthorProfile",
)
def trigger_author_enrichment(request: Any, payload: AuthorEnrichRequestSchema):
    """Run two-layer enrichment (Layer 1 RSSHub/Native RSS -> Layer 2 Firecrawl Cloud) and record job."""
    clean_name = (payload.author or payload.display_name or "").strip()
    article_url = (payload.article_url or payload.url or "").strip()
    profile_url = payload.profile_url.strip()
    norm_domain = normalize_domain(payload.domain or profile_url or article_url)

    if payload.author_id is None and not clean_name and not norm_domain:
        return Status(
            400,
            ErrorResponseSchema(
                code="missing_author_identifier",
                message="Provide at least one of author_id, author/display_name, domain, or url.",
            ),
        )

    job, author_payload = enrich_author(
        author_id=payload.author_id,
        author_name=clean_name,
        domain=norm_domain,
        article_url=article_url,
        profile_url=profile_url,
        idempotency_key=payload.idempotency_key,
        force_refresh=payload.force_refresh,
    )
    return Status(
        200,
        AuthorEnrichResponseSchema(
            job_id=job.id,
            status=job.status,
            layer_used=job.layer_used,
            firecrawl_endpoints_used=list(job.firecrawl_endpoints_used or []),
            articles_discovered=job.articles_discovered,
            error_message=job.error_message,
            idempotency_key=job.idempotency_key,
            author=AuthorRegistryResponseSchema(**author_payload) if author_payload else None,
        ),
    )


@router.get(
    "/{author_id}/articles",
    auth=optional_clerk_auth,
    response={
        200: AuthorArticlesPageResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="getAuthorArticlesPage",
)
def get_author_articles(
    request: Any,
    author_id: UUID,
    cursor: str = Query(default="0"),
    limit: int = Query(default=DEFAULT_AUTHOR_PAGE_SIZE),
    kind: str = Query(default="all"),
):
    """Cursor-based paginated bibliography read for an author with optional content_kind filter."""
    raw_cursor = (cursor or "0").strip() or "0"
    if not raw_cursor.isdigit():
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_cursor",
                message="cursor must be a non-negative integer offset.",
            ),
        )
    offset = int(raw_cursor)
    page_limit = max(1, min(MAX_AUTHOR_PAGE_SIZE, int(limit)))

    normalized_kind = (kind or "all").strip().lower() or "all"
    if normalized_kind != "all" and normalized_kind not in VALID_AUTHOR_CONTENT_KINDS:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_content_kind",
                message="kind must be one of all, article, book, podcast, newsletter, x_article, video.",
            ),
        )

    author = AuthorProfile.objects.filter(id=author_id).first()
    if author is None:
        return Status(
            404,
            ErrorResponseSchema(
                code="author_not_found",
                message=f"Author {author_id} not found in Author Registry.",
            ),
        )

    page = get_author_articles_page(
        author,
        cursor=offset,
        limit=page_limit,
        kind=normalized_kind,
    )
    return Status(200, AuthorArticlesPageResponseSchema(**page))


@router.get(
    "/{author_id}",
    auth=optional_clerk_auth,
    response={200: AuthorRegistryResponseSchema, 404: ErrorResponseSchema},
    operation_id="getAuthorById",
)
def get_author_by_id(request: Any, author_id: UUID):
    """O(1) Author Registry V2 read by canonical author UUID."""
    cached = get_author_registry_payload(author_id=author_id)
    if cached is None:
        return Status(
            404,
            ErrorResponseSchema(
                code="author_not_found",
                message=f"Author {author_id} not found in Author Registry.",
            ),
        )
    return Status(200, AuthorRegistryResponseSchema(**cached))
