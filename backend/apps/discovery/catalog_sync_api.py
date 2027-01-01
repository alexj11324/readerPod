"""Authenticated Edge Worker -> PostgreSQL Discover catalog sync endpoints."""

from __future__ import annotations

import copy
import hashlib
import json
import logging
import re
import time
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any, Literal
from uuid import UUID

from django.db import IntegrityError, transaction
from django.db.models import Exists, OuterRef, Q
from django.db.models.functions import Lower
from django.http import HttpResponse
from django.utils import timezone
from django.utils.text import slugify
from ninja import Query, Router, Schema, Status
from pydantic import Field

from apps.discovery.author_api import worker_secret_auth
from apps.discovery.author_arrivals import (
    AuthorArrivalBatch,
    AuthorArrivalResult,
    AuthorFeedDirectory,
    append_author_arrivals,
    author_feed_directory,
)
from apps.discovery.directory_authority import (
    DEFAULT_SOURCES_LIMIT,
    DEFAULT_WRITERS_LIMIT,
    DirectoryAuthorityResponseSchema,
    build_directory_authority,
)
from apps.discovery.jev.questions import CONTENT_FORMAT_CRITERIA, TIMELINESS_CRITERIA
from apps.discovery.metadata_policy import (
    discover_owner_paywall_held,
    exclude_owner_paywall_domains,
)
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDecision,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverDailyRunLedger,
    DiscoverySource,
)
from apps.discovery.operating_policy import OperatingPolicyUnavailable, read_operating_policy
from apps.discovery.operating_policy_api import (
    DiscoverOperatingPolicySchema,
)
from apps.discovery.operating_policy_api import (
    router as operating_policy_router,
)
from apps.discovery.public_metadata import (
    adapter_for_source_fields,
    directory_feed_key,
    feed_identity_key,
    first_party_host_matches,
    public_host,
)
from apps.discovery.reading_candidates import (
    ReadingCandidatePage,
    ReadingCandidateRequest,
    reading_candidate_page,
    reading_text,
)
from apps.discovery.registry import (
    editorial_candidates,
    is_substack_host,
    normalize_domain,
    parse_uuid,
    refresh_editorial_facets,
    substack_identity_domains,
)
from apps.discovery.service import (
    _upsert_public_catalog_item,
    normalize_topics,
)
from apps.discovery.slugs import author_slug
from apps.discovery.source_capture_review import (
    SourceCaptureEvidence,
    capture_settlement_digest,
    discover_polling_source_rows,
    preserve_source_reviews,
)
from apps.discovery.viewport_history_api import router as viewport_history_router
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import assert_safe_public_url, canonicalize_url
from apps.library.api import ErrorResponseSchema
from apps.library.models import CanonicalArticle

router = Router(tags=["discovery-catalog-sync"])
router.add_router("", viewport_history_router)
router.add_router("", operating_policy_router)
logger = logging.getLogger(__name__)

MAX_CATALOG_SYNC_BATCH = 100
SOURCE_VERIFICATION_REFRESH_INTERVAL = timedelta(minutes=15)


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
    manual_feed_url: str | None = Field(default=None, max_length=2048)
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
    reading_time_minutes: int = Field(default=0, ge=0)
    word_count: int = Field(default=0, ge=0)
    published_at: datetime | None = None
    curation_at: datetime | None = None
    discovered_at: datetime | None = None
    content_kind: str = CatalogItem.ContentKind.ARTICLE
    external_guid: str | None = None
    audio_enclosure_url: str = ""
    duration_seconds: int | None = None
    metadata_enrichment_state: str | None = None
    metadata_enriched_at: datetime | None = None
    metadata_completed_at: datetime | None = None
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
    jev_evidence_level: str | None = None
    jev_evidence_hash: str | None = None
    jev_answers: dict[str, Any] | None = None
    jev_primary_topic: str | None = None
    jev_secondary_topics: list[str] = Field(default_factory=list)
    jev_input_tokens: int | None = None
    jev_output_tokens: int | None = None
    jev_estimated_cost_usd: float | None = None
    jev_request_correlation_id: str | None = None
    jev_model_id: str | None = None


class DiscoverCatalogSyncRunSchema(Schema):
    generated_at: datetime
    completion_time_source: str | None = None
    item_identity_fingerprint: str | None = None
    source_count: int = 0
    synced_sources: int = 0
    skipped_inactive_sources: int = 0
    skipped_inactive_source_slugs: list[str] = Field(default_factory=list)
    failed_sources: int = 0
    failed_source_slugs: list[str] = Field(default_factory=list)
    item_count: int = 0
    daily_candidate_count: int = 0
    xworkmind_item_count: int = 0
    podcast_item_count: int = 0
    jev_route_mode: str | None = None
    jev_enriched_count: int = 0
    jev_total_assessed_count: int = 0
    jev_batch_request_count: int = 0
    jev_input_tokens: int = 0
    jev_output_tokens: int = 0
    jev_estimated_cost_usd: float = 0.0
    jev_last_error: str | None = None
    zero_background_ai: dict[str, int] = Field(default_factory=dict)
    source_capture: SourceCaptureEvidence | None = None
    source_capture_digest: str | None = Field(default=None, pattern=r"^[a-f0-9]{64}$")


class DiscoverCatalogSyncBatchSchema(Schema):
    run_date: str
    sync_key: str
    projection_version: datetime | None = None
    sources: list[DiscoverCatalogSyncSourceSchema] = Field(default_factory=list)
    items: list[DiscoverCatalogSyncItemSchema] = Field(default_factory=list)
    run: DiscoverCatalogSyncRunSchema | None = None


class DiscoverCatalogSyncResponseSchema(Schema):
    ok: bool
    run_date: str
    sync_key: str
    sources_upserted: int
    items_upserted: int
    skipped_items: int
    blocked_items: int = 0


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
    purpose: Literal["acquisition"] | None = None
    sources: list[DiscoverCatalogSourceDirectoryEntrySchema]
    operating_policy: DiscoverOperatingPolicySchema | None = None


def _aware_datetime(value: datetime) -> datetime:
    return timezone.make_aware(value, UTC) if timezone.is_naive(value) else value


def _parse_edge_generated_at(value: Any) -> datetime | None:
    if not value:
        return None
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None
    return _aware_datetime(parsed)


def _pydantic_json_dict(value: Any) -> dict[str, Any]:
    if hasattr(value, "model_dump"):
        return value.model_dump(mode="json")
    return value.dict()


def _completion_time_source_rank(value: Any) -> int:
    return 1 if value in {"run_completed_at", "daily_run_marker"} else 0


def _upsert_edge_daily_run_ledger(run_date: str, run: DiscoverCatalogSyncRunSchema) -> bool:
    """Replicate the Edge-owned daily collection run into the durable PostgreSQL audit ledger.

    Queue delivery is at-least-once and same-day force refreshes are legal. Trusted collection
    completion timestamps win over mutable legacy serving timestamps only when both revisions are
    known to describe the same item projection. Different or unknown projections use timestamp
    ordering so an older reconciled snapshot cannot erase a newer run. Within the same trust level
    the newest `generated_at` wins while equal/older replay remains idempotent. Exact Edge-native metrics are
    preserved in JSON because several legacy numeric columns predate the Edge-owned pipeline.
    """
    incoming_generated_at = _aware_datetime(run.generated_at)
    exact_metrics = _pydantic_json_dict(run)
    if run.source_capture is not None:
        # Omitted optional evidence stays omitted in older, exact receipts.
        # Otherwise a new default null would turn a replay into a false conflict.
        exact_metrics["source_capture"] = run.source_capture.model_dump(mode="json", exclude_unset=True)
    zero_ai = run.zero_background_ai or {}
    values = {
        "status": "completed",
        "sources_eligible": max(0, run.source_count),
        "sources_synced": max(0, run.synced_sources),
        "sources_skipped_inactive": max(0, run.skipped_inactive_sources),
        "sources_not_modified": 0,
        "sources_failed": max(0, run.failed_sources),
        "raw_candidates": max(0, run.daily_candidate_count),
        # For Edge-replicated rows this is the number of catalog entries materialized in that run's
        # serving snapshot, not necessarily net-new PostgreSQL rows. The exact semantics are recorded
        # in per_source_metrics rather than silently treating the Edge snapshot as the legacy Django pipeline.
        "items_created": max(0, run.item_count),
        "items_deduplicated_exact": 0,
        "items_deduplicated_semantic": 0,
        "jev_calls": max(0, run.jev_batch_request_count),
        "jev_skipped_duplicate": 0,
        "jev_input_tokens": max(0, run.jev_input_tokens),
        "jev_estimated_cost_usd": max(0.0, run.jev_estimated_cost_usd),
        "translation_calls": max(0, int(zero_ai.get("translation_calls", 0))),
        "summary_calls": max(0, int(zero_ai.get("summary_calls", 0))),
        "tts_calls": max(0, int(zero_ai.get("tts_calls", 0))),
        "stt_calls": max(0, int(zero_ai.get("stt_calls", 0))),
        "embedding_calls": max(0, int(zero_ai.get("embedding_calls", 0))),
        "google_ranking_calls": max(0, int(zero_ai.get("google_ranking_calls", 0))),
        "paid_search_calls": max(0, int(zero_ai.get("paid_search_calls", 0))),
        "paid_x_api_calls": max(0, int(zero_ai.get("paid_x_api_calls", 0))),
        "per_source_metrics": {
            "edge_snapshot": exact_metrics,
            "metric_semantics": {
                "items_created": "edge_snapshot_items_materialized_not_net_new",
                "sources_not_modified": "not_reported_by_edge_pipeline",
                "dedupe_counters": "not_reported_by_edge_pipeline",
            },
        },
        "completed_at": incoming_generated_at,
    }

    with transaction.atomic():
        ledger = (
            DiscoverDailyRunLedger.objects.select_for_update()
            .filter(run_date=run_date)
            .first()
        )
        if ledger is None:
            try:
                with transaction.atomic():
                    DiscoverDailyRunLedger.objects.create(
                        run_date=run_date,
                        started_at=incoming_generated_at,
                        **values,
                    )
                return True
            except IntegrityError:
                # Another concurrent sync worker won the initial run_date insert; re-lock its row
                # and apply the normal monotonicity/idempotency rules below instead of failing 500.
                ledger = (
                    DiscoverDailyRunLedger.objects.select_for_update()
                    .filter(run_date=run_date)
                    .first()
                )
                if ledger is None:
                    raise

        metrics = ledger.per_source_metrics or {}
        edge_snapshot = metrics.get("edge_snapshot") or {}
        exact_replay = edge_snapshot == exact_metrics
        if exact_replay:
            return True
        incoming_sealed = run.source_capture is not None
        stored_sealed = edge_snapshot.get("source_capture") is not None
        # A run without final settlement (old Worker or legacy projection)
        # cannot erase authoritative intake regardless of its generated time.
        # Its ordinary item upserts and legacy HTTP ACK remain unchanged.
        if stored_sealed and not incoming_sealed:
            return False
        if incoming_sealed == stored_sealed:
            stored_generated_at = _parse_edge_generated_at(edge_snapshot.get("generated_at")) or ledger.completed_at
            incoming_source_rank = _completion_time_source_rank(run.completion_time_source)
            stored_source_rank = _completion_time_source_rank(edge_snapshot.get("completion_time_source"))
            same_projection = bool(
                run.item_identity_fingerprint
                and edge_snapshot.get("item_identity_fingerprint")
                and run.item_identity_fingerprint == edge_snapshot.get("item_identity_fingerprint")
            )
            if same_projection and incoming_source_rank < stored_source_rank:
                return False
            if (
                (not same_projection or incoming_source_rank == stored_source_rank)
                and stored_generated_at is not None
                and incoming_generated_at < stored_generated_at
            ):
                return False
            if incoming_sealed and stored_generated_at == incoming_generated_at and incoming_source_rank <= stored_source_rank:
                return False  # Nonidentical source facts tied at the same authoritative cutoff.
        values["per_source_metrics"] = preserve_source_reviews(values["per_source_metrics"], metrics)
        for field, value in values.items():
            setattr(ledger, field, value)
        if ledger.started_at is None or incoming_generated_at < ledger.started_at:
            ledger.started_at = incoming_generated_at
        ledger.save()
        return True



EDGE_ARTICLE_INTEL_REQUIRED_ANSWER_KEYS = (
    "content_format",
    "is_standalone_reading",
    "is_promotional_dominant",
    "is_seo_filler_or_repetitive",
    "has_substantive_information",
    "fits_canonical_topic",
    "primary_topic",
    "timeliness_type",
    "substantive_depth_score",
)


def _complete_edge_article_intel_answers(answers: dict[str, Any]) -> bool:
    return all(answers.get(key) is not None for key in EDGE_ARTICLE_INTEL_REQUIRED_ANSWER_KEYS)

def _assessment_hash(item: DiscoverCatalogSyncItemSchema) -> str:
    digest = (item.jev_evidence_hash or "").strip().lower()
    if item.jev_assessed and len(digest) == 64 and all(c in "0123456789abcdef" for c in digest):
        return digest
    return ""


def _build_edge_article_decision(
    catalog_item: CatalogItem,
    item_payload: DiscoverCatalogSyncItemSchema,
) -> ArticleDecision | None:
    """Build the immutable Edge Jev decision row for one exact replicated evidence version."""
    answers = item_payload.jev_answers or {}
    question_set_version = item_payload.jev_intel_version or ""
    if (
        not item_payload.jev_assessed
        or not question_set_version
        or not _complete_edge_article_intel_answers(answers)
        or item_payload.jev_triage_action not in CatalogItem.TriageAction.values
    ):
        return None
    evidence_level = (
        item_payload.jev_evidence_level
        if item_payload.jev_evidence_level in ArticleDecision.EvidenceLevel.values
        else (
            ArticleDecision.EvidenceLevel.EXCERPT
            if len((item_payload.summary or "").strip()) >= 40
            else ArticleDecision.EvidenceLevel.METADATA_ONLY
        )
    )
    evidence_hash = _assessment_hash(item_payload)
    if not evidence_hash:
        return None
    content_hash = catalog_item.content_hash or catalog_item.url_hash
    idempotency_key = hashlib.sha256(
        f"{catalog_item.id}|v{catalog_item.content_version}|{evidence_level}|{evidence_hash[:16]}|{question_set_version}".encode()
    ).hexdigest()[:64]
    return ArticleDecision(
        catalog_item=catalog_item,
        idempotency_key=idempotency_key,
        content_hash=content_hash,
        content_version=catalog_item.content_version,
        visibility_scope="zone_a_public",
        evidence_level=evidence_level,
        evidence_hash=evidence_hash,
        model_id=(item_payload.jev_model_id or "jev-1.14.0")[:64],
        question_set_version=question_set_version,
        answers_json=answers,
        composite_score=item_payload.jev_composite_score,
        triage_action=item_payload.jev_triage_action,
        primary_topic=(item_payload.jev_primary_topic or "")[:64],
        secondary_topics=item_payload.jev_secondary_topics or [],
        content_type=item_payload.jev_content_format or "",
        audience_depth="",
        timeliness_type=item_payload.jev_timeliness_type or "",
        input_tokens=max(0, item_payload.jev_input_tokens or 0),
        output_tokens=max(0, item_payload.jev_output_tokens or 0),
        estimated_cost_usd=max(0.0, item_payload.jev_estimated_cost_usd or 0.0),
        status=ArticleDecision.DecisionStatus.COMPLETED,
        request_correlation_id=(item_payload.jev_request_correlation_id or "")[:64],
    )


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


def _publisher_placeholder_names(source: DiscoverySource | None, *names: str) -> list[str]:
    """Treat source-named bylines as placeholders only for publisher/aggregator sources.

    Podcast and independent-blog sources often use the actual creator as the show/site name;
    dropping that credit merely because it matches `source_name` would erase a real byline.
    """
    if source is None or source.source_category in {
        DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        DiscoverySource.SourceCategory.PODCAST_EPISODES,
    }:
        return []
    return [name for name in names if name]


def _stored_edge_metadata_version(catalog_item: CatalogItem) -> datetime | None:
    raw = (catalog_item.ranking_features or {}).get("edge_metadata_enriched_at")
    if not raw:
        return None
    try:
        return _aware_datetime(datetime.fromisoformat(str(raw).replace("Z", "+00:00")))
    except (TypeError, ValueError):
        return None


def _stored_edge_metadata_completion_version(catalog_item: CatalogItem) -> datetime | None:
    features = catalog_item.ranking_features or {}
    raw = features.get("edge_metadata_completed_at")
    if not raw and features.get("edge_metadata_enrichment_state") in {"succeeded", "no_cover"}:
        # Pre-completion-marker rows only stamped one terminal time for successful/no-cover states.
        raw = features.get("edge_metadata_enriched_at")
    if not raw:
        return None
    try:
        return _aware_datetime(datetime.fromisoformat(str(raw).replace("Z", "+00:00")))
    except (TypeError, ValueError):
        return None


def _stored_edge_projection_version(catalog_item: CatalogItem) -> datetime | None:
    raw = (catalog_item.ranking_features or {}).get("edge_projection_version")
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


_FAST_SLUG_STRIP_RE = re.compile(r"[^\w\s-]+")
_FAST_SLUG_DASH_RE = re.compile(r"[-\s]+")


def _fast_slugify(value: str) -> str:
    if value.isascii():
        return _FAST_SLUG_DASH_RE.sub("-", _FAST_SLUG_STRIP_RE.sub("", value.lower())).strip("-_")
    return slugify(value)


def _polling_sources(
    *,
    lifecycle_only: bool = False,
    acquisition: bool = False,
    source_kind: str | None = None,
) -> Iterator[DiscoverySource]:
    """An HTTP identifier is not sufficient evidence of a publisher feed."""
    rows = discover_polling_source_rows().order_by("feed_url", "created_at")
    if source_kind:
        rows = rows.filter(source_kind=source_kind)
    if lifecycle_only:
        rows = rows.only("feed_url", "is_active", "is_withdrawn")
    elif acquisition:
        rows = rows.only(
            "feed_url", "is_active", "is_withdrawn", "discovery_method", "site_domain",
            "source_category", "source_kind", "name", "daily_candidate_budget",
        )
    for row in rows:
        # Include real paused and withdrawn feeds to veto embedded defaults.
        if feed_identity_key(row.feed_url):
            yield row


@router.get(
    "/catalog/source-directory",
    auth=worker_secret_auth,
    response={200: DiscoverCatalogSourceDirectoryResponseSchema, 503: ErrorResponseSchema},
    operation_id="getDiscoverCatalogSourceDirectory",
)
def get_discover_catalog_source_directory(
    request: Any,
    purpose: Literal["acquisition"] | None = None,
    source_kind: str | None = None,
):
    """Expose PostgreSQL's operator-controlled source directory as the Edge polling projection."""
    normalized_source_kind = (source_kind or "").strip() or None
    operating_policy_dict: dict[str, Any] | None = None
    if purpose != "acquisition":
        try:
            operating_policy_dict = DiscoverOperatingPolicySchema(
                **read_operating_policy().to_dict()
            ).model_dump()
        except OperatingPolicyUnavailable:
            return Status(
                503,
                ErrorResponseSchema(
                    code="discover_operating_policy_unavailable",
                    message="Discover operating policy authority is unavailable or corrupted.",
                ),
            )

    is_acquisition = purpose == "acquisition"
    cols = (
        "feed_url",
        "is_active",
        "is_withdrawn",
        "discovery_method",
        "site_domain",
        "source_category",
        "source_kind",
        "name",
        "daily_candidate_budget",
    )
    if not is_acquisition:
        cols = (*cols, "default_topics")

    base_rows = discover_polling_source_rows().order_by("feed_url", "created_at")
    if normalized_source_kind:
        base_rows = base_rows.filter(source_kind=normalized_source_kind)

    norm_domain_cache: dict[str, str] = {}

    def cached_normalize_domain(raw_value: str) -> str:
        cached = norm_domain_cache.get(raw_value)
        if cached is not None:
            return cached
        norm = normalize_domain(raw_value)
        norm_domain_cache[raw_value] = norm
        return norm

    grouped_sources: dict[str, list[tuple[Any, ...]]] = {}
    source_domains: set[str] = set()
    for row in base_rows.values_list(*cols):
        feed_url = row[0]
        if not feed_identity_key(feed_url):
            continue
        grouped_sources.setdefault(feed_url, []).append(row)
        norm_domain = cached_normalize_domain(row[4])
        if norm_domain:
            source_domains.add(norm_domain)

    if not grouped_sources:
        return HttpResponse(
            json.dumps(
                {
                    "ok": True,
                    "purpose": purpose,
                    "sources": [],
                    "operating_policy": operating_policy_dict,
                },
                separators=(",", ":"),
            ),
            status=200,
            content_type="application/json",
        )

    authors_by_domain_feed: dict[str, dict[str, tuple[UUID, str] | None]] = {}

    def remember_author_feed(author_id: UUID, display_name: str, domain: str, feed_url: str) -> None:
        feed_key = directory_feed_key(feed_url)
        if domain and feed_key:
            claims = authors_by_domain_feed.setdefault(domain, {})
            prior = claims.setdefault(feed_key, (author_id, display_name))
            if prior and prior[0] != author_id:
                # A colliding exact claim is not a verified default byline.
                claims[feed_key] = None

    if normalized_source_kind == DiscoverySource.SourceKind.PODCAST_CHART:
        # Podcast charts are never Substack feeds and do not use author byline hydration.
        feed_only: set[str] = set()
    elif is_acquisition:
        # Body verification does not use authorship, titles or topics to grant
        # admission. Retain the positive platform veto via the indexed platform
        # column without AuthorProfile queries or LOWER(...)/ILIKE scans.
        feed_only = substack_identity_domains(
            AuthorIdentity.objects.filter(platform="substack").values_list("domain", "feed_url")
        )
    else:
        # Bound author/identity hydration to actual polling source domains instead of
        # loading every AuthorProfile and AuthorIdentity row in PostgreSQL.
        source_hosts = source_domains | {f"www.{domain}" for domain in source_domains}
        authors_by_id: dict[UUID, tuple[str, str]] = {}
        for author_id, display_name, primary_domain, feed_url in (
            AuthorProfile.objects.annotate(_primary_domain_lower=Lower("primary_domain"))
            .filter(_primary_domain_lower__in=source_hosts)
            .values_list("id", "display_name", "primary_domain", "feed_url")
        ):
            domain = cached_normalize_domain(primary_domain)
            if domain:
                authors_by_id[author_id] = (display_name, domain)
                if feed_url:
                    remember_author_feed(author_id, display_name, domain, feed_url)
        alias_filter = Q(platform="substack")
        if authors_by_id:
            alias_filter = alias_filter | (Q(author_id__in=authors_by_id.keys()) & ~Q(feed_url=""))
        aliases = (
            AuthorIdentity.objects.filter(alias_filter)
            .values_list("author_id", "feed_url", "platform", "domain")
        )
        substack_rows: list[tuple[str, str]] = []
        for author_id, feed_url, platform, alias_domain in aliases:
            if platform == "substack":
                substack_rows.append((alias_domain, feed_url))
            matched_author = authors_by_id.get(author_id)
            if matched_author and feed_url:
                remember_author_feed(author_id, matched_author[0], matched_author[1], feed_url)
        feed_only = substack_identity_domains(substack_rows)

    entries: list[dict[str, Any]] = []
    used_slugs: set[str] = set()
    domain_slug_cache: dict[str, str] = {}
    substack_host_cache: dict[str, bool] = {}

    def cached_is_substack_host(value: str) -> bool:
        cached = substack_host_cache.get(value)
        if cached is not None:
            return cached
        res = is_substack_host(value)
        substack_host_cache[value] = res
        return res

    # Row tuple layout:
    # (0:feed_url, 1:is_active, 2:is_withdrawn, 3:discovery_method, 4:site_domain,
    #  5:source_category, 6:source_kind, 7:name, 8:daily_candidate_budget, [9:default_topics])
    substack_category = DiscoverySource.SourceCategory.SUBSTACK
    substack_kind = DiscoverySource.SourceKind.SUBSTACK_CURATED
    curated_kind = DiscoverySource.SourceKind.CURATED_LIST
    podcast_kind = DiscoverySource.SourceKind.PODCAST_CHART

    for duplicates in grouped_sources.values():
        source = next((row for row in duplicates if row[3] == "edge_discover_v2"), duplicates[0])
        lifecycle_is_active = all(row[1] for row in duplicates)
        lifecycle_is_withdrawn = any(row[2] for row in duplicates)
        domain = cached_normalize_domain(source[4])
        feed_url = source[0]
        source_category = source[5]
        source_kind_val = source[6]
        source_name = source[7]
        daily_budget = source[8]

        if (
            domain in feed_only
            or domain == "substack.com"
            or domain.endswith(".substack.com")
            or any(
                row[5] == substack_category
                or row[6] == substack_kind
                or ("substack" in row[0].lower() and cached_is_substack_host(row[0]))
                for row in duplicates
            )
        ):
            category = substack_category
        else:
            category = source_category

        domain_claims = authors_by_domain_feed.get(domain) if authors_by_domain_feed else None
        author_claim = domain_claims.get(directory_feed_key(feed_url)) if domain_claims else None

        base_slug = _fast_slugify(f"{source_name}-{domain}")
        if not base_slug:
            base_slug = domain_slug_cache.get(domain)
            if base_slug is None:
                base_slug = _fast_slugify(domain) or "source"
                domain_slug_cache[domain] = base_slug
        slug = base_slug
        if slug in used_slugs:
            digest = hashlib.sha256(feed_url.encode("utf-8")).hexdigest()[:8]
            slug = f"{base_slug}-{digest}"
        used_slugs.add(slug)

        if source_kind_val == curated_kind:
            kind = "curator"
        elif source_kind_val == podcast_kind:
            kind = "podcast"
        elif author_claim:
            kind = "newsletter" if category == substack_category else "author"
        else:
            kind = "publisher"

        entries.append(
            {
                "slug": slug,
                "name": source_name,
                "domain": domain,
                "feed_url": feed_url,
                "adapter": adapter_for_source_fields(source_kind_val, feed_url),
                "source_category": category,
                "topics": [] if is_acquisition else list(source[9] or []),
                "default_author": author_claim[1] if author_claim else None,
                "kind": kind,
                "quality_weight": 0.85,
                "typical_read_minutes": 10,
                "daily_candidate_budget": daily_budget if daily_budget > 1 else 1,
                "is_active": lifecycle_is_active,
                "is_withdrawn": lifecycle_is_withdrawn,
            }
        )

    return HttpResponse(
        json.dumps(
            {
                "ok": True,
                "purpose": purpose,
                "sources": entries,
                "operating_policy": operating_policy_dict,
            },
            separators=(",", ":"),
        ),
        status=200,
        content_type="application/json",
    )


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
            for source in _polling_sources(lifecycle_only=True)
        ],
    )


@router.get(
    "/catalog/directory-authority",
    auth=worker_secret_auth,
    response={200: DirectoryAuthorityResponseSchema},
    operation_id="getDiscoverCatalogDirectoryAuthority",
)
def get_discover_catalog_directory_authority(
    request: Any,
    response: HttpResponse,
    limit: int = Query(default=DEFAULT_SOURCES_LIMIT),
    writers_limit: int = Query(default=DEFAULT_WRITERS_LIMIT),
):
    """Expose Zone A non-PII live source and writer authority metrics from PostgreSQL."""
    response.headers["Cache-Control"] = "private, no-store"
    return build_directory_authority(limit=limit, writers_limit=writers_limit)


@router.get(
    "/catalog/author-feeds",
    auth=worker_secret_auth,
    response=AuthorFeedDirectory,
    operation_id="getPublicAuthorFeeds",
)
def get_public_author_feeds(request: Any):
    """Expose active, attributable RSS/Atom channels to the scheduled Worker."""
    return author_feed_directory()


@router.post(
    "/catalog/author-arrivals",
    auth=worker_secret_auth,
    response={200: AuthorArrivalResult, 409: ErrorResponseSchema},
    operation_id="appendPublicAuthorArrivals",
)
def append_public_author_arrivals(request: Any, payload: AuthorArrivalBatch):
    """Admit recent public feed metadata without reconciling a snapshot."""
    result = append_author_arrivals(payload)
    if result is None:
        return Status(409, ErrorResponseSchema(code="stale_author_feed", message="Author feed no longer eligible."))
    return Status(200, result)


@router.post(
    "/catalog/reading-candidates",
    auth=worker_secret_auth,
    response={200: ReadingCandidatePage, 410: ErrorResponseSchema},
    operation_id="getPublicReadingCandidates",
)
def get_public_reading_candidates(request: Any, payload: ReadingCandidateRequest, response: HttpResponse):
    """Read candidate metadata for acquisition and first publication only."""
    if payload.purpose == "revocations":
        # Legacy pollers must see an unavailable operation, never a false all-clear.
        response.headers["Cache-Control"] = "private, no-store"
        return Status(410, ErrorResponseSchema(
            code="reading_revocations_retired", message="Scheduled article review has been retired.",
        ))
    trace = request.headers.get("X-ReaderPod-Reading-Verify-Trace", "")
    if payload.lane != "verify" or payload.purpose != "reading" or not re.fullmatch(r"[0-9a-f]{32}", trace):
        return reading_candidate_page(payload)

    # The router has already authenticated the Worker. This marker correlates
    # request stages; it does not authorize any additional work or data.
    started = time.monotonic_ns()
    logger.warning("readerpod_reading_verify trace=%s stage=django outcome=enter elapsed_ms=0", trace)
    outcome = "failed"
    try:
        result = reading_candidate_page(payload)
        outcome = "reply"
        return result
    finally:
        logger.warning(
            "readerpod_reading_verify trace=%s stage=django outcome=%s elapsed_ms=%d",
            trace, outcome, (time.monotonic_ns() - started) // 1_000_000,
        )


class EditorialBackfillRequest(Schema):
    cursor: str = Field(default="", max_length=36)


class EditorialBackfillResponse(Schema):
    next_cursor: str
    scanned: int
    updated: int
    with_subtopics: int
    with_entities: int


_EDITORIAL_PAGE_SIZE = 250


@router.post(
    "/catalog/editorial-backfill",
    auth=worker_secret_auth,
    response={200: EditorialBackfillResponse, 400: ErrorResponseSchema},
    operation_id="backfillDiscoverEditorialFacets",
)
def backfill_editorial_facets(request: Any, payload: EditorialBackfillRequest):
    candidates = editorial_candidates().order_by("pk")
    if payload.cursor:
        cursor = parse_uuid(payload.cursor)
        if cursor is None:
            return Status(400, ErrorResponseSchema(code="invalid_cursor", message="Expected a UUID cursor."))
        candidates = candidates.filter(pk__gt=cursor)
    ids = list(candidates.values_list("pk", flat=True)[:_EDITORIAL_PAGE_SIZE])
    result = EditorialBackfillResponse(next_cursor="", **refresh_editorial_facets(ids))
    if len(ids) == _EDITORIAL_PAGE_SIZE and candidates.filter(pk__gt=ids[-1]).exists():
        result.next_cursor = str(ids[-1])
    return Status(200, result)


class PendingAuthorItem(Schema):
    canonical_url: str
    title: str
    summary: str
    source_slug: str = "author-bibliography"
    source_name: str
    source_domain: str
    content_kind: str
    topics: list[str]


class PendingAuthorResponse(Schema):
    items: list[PendingAuthorItem]


def _unassessed_items():
    decisions = ArticleDecision.objects.filter(catalog_item_id=OuterRef("pk")).filter(
        Q(status=ArticleDecision.DecisionStatus.COMPLETED) | Q(manually_overridden=True)
    )
    return (
        CatalogItem.objects.filter(~Exists(decisions))
        .exclude(quality_score_source__startswith="edge_jev_")
        .exclude(quality_score_source__startswith="jev:")
        .exclude(ranking_features__has_any_keys=["jev_assessed_at", "jev_intel_version", "jev_qset", "jev_composite_score"])
    )


@router.get(
    "/catalog/author-pending",
    auth=worker_secret_auth,
    response=PendingAuthorResponse,
    operation_id="getPendingAuthorCatalogItems",
)
def get_pending_author_catalog_items(request: Any, since: datetime):
    """Bounded public metadata for the internal Worker Jev refresh."""
    rows = (
        exclude_owner_paywall_domains(
            _unassessed_items()
            .filter(
                discovered_at__gte=_aware_datetime(since),
                rights_basis="author_feed_or_archive_metadata_only",
                rights_state=CatalogItem.RightsState.METADATA_ONLY,
                article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                article__access_state__in=[
                    CanonicalArticle.AccessState.METADATA_ONLY,
                    CanonicalArticle.AccessState.PUBLIC_FULL,
                    CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                ],
                is_suppressed=False,
                is_dead_link=False,
            )
            .filter(Q(source__isnull=True) | Q(source__is_active=True, source__is_withdrawn=False))
            .exclude(triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER)
        )
        .order_by("-discovered_at", "pk")
        .values("canonical_url", "title", "summary", "source_name", "source_domain", "content_kind", "topics")[:50]
    )
    return {"items": list(rows)}


def _apply_edge_assessment(
    catalog_item: CatalogItem, item_payload: DiscoverCatalogSyncItemSchema, ranking_features: dict[str, Any],
    incoming_jev_version: datetime | None, incoming_triage_action: str | None, suppression_reactivation_blocked: bool,
) -> None:
    if item_payload.jev_composite_score is not None:
        catalog_item.quality_score = max(0.0, min(1.0, item_payload.jev_composite_score))
        catalog_item.quality_score_source = (
            f"edge_jev_{item_payload.jev_intel_version}"
            if item_payload.jev_intel_version
            else "edge_jev_article_intel"
        )
    if incoming_triage_action and not suppression_reactivation_blocked:
        catalog_item.triage_action = incoming_triage_action
    if digest := _assessment_hash(item_payload):
        ranking_features["edge_jev_evidence_hash"] = digest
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


def _add_missing_assessment(existing: CatalogItem, item: DiscoverCatalogSyncItemSchema) -> None:
    if not item.jev_assessed or not _unassessed_items().filter(pk=existing.pk).exists():
        return
    decision = _build_edge_article_decision(existing, item)
    if decision is not None:
        # Persist together with the assessment marker. A failed write must
        # leave the work eligible for retry and never overwrite manual review.
        prior = ArticleDecision.objects.select_for_update().filter(idempotency_key=decision.idempotency_key).first()
        if prior:
            if prior.manually_overridden or prior.status == ArticleDecision.DecisionStatus.COMPLETED:
                return
            decision.pk = prior.pk
            decision.created_at = prior.created_at
        decision.save(force_update=prior is not None)
    features = {}
    action = item.jev_triage_action if item.jev_triage_action in CatalogItem.TriageAction.values else None
    assessed_at = _aware_datetime(item.jev_assessed_at) if item.jev_assessed_at else timezone.now()
    fields = ["topics", "ranking_features"]
    if existing.quality_score is None and not existing.quality_score_source:
        fields.extend(["quality_score", "quality_score_source"])
    if existing.triage_action == CatalogItem.TriageAction.PASS:
        fields.append("triage_action")
    _apply_edge_assessment(existing, item, features, assessed_at, action, False)
    existing.ranking_features = {**features, **(existing.ranking_features or {})}
    additions = normalize_topics([*item.topics, item.jev_primary_topic or "", *item.jev_secondary_topics])
    existing.topics = [*existing.topics, *(topic for topic in additions if topic not in existing.topics)]
    existing.save(update_fields=fields)


def _refresh_existing_topics(
    item: DiscoverCatalogSyncItemSchema, source: DiscoverySource | None, *, jev_refresh: bool,
    reading_refresh: bool = False,
) -> CatalogItem | Literal[False] | None:
    """Return the accepted row, False for a blocked row, None for a new URL."""
    if source is not None and (not source.is_active or source.is_withdrawn):
        return False
    url_host = public_host(item.canonical_url) if reading_refresh else ""
    if reading_refresh and (
        not item.source_domain
        or not url_host
        or not first_party_host_matches(url_host, item.source_domain)
    ):
        return False
    _, url_hash = canonicalize_url(assert_safe_public_url(item.canonical_url))
    # Check before the general upsert, which can also fill missing summaries,
    # covers and canonical article metadata. Lock until the caller commits.
    if reading_refresh:
        # Scheduled assessment may only label the exact public evidence the
        # Worker saw. Missing, manually reviewed or stale rows never fall through
        # to general insertion, even if the link was deleted during processing.
        existing = (
            editorial_candidates()
            .filter(
                url_hash=url_hash, canonical_url=item.canonical_url,
                content_kind=CatalogItem.ContentKind.ARTICLE, triage_action=CatalogItem.TriageAction.PASS,
                source__is_active=True, source__is_withdrawn=False,
                article__canonical_url=item.canonical_url, article__url_hash=url_hash,
                article__owner_user__isnull=True, article__source_type=CanonicalArticle.SourceType.WEB,
            )
            .select_related("source").select_for_update(of=("self", "source")).first()
        )
        if (
            not existing or item.source_slug != f"catalog-{existing.source_id}"
            or not first_party_host_matches(url_host, existing.source_domain)
            or not first_party_host_matches(url_host, existing.source.site_domain)
            or not first_party_host_matches(item.source_domain, existing.source.site_domain)
            or (item.title, item.summary) != reading_text(existing.title, existing.summary)
        ):
            return False
        _add_missing_assessment(existing, item)
        return existing
    existing = (
        CatalogItem.objects.select_related("article", "source")
        .defer("article__content_json")
        .select_for_update(of=("self",))
        .filter(url_hash=url_hash)
        .first()
    )
    if existing is None:
        return None
    if (
        existing.rights_state in {CatalogItem.RightsState.WITHDRAWN, CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL}
        or existing.is_dead_link
        or existing.is_suppressed
        or existing.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
        or existing.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
        or (existing.source_id and (not existing.source.is_active or existing.source.is_withdrawn))
    ):
        return False
    if jev_refresh:
        _add_missing_assessment(existing, item)
    elif not existing.topics:
        topics = normalize_topics(item.topics)
        if topics:
            CatalogItem.objects.filter(pk=existing.pk).update(topics=topics)
    return existing


_ALLOWED_SYNC_ARTICLE_ACCESS_STATES = frozenset(
    {
        CanonicalArticle.AccessState.PUBLIC_FULL,
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.METADATA_ONLY,
    }
)

_SYNC_TRACKED_CATALOG_FIELDS = (
    "title",
    "summary",
    "source_name",
    "source_domain",
    "cover_image_url",
    "authors",
    "detected_language",
    "published_at",
    "topics",
    "reading_time_minutes",
    "discovered_at",
    "external_guid",
    "duration_seconds",
    "audio_enclosure_url",
    "quality_score",
    "quality_score_source",
    "triage_action",
    "ranking_features",
)

_SYNC_MUTABLE_CATALOG_FIELDS = frozenset({"authors", "topics", "ranking_features"})


def _catalog_field_changed(before: Any, after: Any) -> bool:
    if isinstance(before, datetime) and isinstance(after, datetime):
        return _aware_datetime(before) != _aware_datetime(after)
    return before != after


@router.post(
    "/catalog/upsert-batch",
    auth=worker_secret_auth,
    response={200: DiscoverCatalogSyncResponseSchema, 400: ErrorResponseSchema, 409: ErrorResponseSchema},
    operation_id="upsertDiscoverCatalogBatch",
)
def upsert_discover_catalog_batch(request: Any, payload: DiscoverCatalogSyncBatchSchema, response: HttpResponse):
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

    source_capture = payload.run.source_capture if payload.run else None
    capture_digest = None
    if source_capture is not None:
        capture_digest = capture_settlement_digest(
            payload.run_date, source_capture.model_dump(mode="json", exclude_unset=True),
        )
    if source_capture is not None and (
        not payload.run or payload.run.source_capture_digest != capture_digest
        or payload.sync_key != f"full:{payload.run_date}:run" or payload.items or payload.sources
        or _aware_datetime(payload.run.generated_at).astimezone(UTC).date().isoformat() != payload.run_date
        or (source_capture.completion == "verified_empty") != (payload.run.item_count == 0)
    ):
        return Status(400, ErrorResponseSchema(
            code="source_capture_not_final", message="Source capture evidence requires final intake settlement.",
        ))

    jev_refresh = payload.sync_key.startswith("jev-refresh:")
    reading_refresh = payload.sync_key.startswith("jev-refresh:reading:")
    manual_refresh = payload.sync_key.startswith("free-refresh:manual:")
    selective_refresh = jev_refresh or payload.sync_key.startswith("free-refresh:")
    source_by_slug: dict[str, DiscoverySource] = {}
    # Reading assessments never register a source, including on a stale retry.
    sources_to_sync = [] if reading_refresh or manual_refresh else payload.sources
    sync_now = timezone.now()
    verification_cutoff = sync_now - SOURCE_VERIFICATION_REFRESH_INTERVAL
    existing_sources_by_feed_url = (
        {
            existing_source.feed_url: existing_source
            for existing_source in DiscoverySource.objects.filter(
                feed_url__in=[s.feed_url for s in sources_to_sync]
            )
        }
        if sources_to_sync
        else {}
    )
    for source_payload in sources_to_sync:
        target_budget = max(1, source_payload.daily_candidate_budget)
        source = existing_sources_by_feed_url.get(source_payload.feed_url)
        created = False
        if source is None:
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
                    "feed_verified_at": sync_now,
                    "daily_candidate_budget": target_budget,
                },
            )
            existing_sources_by_feed_url[source_payload.feed_url] = source
        if selective_refresh:
            source_by_slug[source_payload.slug] = source
            continue
        verification_stale = source.feed_verified_at is None or source.feed_verified_at < verification_cutoff
        if not created and source.discovery_method == "edge_discover_v2":
            # Edge metadata refreshes descriptive catalog facts only for rows the Edge projection
            # itself created. Runtime lifecycle and operator-curated directory rows remain
            # authoritative in PostgreSQL and must not be overwritten by the next poll batch.
            # A derived snapshot may tighten a channel to feed-only. It is
            # not authority to rebind its host, expand scope or clear a hold.
            update_fields: list[str] = []
            feed_only = source_payload.source_category == DiscoverySource.SourceCategory.SUBSTACK
            if feed_only and source.source_category != DiscoverySource.SourceCategory.SUBSTACK:
                source.source_category = DiscoverySource.SourceCategory.SUBSTACK
                update_fields.append("source_category")
            if source.name != source_payload.name:
                source.name = source_payload.name
                update_fields.append("name")
            if source.default_topics != source_payload.topics:
                source.default_topics = source_payload.topics
                update_fields.append("default_topics")
            if source.daily_candidate_budget != target_budget:
                source.daily_candidate_budget = target_budget
                update_fields.append("daily_candidate_budget")
            if verification_stale or update_fields:
                source.feed_verified_at = sync_now
                update_fields.extend(["feed_verified_at", "updated_at"])
                source.save(update_fields=update_fields)
        elif not created and verification_stale:
            source.feed_verified_at = sync_now
            source.save(update_fields=["feed_verified_at", "updated_at"])
        source_by_slug[source_payload.slug] = source

    upserted = 0
    blocked = 0
    skipped = 0
    now = timezone.now()
    facet_ids: list[UUID] = []
    decision_rows: list[ArticleDecision] = []

    # Hoist the inactive/withdrawn alias query outside the per-item loop so
    # manual_refresh executes at most once per batch instead of once per item.
    blocked_alias_keys: set[str] | None = None

    # Bulk pre-fetch existing CatalogItem (+ CanonicalArticle via select_related)
    # and missing CanonicalArticle rows for the whole batch before iterating.
    item_canonical_by_idx: dict[int, tuple[str, str]] = {}
    prefetched_items_by_hash: dict[str, CatalogItem] = {}
    prefetched_articles_by_hash: dict[str, CanonicalArticle] = {}
    if payload.items and not reading_refresh:
        batch_url_hashes: list[str] = []
        for idx, item_payload in enumerate(payload.items):
            try:
                safe_url = assert_safe_public_url(item_payload.canonical_url)
                canonical_url, url_hash = canonicalize_url(safe_url)
            except Exception:
                continue
            item_canonical_by_idx[idx] = (canonical_url, url_hash)
            batch_url_hashes.append(url_hash)
        unique_url_hashes = list(dict.fromkeys(batch_url_hashes))
        if unique_url_hashes:
            prefetched_items_by_hash = {
                row.url_hash: row
                for row in CatalogItem.objects.select_related("article")
                .defer("article__content_json")
                .filter(url_hash__in=unique_url_hashes)
            }
            missing_item_hashes = [h for h in unique_url_hashes if h not in prefetched_items_by_hash]
            if missing_item_hashes:
                prefetched_articles_by_hash = {
                    art.url_hash: art
                    for art in CanonicalArticle.objects.filter(
                        url_hash__in=missing_item_hashes,
                        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                    )
                }

    for idx, item_payload in enumerate(payload.items):
        try:
            with transaction.atomic():
                declared_source = source_by_slug.get(item_payload.source_slug)
                if manual_refresh:
                    # A captured URL list cannot enroll or reactivate a feed.
                    # Lock the current exact feed before any catalog mutation.
                    exact = item_payload.manual_feed_url or ""
                    declared_source = DiscoverySource.objects.select_for_update().filter(
                        feed_url=exact, is_active=True, is_withdrawn=False,
                    ).exclude(
                        source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED,
                    ).exclude(discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD).first()
                    exact_key = directory_feed_key(exact)
                    if declared_source and exact_key:
                        if blocked_alias_keys is None:
                            blocked_alias_keys = {
                                key
                                for alias_url in discover_polling_source_rows()
                                .filter(Q(is_active=False) | Q(is_withdrawn=True))
                                .values_list("feed_url", flat=True)
                                if (key := directory_feed_key(alias_url))
                            }
                        has_blocked_alias = exact_key in blocked_alias_keys
                    else:
                        has_blocked_alias = False
                    if (
                        not declared_source
                        or not feed_identity_key(exact)
                        or has_blocked_alias
                        or any(
                            discover_owner_paywall_held(value) or evaluate_extraction_policy(value).is_blocklisted
                            for value in (
                                exact,
                                declared_source.site_domain,
                                item_payload.source_domain,
                                item_payload.canonical_url,
                            )
                        )
                    ):
                        blocked += 1
                        continue
                    if declared_source.display_scope == DiscoverySource.DisplayScope.METADATA_ONLY:
                        item_payload = item_payload.model_copy(update={"summary": "", "cover_image_url": None})
                    source_by_slug[item_payload.source_slug] = declared_source
                if selective_refresh:
                    accepted = _refresh_existing_topics(
                        item_payload, declared_source,
                        jev_refresh=jev_refresh, reading_refresh=reading_refresh,
                    )
                    if accepted is not None:
                        if accepted:
                            if jev_refresh:
                                facet_ids.append(accepted.pk)
                            upserted += 1
                        else:
                            blocked += 1
                        continue
                canonical_info = item_canonical_by_idx.get(idx)
                url_hash = canonical_info[1] if canonical_info is not None else None
                prefetched_item = prefetched_items_by_hash.get(url_hash) if url_hash else None
                catalog_item: CatalogItem | None = None
                if prefetched_item is not None:
                    locked_item = (
                        CatalogItem.objects.select_related("article")
                        .defer("article__content_json")
                        .select_for_update(of=("self",))
                        .filter(pk=prefetched_item.pk)
                        .first()
                    )
                    if (
                        locked_item is not None
                        and locked_item.article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
                        and locked_item.article.access_state in _ALLOWED_SYNC_ARTICLE_ACCESS_STATES
                    ):
                        catalog_item = locked_item
                if catalog_item is None:
                    created_or_found = _upsert_public_catalog_item(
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
                        # Existing fields belong to the locked, ordered projection below.
                        fill_missing_metadata=False,
                        initial_rights_basis="edge_discover_metadata_only",
                        existing_article=prefetched_articles_by_hash.get(url_hash) if url_hash else None,
                    )
                    catalog_item = (
                        CatalogItem.objects.select_related("article")
                        .defer("article__content_json")
                        .select_for_update(of=("self",))
                        .get(pk=created_or_found.pk)
                    )
                declared = source_by_slug.get(item_payload.source_slug)
                if catalog_item.source_id and (declared is None or declared.pk != catalog_item.source_id):
                    # A second source at the same URL does not own the original grant.
                    transaction.set_rollback(True)
                    blocked += 1
                    continue
                original_values = {
                    field: (
                        copy.deepcopy(getattr(catalog_item, field))
                        if field in _SYNC_MUTABLE_CATALOG_FIELDS
                        else getattr(catalog_item, field)
                    )
                    for field in _SYNC_TRACKED_CATALOG_FIELDS
                }
                stored_metadata_version = _stored_edge_metadata_version(catalog_item)
                stored_metadata_completion_version = _stored_edge_metadata_completion_version(catalog_item)
                incoming_metadata_version = (
                    _aware_datetime(item_payload.metadata_enriched_at)
                    if item_payload.metadata_enriched_at is not None
                    else None
                )
                incoming_metadata_completion_version = (
                    _aware_datetime(item_payload.metadata_completed_at)
                    if item_payload.metadata_completed_at is not None
                    else None
                )
                if incoming_metadata_completion_version is None and item_payload.metadata_enrichment_state in {
                    "succeeded",
                    "no_cover",
                }:
                    # Older Edge replicas only stamped the terminal success/no-cover time.
                    incoming_metadata_completion_version = incoming_metadata_version
                stale_metadata_replay = stored_metadata_version is not None and (
                    incoming_metadata_version is None or incoming_metadata_version < stored_metadata_version
                )
                stored_projection_version = _stored_edge_projection_version(catalog_item)
                incoming_projection_version = (
                    _aware_datetime(payload.projection_version) if payload.projection_version is not None else None
                )
                stale_projection_replay = (
                    stored_projection_version is not None
                    and incoming_projection_version is not None
                    and incoming_projection_version < stored_projection_version
                )
                metadata_completion_is_newer = incoming_metadata_completion_version is not None and (
                    stored_metadata_completion_version is None
                    or incoming_metadata_completion_version > stored_metadata_completion_version
                )
                metadata_projection_stale = stale_projection_replay and not metadata_completion_is_newer
                incoming_jev_version = (
                    _aware_datetime(item_payload.jev_assessed_at)
                    if item_payload.jev_assessed_at is not None
                    else None
                )
                stored_jev_version = _stored_edge_jev_version(catalog_item)
                recorded_hash = (catalog_item.ranking_features or {}).get("edge_jev_evidence_hash")
                incoming_hash = _assessment_hash(item_payload)
                newer_score = incoming_jev_version is not None and (
                    stored_jev_version is None or incoming_jev_version > stored_jev_version
                )
                stale_jev_replay = item_payload.jev_assessed and (
                    stale_projection_replay
                    or bool(recorded_hash and (
                        not incoming_hash or (incoming_hash != recorded_hash and not newer_score)
                    ))
                    or (
                        stored_jev_version is not None
                        and (incoming_jev_version is None or incoming_jev_version < stored_jev_version)
                    )
                )
                # The feed and its assessment own the evidence. A delayed cover
                # task can improve display data, never an already scored title
                # or an intentionally empty excerpt. Preserve legacy unscored
                # enrichment and accept fresh feed revisions independently.
                fresh_assessment = bool(incoming_hash) and newer_score and not stale_jev_replay
                update_inputs = fresh_assessment or (
                    not recorded_hash and not stale_metadata_replay and not metadata_projection_stale
                )
                if update_inputs:
                    if item_payload.title.strip():
                        catalog_item.title = item_payload.title.strip()[:500]
                    if fresh_assessment or item_payload.summary.strip():
                        catalog_item.summary = item_payload.summary[:420]
                    if not stale_projection_replay and declared and catalog_item.source_id == declared.pk:
                        catalog_item.source_name = item_payload.source_name[:255]
                        catalog_item.source_domain = item_payload.source_domain[:255]
                if not stale_metadata_replay:
                    if not stale_projection_replay or metadata_completion_is_newer:
                        # PostgreSQL is the long-term catalog: never erase an already recovered truthful cover or
                        # metadata field merely because a later Edge serving snapshot has not completed enrichment yet.
                        if item_payload.cover_image_url:
                            catalog_item.cover_image_url = item_payload.cover_image_url
                        if item_payload.author_name:
                            source = source_by_slug.get(item_payload.source_slug)
                            catalog_item.authors = _merge_author_entries(
                                catalog_item.authors,
                                [{"name": item_payload.author_name, "slug": author_slug(item_payload.author_name)}],
                                placeholder_names=_publisher_placeholder_names(
                                    source,
                                    item_payload.source_name,
                                    catalog_item.source_name,
                                ),
                            )
                        catalog_item.detected_language = item_payload.detected_language or "en"
                        if item_payload.published_at is not None:
                            catalog_item.published_at = item_payload.published_at
                    if not stale_projection_replay:
                        if (
                            item_payload.word_count > 0
                            and catalog_item.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
                            and catalog_item.article.word_count == 0
                        ):
                            # Extraction owns known counts. Metadata may only fill a still-unknown count.
                            updated_article_rows = CanonicalArticle.objects.filter(
                                pk=catalog_item.article_id,
                                access_state=CanonicalArticle.AccessState.METADATA_ONLY,
                                word_count=0,
                            ).update(word_count=item_payload.word_count)
                            if updated_article_rows:
                                catalog_item.article.word_count = item_payload.word_count
                        catalog_item.topics = item_payload.topics
                        if item_payload.reading_time_minutes:
                            catalog_item.reading_time_minutes = item_payload.reading_time_minutes
                        catalog_item.discovered_at = item_payload.discovered_at or now
                        catalog_item.external_guid = item_payload.external_guid or ""
                        catalog_item.duration_seconds = item_payload.duration_seconds
                        catalog_item.audio_enclosure_url = item_payload.audio_enclosure_url or ""
                # Rights, legal basis, withdrawal and source identity belong
                # to the locked row. Metadata replay is never a grant or revocation.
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
                ranking_features = {
                    **(catalog_item.ranking_features or {}),
                    "edge_sync_key": payload.sync_key,
                    "edge_run_date": payload.run_date,
                }
                if incoming_projection_version is not None and not stale_projection_replay:
                    ranking_features["edge_projection_version"] = incoming_projection_version.isoformat()
                if stale_projection_replay:
                    ranking_features["edge_stale_projection_replay_skipped"] = True
                else:
                    ranking_features.pop("edge_stale_projection_replay_skipped", None)
                if stale_metadata_replay or metadata_projection_stale:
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
                    if incoming_metadata_completion_version is not None:
                        ranking_features["edge_metadata_completed_at"] = incoming_metadata_completion_version.isoformat()
                    ranking_features.pop("edge_stale_metadata_replay_skipped", None)
                if not stale_projection_replay:
                    if item_payload.quality_weight is not None:
                        ranking_features["source_prior"] = max(0.0, min(1.0, item_payload.quality_weight))
                    if item_payload.external_bookmarks is not None:
                        ranking_features["external_bookmarks"] = max(0, item_payload.external_bookmarks)
                if stale_jev_replay:
                    ranking_features["edge_stale_jev_replay_skipped"] = True
                else:
                    ranking_features.pop("edge_stale_jev_replay_skipped", None)
                if can_apply_jev:
                    _apply_edge_assessment(
                        catalog_item, item_payload, ranking_features, incoming_jev_version,
                        incoming_triage_action, suppression_reactivation_blocked,
                    )
                catalog_item.ranking_features = ranking_features
                changed_fields = [
                    field
                    for field in _SYNC_TRACKED_CATALOG_FIELDS
                    if _catalog_field_changed(original_values[field], getattr(catalog_item, field))
                ]
                if changed_fields:
                    catalog_item.save(update_fields=[*changed_fields, "updated_at"])
            prefetched_items_by_hash[catalog_item.url_hash] = catalog_item
            facet_ids.append(catalog_item.pk)
            if can_apply_jev:
                decision = _build_edge_article_decision(catalog_item, item_payload)
                if decision is not None:
                    decision_rows.append(decision)
            upserted += 1
        except Exception:
            logger.exception("discover_catalog_sync_item_failed url=%s", item_payload.canonical_url)
            skipped += 1

    if decision_rows:
        try:
            # A complete decision row is immutable for one article/content/evidence/question-set version.
            # Incomplete rows are repairable audit artifacts: replace them with a complete re-evaluation
            # of the same evidence, but never overwrite manual review rows.
            incoming_by_key = {row.idempotency_key: row for row in decision_rows}
            existing_by_key = {
                row.idempotency_key: row
                for row in ArticleDecision.objects.filter(idempotency_key__in=incoming_by_key.keys())
            }
            new_rows: list[ArticleDecision] = []
            repaired_rows: list[ArticleDecision] = []
            for incoming in decision_rows:
                existing = existing_by_key.get(incoming.idempotency_key)
                if existing is None:
                    new_rows.append(incoming)
                    continue
                if (
                    not existing.manually_overridden
                    and not _complete_edge_article_intel_answers(existing.answers_json or {})
                    and _complete_edge_article_intel_answers(incoming.answers_json or {})
                ):
                    incoming.pk = existing.pk
                    incoming.created_at = existing.created_at
                    repaired_rows.append(incoming)
            with transaction.atomic():
                ArticleDecision.objects.bulk_create(new_rows, ignore_conflicts=True)
                for incoming in repaired_rows:
                    # Manual review may be saved after the initial read. Recheck the flag in the
                    # database predicate so the conditional write itself cannot overwrite it.
                    ArticleDecision.objects.filter(
                        pk=incoming.pk,
                        manually_overridden=False,
                    ).update(
                        catalog_item=incoming.catalog_item,
                        content_hash=incoming.content_hash,
                        content_version=incoming.content_version,
                        visibility_scope=incoming.visibility_scope,
                        evidence_level=incoming.evidence_level,
                        evidence_hash=incoming.evidence_hash,
                        model_id=incoming.model_id,
                        question_set_version=incoming.question_set_version,
                        answers_json=incoming.answers_json,
                        composite_score=incoming.composite_score,
                        triage_action=incoming.triage_action,
                        primary_topic=incoming.primary_topic,
                        secondary_topics=incoming.secondary_topics,
                        content_type=incoming.content_type,
                        audience_depth=incoming.audience_depth,
                        timeliness_type=incoming.timeliness_type,
                        input_tokens=incoming.input_tokens,
                        output_tokens=incoming.output_tokens,
                        estimated_cost_usd=incoming.estimated_cost_usd,
                        status=incoming.status,
                        request_correlation_id=incoming.request_correlation_id,
                    )
        except Exception:
            logger.exception("discover_catalog_sync_decision_bulk_write_failed count=%s", len(decision_rows))
            skipped += len(decision_rows)

    if facet_ids:
        refresh_editorial_facets(list(dict.fromkeys(facet_ids)))

    if payload.run is not None and not selective_refresh:
        stored = _upsert_edge_daily_run_ledger(payload.run_date, payload.run)
        if source_capture is not None:
            if not stored:
                response.headers["X-ReaderPod-Source-Capture-Superseded"] = f"{source_capture.outbox_fingerprint}:{capture_digest}"
                response.headers["Cache-Control"] = "private, no-store"
                return Status(409, ErrorResponseSchema(
                    code="source_capture_superseded", message="Newer authoritative source evidence is already recorded.",
                ))
            response.headers["X-ReaderPod-Source-Capture-Final"] = f"{source_capture.outbox_fingerprint}:{capture_digest}"
            response.headers["Cache-Control"] = "private, no-store"

    return Status(
        200,
        DiscoverCatalogSyncResponseSchema(
            ok=True,
            run_date=payload.run_date,
            sync_key=payload.sync_key,
            sources_upserted=len(source_by_slug),
            items_upserted=upserted,
            skipped_items=skipped,
            blocked_items=blocked,
        ),
    )
