"""Authenticated Edge Worker -> PostgreSQL Discover catalog sync endpoints."""

from __future__ import annotations

import hashlib
import logging
from datetime import UTC, datetime
from typing import Any
from urllib.parse import urlsplit

from django.db import transaction
from django.utils import timezone
from django.utils.text import slugify
from ninja import Router, Schema, Status
from pydantic import Field

from apps.discovery.author_api import worker_secret_auth
from apps.discovery.jev.questions import CONTENT_FORMAT_CRITERIA, TIMELINESS_CRITERIA
from apps.discovery.models import AuthorIdentity, AuthorProfile, CatalogItem, DiscoverySource
from apps.discovery.registry import normalize_domain
from apps.discovery.service import _upsert_public_catalog_item
from apps.discovery.slugs import author_slug
from apps.library.api import ErrorResponseSchema

router = Router(tags=["discovery-catalog-sync"])
logger = logging.getLogger(__name__)

MAX_CATALOG_SYNC_BATCH = 100


class DiscoverCatalogSyncSourceSchema(Schema):
    slug: str
    name: str
    domain: str
    feed_url: str
    adapter: str = "rss"
    source_category: str = "independent_blog"
    topics: list[str] = Field(default_factory=list)
    daily_candidate_budget: int = 35


class DiscoverCatalogSyncItemSchema(Schema):
    canonical_url: str
    title: str
    summary: str = ""
    author_name: str = ""
    source_slug: str
    source_name: str
    source_domain: str
    cover_image_url: str | None = None
    detected_language: str = "en"
    topics: list[str] = Field(default_factory=list)
    reading_time_minutes: int = 5
    word_count: int = 1125
    published_at: datetime | None = None
    curation_at: datetime | None = None
    discovered_at: datetime | None = None
    content_kind: str = CatalogItem.ContentKind.ARTICLE
    external_guid: str | None = None
    audio_enclosure_url: str = ""
    duration_seconds: int | None = None
    metadata_enrichment_state: str | None = None
    metadata_enriched_at: datetime | None = None
    metadata_failure_reason: str | None = None
    quality_weight: float | None = None
    external_bookmarks: int | None = None
    jev_assessed: bool = False
    jev_intel_version: str | None = None
    jev_content_format: str | None = None
    jev_standalone_prob: float | None = None
    jev_timeliness_type: str | None = None
    jev_assessed_at: datetime | None = None
    jev_composite_score: float | None = None
    jev_triage_action: str | None = None


class DiscoverCatalogSyncBatchSchema(Schema):
    run_date: str
    sync_key: str
    sources: list[DiscoverCatalogSyncSourceSchema] = Field(default_factory=list)
    items: list[DiscoverCatalogSyncItemSchema] = Field(default_factory=list)


class DiscoverCatalogSyncResponseSchema(Schema):
    ok: bool
    run_date: str
    sync_key: str
    sources_upserted: int
    items_upserted: int
    skipped_items: int


class DiscoverCatalogSourceStateSchema(Schema):
    feed_url: str
    is_active: bool
    is_withdrawn: bool


class DiscoverCatalogSourceStatesResponseSchema(Schema):
    ok: bool
    sources: list[DiscoverCatalogSourceStateSchema]


class DiscoverCatalogSourceDirectoryEntrySchema(Schema):
    slug: str
    name: str
    domain: str
    feed_url: str
    adapter: str = "rss"
    source_category: str = "independent_blog"
    topics: list[str] = Field(default_factory=list)
    default_author: str | None = None
    kind: str = "publisher"
    quality_weight: float = 0.85
    typical_read_minutes: int = 10
    daily_candidate_budget: int = 35
    is_active: bool = True
    is_withdrawn: bool = False


class DiscoverCatalogSourceDirectoryResponseSchema(Schema):
    ok: bool
    sources: list[DiscoverCatalogSourceDirectoryEntrySchema]


def _aware_datetime(value: datetime) -> datetime:
    return timezone.make_aware(value, UTC) if timezone.is_naive(value) else value


def _author_name_key(name: str) -> str:
    return " ".join(name.casefold().split())


def _canonical_author_entry(entry: Any) -> dict[str, str] | None:
    if isinstance(entry, dict):
        name = str(entry.get("name") or "").strip()
    else:
        name = str(entry).strip()
    if not name:
        return None
    return {"name": name, "slug": author_slug(name)}


def _merge_author_entries(
    existing: list[Any] | None,
    incoming: list[dict[str, str]],
    *,
    placeholder_names: list[str] | None = None,
) -> list[dict[str, str]]:
    """Union catalog bylines while allowing a real byline to replace a publisher placeholder."""
    placeholder_keys = {
        _author_name_key(name)
        for name in (placeholder_names or [])
        if _author_name_key(name)
    }
    incoming_entries = [
        entry for entry in (_canonical_author_entry(raw) for raw in incoming) if entry is not None
    ]
    incoming_has_real_byline = any(
        _author_name_key(entry["name"]) not in placeholder_keys for entry in incoming_entries
    )

    merged: list[dict[str, str]] = []
    seen_names: set[str] = set()
    existing_entries = [
        entry for entry in (_canonical_author_entry(raw) for raw in (existing or [])) if entry is not None
    ]
    existing_has_real_byline = any(
        _author_name_key(entry["name"]) not in placeholder_keys for entry in existing_entries
    )
    if incoming_has_real_byline:
        existing_entries = [
            entry
            for entry in existing_entries
            if _author_name_key(entry["name"]) not in placeholder_keys
        ]
    elif existing_has_real_byline:
        incoming_entries = [
            entry
            for entry in incoming_entries
            if _author_name_key(entry["name"]) not in placeholder_keys
        ]
    for entry in [*existing_entries, *incoming_entries]:
        key = _author_name_key(entry["name"])
        if key in seen_names:
            continue
        seen_names.add(key)
        merged.append(entry)
    return merged


def _stored_edge_metadata_version(catalog_item: CatalogItem) -> datetime | None:
    raw = (catalog_item.ranking_features or {}).get("edge_metadata_enriched_at")
    if not raw:
        return None
    try:
        return _aware_datetime(datetime.fromisoformat(str(raw).replace("Z", "+00:00")))
    except (TypeError, ValueError):
        return None


def _parse_ranking_feature_datetime(raw: Any) -> datetime | None:
    if not raw:
        return None
    try:
        return _aware_datetime(datetime.fromisoformat(str(raw).replace("Z", "+00:00")))
    except (TypeError, ValueError):
        return None


def _stored_edge_jev_version(catalog_item: CatalogItem) -> datetime | None:
    return _parse_ranking_feature_datetime((catalog_item.ranking_features or {}).get("jev_assessed_at"))


def _source_kind_for_adapter(adapter: str, source_category: str) -> str:
    if adapter in {"hn_api", "hn_algolia"}:
        return DiscoverySource.SourceKind.HN_API
    if adapter == "apple_podcasts_episodes":
        return DiscoverySource.SourceKind.PODCAST_CHART
    if adapter == "xworkmind_ranking":
        return DiscoverySource.SourceKind.X_RANKING_FEED
    if source_category == DiscoverySource.SourceCategory.MEDIUM:
        return DiscoverySource.SourceKind.MEDIUM_CURATED
    if source_category == DiscoverySource.SourceCategory.SUBSTACK:
        return DiscoverySource.SourceKind.SUBSTACK_CURATED
    if source_category == DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED:
        return DiscoverySource.SourceKind.CURATED_LIST
    return DiscoverySource.SourceKind.RSS


def _adapter_for_source(source: DiscoverySource) -> str:
    if source.source_kind == DiscoverySource.SourceKind.HN_API:
        host = urlsplit(source.feed_url).hostname or ""
        return "hn_algolia" if host.lower() == "hn.algolia.com" else "hn_api"
    if source.source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
        return "apple_podcasts_episodes"
    if source.source_kind == DiscoverySource.SourceKind.X_RANKING_FEED:
        return "xworkmind_ranking"
    return "rss"


def _feed_identity_key(raw_url: str) -> str:
    try:
        parsed = urlsplit((raw_url or "").strip())
    except ValueError:
        return ""
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return ""
    host = parsed.hostname.lower().removeprefix("www.")
    path = parsed.path.rstrip("/").lower()
    return f"{host}{path}"


def _is_pollable_feed_url(raw_url: str) -> bool:
    try:
        parsed = urlsplit((raw_url or "").strip())
    except ValueError:
        return False
    return parsed.scheme in {"http", "https"} and bool(parsed.hostname)


@router.get(
    "/catalog/source-directory",
    auth=worker_secret_auth,
    response={200: DiscoverCatalogSourceDirectoryResponseSchema},
    operation_id="getDiscoverCatalogSourceDirectory",
)
def get_discover_catalog_source_directory(request: Any):
    """Expose PostgreSQL's operator-controlled source directory as the Edge polling projection."""
    authors_by_domain_feed: dict[str, dict[str, AuthorProfile]] = {}

    def remember_author_feed(author: AuthorProfile, feed_url: str) -> None:
        domain = normalize_domain(author.primary_domain)
        feed_key = _feed_identity_key(feed_url)
        if domain and feed_key:
            authors_by_domain_feed.setdefault(domain, {}).setdefault(feed_key, author)

    authors = list(AuthorProfile.objects.exclude(primary_domain="").only("id", "display_name", "primary_domain", "feed_url"))
    for author in authors:
        remember_author_feed(author, author.feed_url)
    author_ids = [author.id for author in authors]
    for identity in AuthorIdentity.objects.filter(author_id__in=author_ids).exclude(feed_url="").only("author_id", "feed_url"):
        author = next((candidate for candidate in authors if candidate.id == identity.author_id), None)
        if author:
            remember_author_feed(author, identity.feed_url)

    entries: list[DiscoverCatalogSourceDirectoryEntrySchema] = []
    used_slugs: set[str] = set()
    grouped_sources: dict[str, list[DiscoverySource]] = {}
    for row in DiscoverySource.objects.all().order_by("feed_url", "created_at"):
        grouped_sources.setdefault(row.feed_url, []).append(row)

    for feed_url, duplicates in grouped_sources.items():
        if not _is_pollable_feed_url(feed_url):
            continue
        edge_projection = next(
            (row for row in duplicates if row.discovery_method == "edge_discover_v2"), None
        )
        source = edge_projection or duplicates[0]
        lifecycle_is_active = all(row.is_active for row in duplicates)
        lifecycle_is_withdrawn = any(row.is_withdrawn for row in duplicates)
        domain = normalize_domain(source.site_domain)
        author = authors_by_domain_feed.get(domain, {}).get(_feed_identity_key(source.feed_url))
        base_slug = slugify(f"{source.name}-{domain}") or slugify(domain) or "source"
        slug = base_slug
        if slug in used_slugs:
            digest = hashlib.sha256(source.feed_url.encode("utf-8")).hexdigest()[:8]
            slug = f"{base_slug}-{digest}"
        used_slugs.add(slug)
        if source.source_kind == DiscoverySource.SourceKind.CURATED_LIST:
            kind = "curator"
        elif source.source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
            kind = "podcast"
        elif author:
            kind = "newsletter" if source.source_category == DiscoverySource.SourceCategory.SUBSTACK else "author"
        else:
            kind = "publisher"
        entries.append(
            DiscoverCatalogSourceDirectoryEntrySchema(
                slug=slug,
                name=source.name,
                domain=domain,
                feed_url=source.feed_url,
                adapter=_adapter_for_source(source),
                source_category=source.source_category,
                topics=list(source.default_topics or []),
                default_author=author.display_name if author else None,
                kind=kind,
                quality_weight=0.85,
                typical_read_minutes=10,
                daily_candidate_budget=max(1, source.daily_candidate_budget),
                is_active=lifecycle_is_active,
                is_withdrawn=lifecycle_is_withdrawn,
            )
        )
    return DiscoverCatalogSourceDirectoryResponseSchema(ok=True, sources=entries)


@router.get(
    "/catalog/source-states",
    auth=worker_secret_auth,
    response={200: DiscoverCatalogSourceStatesResponseSchema},
    operation_id="getDiscoverCatalogSourceStates",
)
def get_discover_catalog_source_states(request: Any):
    """Expose runtime source lifecycle state to the Edge poller without making R2 authoritative."""
    return DiscoverCatalogSourceStatesResponseSchema(
        ok=True,
        sources=[
            DiscoverCatalogSourceStateSchema(
                feed_url=source.feed_url,
                is_active=source.is_active,
                is_withdrawn=source.is_withdrawn,
            )
            for source in sorted(
                (
                    row
                    for row in DiscoverySource.objects.only("feed_url", "is_active", "is_withdrawn", "created_at")
                    if _is_pollable_feed_url(row.feed_url)
                ),
                key=lambda row: (row.feed_url, row.created_at),
            )
        ],
    )


@router.post(
    "/catalog/upsert-batch",
    auth=worker_secret_auth,
    response={200: DiscoverCatalogSyncResponseSchema, 400: ErrorResponseSchema},
    operation_id="upsertDiscoverCatalogBatch",
)
def upsert_discover_catalog_batch(request: Any, payload: DiscoverCatalogSyncBatchSchema):
    """Idempotently upsert Zone A public Edge catalog metadata into the authoritative PostgreSQL catalog.

    The Edge R2 snapshot remains a bounded serving cache; this endpoint is the expand-only
    replication path that keeps PostgreSQL as the long-term searchable catalog. Upserts are keyed
    by canonical URL hash, so Cloudflare Queues at-least-once redelivery is safe.
    """
    if len(payload.items) > MAX_CATALOG_SYNC_BATCH:
        return Status(
            400,
            ErrorResponseSchema(
                code="batch_too_large",
                message=f"Catalog sync batches are limited to {MAX_CATALOG_SYNC_BATCH} items.",
            ),
        )

    source_by_slug: dict[str, DiscoverySource] = {}
    for source_payload in payload.sources:
        source, created = DiscoverySource.objects.get_or_create(
            feed_url=source_payload.feed_url,
            defaults={
                "source_kind": _source_kind_for_adapter(source_payload.adapter, source_payload.source_category),
                "source_category": source_payload.source_category
                if source_payload.source_category in DiscoverySource.SourceCategory.values
                else DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
                "name": source_payload.name,
                "site_domain": source_payload.domain,
                "default_topics": source_payload.topics,
                "is_active": True,
                "display_scope": DiscoverySource.DisplayScope.METADATA_AND_EXCERPT,
                "discovery_method": "edge_discover_v2",
                "feed_verified_at": timezone.now(),
                "daily_candidate_budget": max(1, source_payload.daily_candidate_budget),
            },
        )
        if not created and source.discovery_method == "edge_discover_v2":
            # Edge metadata refreshes descriptive catalog facts only for rows the Edge projection
            # itself created. Runtime lifecycle and operator-curated directory rows remain
            # authoritative in PostgreSQL and must not be overwritten by the next poll batch.
            source.source_kind = _source_kind_for_adapter(source_payload.adapter, source_payload.source_category)
            source.source_category = (
                source_payload.source_category
                if source_payload.source_category in DiscoverySource.SourceCategory.values
                else DiscoverySource.SourceCategory.INDEPENDENT_BLOG
            )
            source.name = source_payload.name
            source.site_domain = source_payload.domain
            source.default_topics = source_payload.topics
            source.display_scope = DiscoverySource.DisplayScope.METADATA_AND_EXCERPT
            source.feed_verified_at = timezone.now()
            source.daily_candidate_budget = max(1, source_payload.daily_candidate_budget)
            source.save(
                update_fields=[
                    "source_kind",
                    "source_category",
                    "name",
                    "site_domain",
                    "default_topics",
                    "display_scope",
                    "feed_verified_at",
                    "daily_candidate_budget",
                    "updated_at",
                ]
            )
        elif not created:
            source.feed_verified_at = timezone.now()
            source.save(update_fields=["feed_verified_at", "updated_at"])
        source_by_slug[source_payload.slug] = source

    upserted = 0
    skipped = 0
    now = timezone.now()
    for item_payload in payload.items:
        try:
            preexisting_withdrawn = False
            preexisting_dead_link = False
            catalog_item = _upsert_public_catalog_item(
                raw_url=item_payload.canonical_url,
                title=item_payload.title,
                summary=item_payload.summary,
                authors=[item_payload.author_name] if item_payload.author_name else [],
                source=source_by_slug.get(item_payload.source_slug),
                source_name=item_payload.source_name,
                topics=item_payload.topics,
                detected_language=item_payload.detected_language,
                published_at=item_payload.published_at,
                word_count=item_payload.word_count,
                cover_image_url=item_payload.cover_image_url,
                quality_score=None,
                content_kind=item_payload.content_kind
                if item_payload.content_kind in CatalogItem.ContentKind.values
                else CatalogItem.ContentKind.ARTICLE,
                audio_enclosure_url=item_payload.audio_enclosure_url,
                article_access_state="metadata_only",
            )
            with transaction.atomic():
                catalog_item = CatalogItem.objects.select_for_update().get(pk=catalog_item.pk)
                preexisting_withdrawn = catalog_item.rights_state == CatalogItem.RightsState.WITHDRAWN
                preexisting_dead_link = catalog_item.is_dead_link
                stored_metadata_version = _stored_edge_metadata_version(catalog_item)
                incoming_metadata_version = (
                    _aware_datetime(item_payload.metadata_enriched_at)
                    if item_payload.metadata_enriched_at is not None
                    else None
                )
                stale_metadata_replay = stored_metadata_version is not None and (
                    incoming_metadata_version is None or incoming_metadata_version < stored_metadata_version
                )
                # The Edge snapshot is normally the freshest Zone A metadata projection, but queue/outbox
                # replay is at-least-once and can arrive after selective metadata enrichment. Compare the
                # per-item enrichment version before allowing replayed sparse metadata to overwrite it.
                if not stale_metadata_replay:
                    if item_payload.title.strip():
                        catalog_item.title = item_payload.title.strip()[:500]
                    if item_payload.summary.strip():
                        catalog_item.summary = item_payload.summary[:320]
                    # PostgreSQL is the long-term catalog: never erase an already recovered truthful cover or
                    # metadata field merely because a later Edge serving snapshot has not completed enrichment yet.
                    if item_payload.cover_image_url:
                        catalog_item.cover_image_url = item_payload.cover_image_url
                    if item_payload.author_name:
                        catalog_item.authors = _merge_author_entries(
                            catalog_item.authors,
                            [{"name": item_payload.author_name, "slug": author_slug(item_payload.author_name)}],
                            placeholder_names=[item_payload.source_name, catalog_item.source_name],
                        )
                    catalog_item.source = source_by_slug.get(item_payload.source_slug)
                    catalog_item.source_name = item_payload.source_name[:255]
                    catalog_item.source_domain = item_payload.source_domain[:255]
                    catalog_item.detected_language = item_payload.detected_language or "en"
                    catalog_item.topics = item_payload.topics
                    catalog_item.reading_time_minutes = max(1, item_payload.reading_time_minutes)
                    if item_payload.published_at is not None:
                        catalog_item.published_at = item_payload.published_at
                    catalog_item.discovered_at = item_payload.discovered_at or now
                    catalog_item.external_guid = item_payload.external_guid or ""
                    catalog_item.duration_seconds = item_payload.duration_seconds
                    catalog_item.audio_enclosure_url = item_payload.audio_enclosure_url or ""
                if not preexisting_withdrawn:
                    catalog_item.rights_state = CatalogItem.RightsState.METADATA_ONLY
                    catalog_item.rights_basis = "edge_discover_metadata_only"
                # Catalog replication is not a dead-link probe or editorial reinstatement path. Never clear
                # withdrawal/dead-link markers merely because a URL still appears in a later Edge snapshot.
                catalog_item.is_dead_link = preexisting_dead_link
                incoming_jev_version = (
                    _aware_datetime(item_payload.jev_assessed_at)
                    if item_payload.jev_assessed_at is not None
                    else None
                )
                stored_jev_version = _stored_edge_jev_version(catalog_item)
                stale_jev_replay = item_payload.jev_assessed and stored_jev_version is not None and (
                    incoming_jev_version is None or incoming_jev_version < stored_jev_version
                )
                incoming_triage_action = (
                    item_payload.jev_triage_action
                    if item_payload.jev_triage_action in CatalogItem.TriageAction.values
                    else None
                )
                # Catalog replication is never an editorial reinstatement path. A suppressed row may
                # receive fresher assessment evidence, but only an explicit editorial/manual action may
                # move it back into Discover recall.
                suppression_reactivation_blocked = (
                    incoming_triage_action is not None
                    and catalog_item.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
                    and incoming_triage_action != CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
                )
                can_apply_jev = item_payload.jev_assessed and not stale_jev_replay
                if can_apply_jev:
                    if item_payload.jev_composite_score is not None:
                        catalog_item.quality_score = max(0.0, min(1.0, item_payload.jev_composite_score))
                        catalog_item.quality_score_source = (
                            f"edge_jev_{item_payload.jev_intel_version}"
                            if item_payload.jev_intel_version
                            else "edge_jev_article_intel"
                        )
                    if incoming_triage_action and not suppression_reactivation_blocked:
                        catalog_item.triage_action = incoming_triage_action
                ranking_features = {
                    **(catalog_item.ranking_features or {}),
                    "edge_sync_key": payload.sync_key,
                    "edge_run_date": payload.run_date,
                }
                if stale_metadata_replay:
                    ranking_features["edge_stale_metadata_replay_skipped"] = True
                else:
                    ranking_features.update(
                        {
                            "edge_curation_at": item_payload.curation_at.isoformat() if item_payload.curation_at else None,
                            "edge_metadata_enrichment_state": item_payload.metadata_enrichment_state,
                            "edge_metadata_failure_reason": item_payload.metadata_failure_reason,
                        }
                    )
                    if incoming_metadata_version is not None:
                        ranking_features["edge_metadata_enriched_at"] = incoming_metadata_version.isoformat()
                    ranking_features.pop("edge_stale_metadata_replay_skipped", None)
                if item_payload.quality_weight is not None:
                    ranking_features["source_prior"] = max(0.0, min(1.0, item_payload.quality_weight))
                if item_payload.external_bookmarks is not None:
                    ranking_features["external_bookmarks"] = max(0, item_payload.external_bookmarks)
                if stale_jev_replay:
                    ranking_features["edge_stale_jev_replay_skipped"] = True
                else:
                    ranking_features.pop("edge_stale_jev_replay_skipped", None)
                if can_apply_jev:
                    if item_payload.jev_intel_version:
                        ranking_features["jev_intel_version"] = item_payload.jev_intel_version
                    if item_payload.jev_content_format in CONTENT_FORMAT_CRITERIA:
                        ranking_features["content_format"] = item_payload.jev_content_format
                    if item_payload.jev_standalone_prob is not None:
                        ranking_features["standalone_probability"] = max(
                            0.0, min(1.0, item_payload.jev_standalone_prob)
                        )
                    if item_payload.jev_timeliness_type in TIMELINESS_CRITERIA:
                        ranking_features["timeliness_type"] = item_payload.jev_timeliness_type
                    if incoming_jev_version is not None:
                        ranking_features["jev_assessed_at"] = incoming_jev_version.isoformat()
                    if item_payload.jev_composite_score is not None:
                        ranking_features["jev_composite_score"] = max(
                            0.0, min(1.0, item_payload.jev_composite_score)
                        )
                    if incoming_triage_action:
                        if suppression_reactivation_blocked:
                            ranking_features["jev_triage_action"] = catalog_item.triage_action
                            ranking_features["jev_replication_reactivation_blocked"] = incoming_triage_action
                        else:
                            ranking_features["jev_triage_action"] = incoming_triage_action
                            ranking_features.pop("jev_replication_reactivation_blocked", None)
                catalog_item.ranking_features = ranking_features
                catalog_item.save()
            upserted += 1
        except Exception:
            logger.exception("discover_catalog_sync_item_failed url=%s", item_payload.canonical_url)
            skipped += 1

    return Status(
        200,
        DiscoverCatalogSyncResponseSchema(
            ok=True,
            run_date=payload.run_date,
            sync_key=payload.sync_key,
            sources_upserted=len(source_by_slug),
            items_upserted=upserted,
            skipped_items=skipped,
        ),
    )
