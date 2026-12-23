"""Bounded, read-only public article inventory for the scheduled Worker."""

from __future__ import annotations

from collections import Counter
from collections.abc import Iterable
from datetime import datetime, timedelta
from typing import Annotated, Literal, Self
from urllib.parse import urlsplit
from uuid import UUID

from django.db.models import Case, CharField, Exists, F, OuterRef, Q, QuerySet, When, Window
from django.db.models.functions import Lower, RowNumber, Substr
from django.utils import timezone
from ninja import Schema
from pydantic import ConfigDict, Field, model_validator

from apps.discovery import metadata_policy
from apps.discovery.models import (
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
)
from apps.discovery.public_metadata import (
    canonical_publisher_domain,
    first_party_host_matches,
    public_host,
    publisher_domain,
)
from apps.discovery.registry import (
    SUBSTACK_RSS_LAYER,
    is_substack_host,
    normalize_domain,
    substack_archive_domains,
    substack_identity_domains,
)
from apps.extraction.security import (
    get_extraction_blocklist_domains,
)
from apps.library.models import CanonicalArticle

_PAGE_SIZE = 250


class _PublicReadingWindow(Schema):
    model_config = ConfigDict(extra="forbid")

    cursor: str = Field(default="", max_length=36)
    limit: int = Field(default=100, ge=1, le=_PAGE_SIZE, strict=True)
    exclude_domains: list[Annotated[str, Field(max_length=253)]] = Field(
        default_factory=list, max_length=100
    )

    @model_validator(mode="after")
    def check_window(self) -> Self:
        if self.cursor and str(UUID(self.cursor)) != self.cursor:
            raise ValueError("Expected a canonical UUID cursor.")
        if any(not publisher_domain(domain) for domain in self.exclude_domains):
            raise ValueError("Expected bare domain names.")
        return self


class ReadingCandidateRequest(_PublicReadingWindow):
    lane: Literal["recent", "priority", "archive", "verify"]
    purpose: Literal["reading", "metadata", "revocations"] = "reading"
    ids: list[UUID] = Field(default_factory=list, max_length=_PAGE_SIZE)
    limited_domains: list[Annotated[str, Field(max_length=253)]] = Field(
        default_factory=list, max_length=50
    )

    @model_validator(mode="after")
    def check_selection(self) -> Self:
        if self.lane == "verify":
            if not self.ids or self.cursor:
                raise ValueError("Verification requires catalog IDs and no cursor.")
        elif self.ids:
            raise ValueError("IDs are only accepted for verification.")
        if self.purpose == "revocations" and self.lane != "verify":
            raise ValueError("Revocations require exact catalog IDs.")
        if self.lane == "recent" and self.cursor:
            raise ValueError("Recent arrivals do not accept a continuation.")
        if self.limited_domains and self.lane != "recent":
            raise ValueError("Only recent reviews accept limited domains.")
        for domain in self.limited_domains:
            if not publisher_domain(domain):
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


def _domain_suffixes(domains: Iterable[str]) -> set[str]:
    """Return every domain and parent domain suffix that could match an exclusion rule."""
    suffixes: set[str] = set()
    for domain in domains:
        candidate = domain
        while candidate:
            if candidate in suffixes:
                break
            suffixes.add(candidate)
            dot = candidate.find(".")
            if dot < 0:
                break
            candidate = candidate[dot + 1 :]
    return suffixes


def _is_excluded_domain(domain: str, excluded: set[str]) -> bool:
    """Check exact, parent-domain, or verified-alias membership in O(domain labels)."""
    if not excluded:
        return False
    canonical = canonical_publisher_domain(domain)
    candidates = [domain] if not canonical or canonical == domain else [domain, canonical]
    for root in candidates:
        candidate = root
        while candidate:
            if candidate in excluded:
                return True
            dot = candidate.find(".")
            if dot < 0:
                break
            candidate = candidate[dot + 1 :]
    return False


def _rolling_publications(domains: set[str]) -> set[str]:
    """Resolve custom RSS-only publications in bulk, including legacy archive ledgers."""
    suffixes = _domain_suffixes(domains)
    if not suffixes:
        return set()
    hosts = suffixes | {f"www.{domain}" for domain in suffixes}
    # Bound Substack identity checks to candidate domain suffixes plus non-hosted /feed aliases,
    # avoiding unbounded full-table scans of unrelated *.substack.com rows on every verify POST.
    identities = (
        AuthorIdentity.objects.filter(platform="substack")
        .annotate(_domain_lower=Lower("domain"))
        .filter(
            Q(_domain_lower__in=hosts)
            | (
                Q(feed_url__icontains="/feed")
                & ~Q(feed_url__icontains=".substack.com/")
                & ~Q(feed_url__icontains="//substack.com/")
            )
        )
        .values_list("domain", "feed_url")
    )
    found = substack_identity_domains(identities) & suffixes
    # A work can also have a bibliography source under a separate provenance UUID.
    feeds = DiscoverySource.objects.filter(
        Q(source_category=DiscoverySource.SourceCategory.SUBSTACK)
        | Q(source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED),
        site_domain__in=hosts,
    )
    found.update(
        d for d in (normalize_domain(raw) for raw in feeds.values_list("site_domain", flat=True)) if d in suffixes
    )
    # A personal primary site may hold the old archive cursor for an alias.
    # Both the primary and identity domain lookups use registry indexes.
    alias_owners = AuthorIdentity.objects.filter(domain__in=hosts).values("author_id")
    for urls in (
        AuthorProfile.objects.filter(Q(primary_domain__in=hosts) | Q(pk__in=alias_owners))
        .exclude(next_archive_urls=[])
        .values_list("next_archive_urls", flat=True)
    ):
        found.update(substack_archive_domains(urls) & suffixes)
    return found


def reading_text(title: str, summary: str) -> tuple[str, str]:
    """The exact text exposed to the Worker and checked when recording Jev labels."""
    return title.strip()[:500], summary[:420]


def _candidate(
    row: dict,
    excluded: set[str],
    *,
    domain_cache: dict[str, str] | None = None,
    substack_cache: dict[str, bool] | None = None,
) -> ReadingCandidate | None:
    url = row["canonical_url"]
    domain = public_host(url)
    if not domain:
        return None
    # Source names may be publisher aliases or author registry labels. The active
    # provenance UUID and the catalog, source and article hosts must all agree
    # via exact host, verified first-party alias, or safe non-shared subdomain.
    for key in ("source_domain", "source__site_domain", "article__source_domain"):
        raw_domain = row[key]
        if domain_cache is not None:
            resolved = domain_cache.get(raw_domain)
            if resolved is None:
                resolved = publisher_domain(raw_domain)
                domain_cache[raw_domain] = resolved
        else:
            resolved = publisher_domain(raw_domain)
        if not resolved or not first_party_host_matches(domain, resolved):
            return None
    feed_url = row["source__feed_url"]
    if substack_cache is not None:
        feed_is_substack = substack_cache.get(feed_url)
        if feed_is_substack is None:
            feed_is_substack = is_substack_host(feed_url)
            substack_cache[feed_url] = feed_is_substack
    else:
        feed_is_substack = is_substack_host(feed_url)
    if feed_is_substack or is_substack_host(domain):
        return None
    try:
        feed_host = (urlsplit(feed_url or "").hostname or "").lower().removesuffix(".")
    except ValueError:
        feed_host = ""
    if _is_excluded_domain(domain, excluded) or (
        feed_host and _is_excluded_domain(feed_host, excluded)
    ):
        return None
    title, summary = reading_text(row["title"], row["summary"])
    if not title:
        return None
    authors = row["authors"]
    author = authors[0] if isinstance(authors, list) and authors else ""
    if isinstance(author, dict):
        author = author.get("name", "")
    topics = row["topics"] if isinstance(row["topics"], list) else []
    cover = row["cover_image_url"]
    return ReadingCandidate.model_construct(
        id=row["id"],
        canonical_url=url,
        title=title,
        summary=summary,
        source_name=row["source_name"].strip() or domain,
        source_domain=domain,
        source_id=row["source_id"],
        author_name=author[:255] if isinstance(author, str) else "",
        published_at=row["published_at"],
        discovered_at=row["discovered_at"],
        topics=[t[:64] for t in topics[:20] if isinstance(t, str)],
        reading_time_minutes=row["reading_time_minutes"],
        cover_image_url=cover if cover and public_host(cover) else None,
        detected_language=row["detected_language"],
        quality_score=row["quality_score"],
    )


def _public_reading_rows(
    payload: _PublicReadingWindow,
    now: datetime,
    *,
    metadata: bool = False,
    full_reading: bool = False,
) -> tuple[QuerySet[CatalogItem], set[str]]:
    """All lanes and shadow inventory must start from the same public safeguards."""
    base_excluded = (
        set(get_extraction_blocklist_domains(payload.exclude_domains))
        | metadata_policy.DISCOVER_OWNER_PAYWALL_DOMAINS
    )
    excluded = set(base_excluded)
    for host in base_excluded:
        canonical = canonical_publisher_domain(host)
        if canonical:
            excluded.add(canonical)
    manual = ArticleDecision.objects.filter(catalog_item_id=OuterRef("pk"), manually_overridden=True)
    substack_rss = AuthorArticle.objects.filter(
        catalog_item_id=OuterRef("pk"), acquisition_layer=SUBSTACK_RSS_LAYER
    )
    rights_states = [
        CatalogItem.RightsState.METADATA_ONLY,
        CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
    ]
    access_states = [
        CanonicalArticle.AccessState.PUBLIC_FULL,
        CanonicalArticle.AccessState.METADATA_ONLY,
    ]
    if not full_reading:
        rights_states.append(CatalogItem.RightsState.PARTIAL_PREVIEW)
        access_states.append(CanonicalArticle.AccessState.PAYWALL_PREVIEW)
    # Filter common blocked hosts in SQL, then check subdomains and stored host
    # provenance on each bounded page. Never project any article body or user data.
    rows = (
        CatalogItem.objects.filter(
            ~Exists(manual),
            ~Exists(substack_rss),
            content_kind=CatalogItem.ContentKind.ARTICLE,
            triage_action=CatalogItem.TriageAction.PASS,
            is_dead_link=False,
            is_suppressed=False,
            canonical_duplicate_of__isnull=True,
            rights_state__in=rights_states,
            source__is_active=True,
            source__is_withdrawn=False,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__access_state__in=access_states,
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
    )
    return metadata_policy.exclude_owner_paywall_domains(rows), excluded


def _full_reading_rows(
    window: _PublicReadingWindow, now: datetime, *, metadata: bool = False,
) -> tuple[QuerySet[CatalogItem], set[str]]:
    """Keep lawful previews in the metadata catalog, never as full-read verification."""
    return _public_reading_rows(window, now, metadata=metadata, full_reading=True)


def _inventory_through(value: datetime, now: datetime) -> datetime:
    if timezone.is_naive(value) or value > now:
        raise ValueError("Discovery watermark must be an observed timezone-aware instant.")
    return value


class InventoryCoveragePage(Schema):
    """Private aggregate and opaque progress only. Distinct from a serving count."""

    scanned: int
    next_cursor: str
    counts: dict[str, int]


def _first_hold(row: dict, now: datetime) -> str:
    """Explain an excluded public metadata row without authorizing it."""
    if row["content_kind"] != CatalogItem.ContentKind.ARTICLE:
        return "other_kind"
    if row["canonical_duplicate_of_id"]:
        return "duplicate"
    if row["is_dead_link"] or row["is_suppressed"]:
        return "dead_or_hidden"
    if not row["source__is_active"] or row["source__is_withdrawn"]:
        return "inactive_source"
    if row["rights_state"] not in (
        CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL, CatalogItem.RightsState.METADATA_ONLY,
    ) or row["article__access_state"] not in (
        CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.METADATA_ONLY,
    ):
        return "rights_or_access_hold"
    if row["triage_action"] != CatalogItem.TriageAction.PASS:
        return "triage_hold"
    if row["published_at"] and row["published_at"] > now:
        return "not_yet_published"
    return "other_editorial_or_provenance_hold"


def _review_window(
    window: _PublicReadingWindow, now: datetime, through: datetime, after: datetime | None = None,
) -> tuple[list[dict], ReadingCandidatePage]:
    # Select the bounded ownerless keyset BEFORE the larger editorial joins.
    # A run of withheld records still consumes budget and advances progress.
    span = Q(discovered_at__lte=through)
    if after is not None:
        span &= Q(discovered_at__gt=after)
    public = CatalogItem.objects.filter(
        span,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        article__owner_user__isnull=True,
    )
    if window.cursor:
        public = public.filter(pk__gt=window.cursor)
    page = list(public.order_by("pk").values(
        "id", "content_kind", "canonical_duplicate_of_id", "is_dead_link", "is_suppressed",
        "source__is_active", "source__is_withdrawn", "rights_state", "article__access_state",
        "triage_action", "published_at",
    )[: window.limit + 1])
    next_cursor = str(page[window.limit - 1]["id"]) if len(page) > window.limit else ""
    page = page[:window.limit]
    items: list[ReadingCandidate] = []
    if page:
        rows, excluded = _full_reading_rows(window, now, metadata=True)
        current = rows.filter(span, pk__in=[row["id"] for row in page]).order_by("pk")
        items = _public_page(current, excluded, limit=window.limit, paged=False).items
    return page, ReadingCandidatePage(items=items, scanned=len(page), next_cursor=next_cursor)


def review_inventory_coverage(
    *,
    discovered_through: datetime,
    cursor: str = "",
    limit: int = 64,
    exclude_domains: list[str] | None = None,
) -> InventoryCoveragePage:
    """Bounded background diagnostics; this is not a feed or permission decision.

    Keep the same observed discovery cutoff for the whole walk. Later edits
    can change observed holds: this is not a transaction-wide database snapshot.
    """
    window = _PublicReadingWindow(cursor=cursor, limit=limit, exclude_domains=exclude_domains or [])
    if window.limit > 64:
        raise ValueError("Coverage pages cannot exceed 64 records.")
    now = timezone.now()
    page, approved = _review_window(window, now, _inventory_through(discovered_through, now))
    ready = {item.id for item in approved.items}
    counts = Counter(
        "metadata_ready" if row["id"] in ready else _first_hold(row, now) for row in page
    )
    return InventoryCoveragePage(scanned=approved.scanned, next_cursor=approved.next_cursor, counts=dict(counts))


def review_inventory_page(
    *,
    cursor: str = "",
    limit: int = 100,
    exclude_domains: list[str] | None = None,
    discovered_after: datetime | None = None,
    discovered_through: datetime | None = None,
) -> ReadingCandidatePage:
    """Private bounded sweep, independent of the daily work lanes, never a serving grant.

    New arrivals and archive imports both enter this walk. Resume using next_cursor
    even on an empty page; once exhausted, a new sweep also sees late lower UUIDs.
    The caller still needs current text, rubric and publication authority.
    """
    window = _PublicReadingWindow(cursor=cursor, limit=limit, exclude_domains=exclude_domains or [])
    now = timezone.now()
    through = _inventory_through(discovered_through or now, now)
    if discovered_after is not None and (
        timezone.is_naive(discovered_after) or discovered_after >= through
    ):
        raise ValueError("The lower discovery watermark must precede the upper bound.")
    _, page = _review_window(window, now, through, discovered_after)
    return page


def reading_candidate_page(payload: ReadingCandidateRequest) -> ReadingCandidatePage:
    """The Worker excludes admitted work before requesting first-publication checks."""
    # 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
    if payload.purpose == "revocations":
        raise ValueError("Scheduled article review has been retired.")
    now = timezone.now()
    cutoff = now - timedelta(days=7)
    # A preview can still be reviewed as public metadata during acquisition.
    # A preview cannot authorize first publication of a full article.
    if payload.purpose == "metadata":
        rows, excluded = _public_reading_rows(payload, now, metadata=True)
    else:
        gate = _full_reading_rows if payload.lane == "verify" else _public_reading_rows
        rows, excluded = gate(payload, now)
    paged = payload.lane in ("priority", "archive")
    if payload.lane == "recent":
        # UUID order can skip the entire overnight intake. Rebuild the bounded
        # window daily, using the catalog ID only to break timestamp ties.
        rows = rows.filter(
            rights_basis="author_feed_or_archive_metadata_only",
            published_at__gte=cutoff,
        )
        order = ["-discovered_at", "-published_at", "pk"]
        if payload.purpose == "reading" and payload.limited_domains:
            # Compatibility with old Workers only. A prior exact article refusal
            # cannot cap ordinary metadata qualification on a different URL.
            limited = {publisher_domain(host) for host in payload.limited_domains}
            host = Case(
                When(source_domain__istartswith="www.", then=Substr("source_domain", 5)),
                default=F("source_domain"),
                output_field=CharField(),
            )
            rows = rows.alias(
                publisher=Lower(host),
                publisher_rank=Window(RowNumber(), partition_by=Lower(host), order_by=order),
            ).filter(~Q(publisher__in=limited) | Q(publisher_rank=1))
        rows = rows.order_by(*order)
    elif payload.lane == "verify":
        rows = rows.filter(pk__in=payload.ids).order_by("pk")
    else:
        rows = rows.filter(Q(published_at__lt=cutoff) | Q(published_at__isnull=True)).order_by("pk")
        if payload.lane == "priority":
            rows = rows.filter(quality_score__gte=0.75)
        else:
            rows = rows.exclude(quality_score__gte=0.75)
        if payload.cursor:
            rows = rows.filter(pk__gt=payload.cursor)
    limit = len(payload.ids) if payload.lane == "verify" else payload.limit
    return _public_page(rows, excluded, limit=limit, paged=paged)


def _public_page(
    rows: QuerySet[CatalogItem], excluded: set[str], *, limit: int, paged: bool
) -> ReadingCandidatePage:
    scan_limit = limit + 1 if paged else limit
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
        )[:scan_limit]
    )
    # Keyset scans read one lookahead row. Their progress tracks examined
    # rows even when every destination fails verification.
    next_cursor = str(page[limit - 1]["id"]) if len(page) > limit else ""
    page = page[:limit]
    if page:
        candidate_domains = {
            d
            for row in page
            for d in (normalize_domain(row["source_domain"]), public_host(row["canonical_url"]))
            if d
        }
        excluded.update(_rolling_publications(candidate_domains))
    domain_cache: dict[str, str] = {}
    substack_cache: dict[str, bool] = {}
    return ReadingCandidatePage.model_construct(
        items=[
            item
            for row in page
            if (item := _candidate(row, excluded, domain_cache=domain_cache, substack_cache=substack_cache))
        ],
        next_cursor=next_cursor,
        scanned=len(page),
    )
