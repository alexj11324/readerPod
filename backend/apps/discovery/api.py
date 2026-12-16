import hmac
from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from django.http import HttpResponse
from django.utils.cache import patch_vary_headers
from ninja import Header, Query, Router, Schema, Status
from ninja.security.base import AuthBase
from pydantic import Field

from apps.accounts.auth import ClerkBearerAuth, _get_worker_shared_secret
from apps.accounts.models import UserProfile
from apps.discovery.service import (
    MIN_VALID_DWELL_SECONDS,
    VALID_SECTION_KEYS,
    build_discover_feed,
    completed_window_positions,
    get_discover_section_page,
    get_dismissed_counts,
    get_or_create_preferences,
    get_related_catalog_items,
    record_discover_url_signal,
    record_engagement_event,
    record_published_reading_event,
    reset_personalization,
    submit_feedback,
    update_preferences,
)
from apps.library.api import ErrorResponseSchema

router = Router(tags=["discovery"])

DiscoverSectionKeyLiteral = Literal[
    "top_picks",
    "for_you",
    "because_you_read",
    "trending",
    "favorite_authors",
    "timeless_classics",
]
PersonalizationStateLiteral = Literal[
    "personalized",
    "cold_start_anonymous",
    "cold_start_new_user",
    "personalization_disabled",
]
SectionLayoutLiteral = Literal["carousel_hero", "carousel_standard", "carousel_compact"]
ReasonTypeLiteral = Literal[
    "editorial_pick",
    "external_trending",
    "platform_trending",
    "because_you_read",
    "favorite_author",
    "topic_match",
    "lexical_interest_match",
    "timeless_classic",
]
FeedbackActionLiteral = Literal["not_interested", "undo_not_interested"]
FeedbackTargetTypeLiteral = Literal["article", "author", "source", "topic"]
ResetScopeLiteral = Literal["history", "dismissals", "all"]
EngagementEventTypeLiteral = Literal[
    "valid_read",
    "completion",
    "favorite",
    "highlight",
    "share",
    "valid_listen",
]


class _AnonymousSentinel:
    """Marker returned by OptionalClerkBearerAuth when no Authorization header is sent."""


ANONYMOUS = _AnonymousSentinel()


class OptionalClerkBearerAuth(AuthBase):
    """Allows unauthenticated Zone A cold-start requests while still validating Bearer tokens if sent."""

    openapi_type = "http"
    openapi_scheme = "bearer"

    def __init__(self) -> None:
        self._bearer = ClerkBearerAuth()

    def __call__(self, request: Any) -> UserProfile | _AnonymousSentinel | None:
        auth_header = request.headers.get("Authorization") or request.META.get("HTTP_AUTHORIZATION")
        if not auth_header:
            return ANONYMOUS
        parts = auth_header.split(" ", 1)
        if len(parts) != 2 or parts[0].lower() != "bearer":
            return None
        return self._bearer.authenticate(request, parts[1].strip())


optional_clerk_auth = OptionalClerkBearerAuth()


class AuthorSchema(Schema):
    name: str
    slug: str
    author_id: UUID | None = None
    avatar_url: str | None = None


class RecommendationReasonSchema(Schema):
    reason_type: ReasonTypeLiteral
    label: str
    is_external_signal: bool
    anchor_article_id: UUID | None = None


class DiscoverCardSchema(Schema):
    catalog_item_id: UUID
    article_id: UUID
    canonical_url: str
    title: str
    summary: str
    translated_title: str | None = None
    translated_summary: str | None = None
    translation_disclosure: str | None = None
    authors: list[AuthorSchema]
    primary_author_id: UUID | None = None
    author_avatar_url: str | None = None
    source_name: str
    source_domain: str
    cover_image_url: str | None = None
    detected_language: str
    topics: list[str]
    reading_time_minutes: int
    published_at: datetime | None = None
    content_kind: str = "article"
    audio_enclosure_url: str | None = None
    duration_seconds: int | None = None
    reason: RecommendationReasonSchema
    is_saved: bool


class DiscoverSectionSchema(Schema):
    section_key: DiscoverSectionKeyLiteral
    title: str
    subtitle: str | None = None
    layout: SectionLayoutLiteral
    has_more: bool
    cards: list[DiscoverCardSchema]


class DiscoverFeedResponseSchema(Schema):
    personalization_state: PersonalizationStateLiteral
    generated_at: datetime
    sections: list[DiscoverSectionSchema]
    dismissed_article_urls: list[str] = Field(default_factory=list)


class DiscoverSectionPageResponseSchema(Schema):
    section_key: DiscoverSectionKeyLiteral
    title: str
    cards: list[DiscoverCardSchema]
    next_cursor: str | None = None


class DiscoverFeedbackRequestSchema(Schema):
    action: FeedbackActionLiteral
    target_type: FeedbackTargetTypeLiteral
    target_value: str = Field(min_length=1, max_length=255)


class DiscoverFeedbackResponseSchema(Schema):
    applied: bool
    target_type: FeedbackTargetTypeLiteral
    target_value: str


class DismissedCountsSchema(Schema):
    articles: int
    authors: int
    sources: int
    topics: int


class DiscoverPreferencesResponseSchema(Schema):
    personalization_enabled: bool
    preferred_topics: list[str]
    dismissed_counts: DismissedCountsSchema
    last_reset_at: datetime | None = None


class DiscoverPreferencesUpdateRequestSchema(Schema):
    personalization_enabled: bool | None = None
    preferred_topics: list[str] | None = Field(default=None, max_length=20)


class ResetPersonalizationRequestSchema(Schema):
    scope: ResetScopeLiteral


UrlSignalTypeLiteral = Literal["open", "save", "thumbs_up", "thumbs_down", "dismiss", "undo_not_interested"]


class DiscoverUrlSignalRequestSchema(Schema):
    item_url: str
    signal: UrlSignalTypeLiteral
    section: str | None = None
    topics: list[str] | None = None
    source_domain: str | None = None
    user_id: str | None = None
    timestamp: datetime | None = None


class DiscoverUrlSignalResponseSchema(Schema):
    accepted: bool


class PublishedReadSchema(Schema):
    event_type: Literal["valid_read", "completion"]
    dwell_seconds: int = Field(strict=True, ge=MIN_VALID_DWELL_SECONDS, le=86400)
    session_id: UUID | None = None
    occurred_at: datetime | None = None


class PublishedReadReceiptSchema(Schema):
    accepted: bool
    event_type: Literal["valid_read", "completion"]
    content_source: Literal["published_public_prose_v1"] = "published_public_prose_v1"
    session_id: UUID | None = None


class EngagementEventRequestSchema(Schema):
    catalog_item_id: UUID
    event_type: EngagementEventTypeLiteral
    dwell_seconds: int | None = Field(default=None, ge=0)


class EngagementEventResponseSchema(Schema):
    accepted: bool


def _get_optional_user(request: Any) -> UserProfile | None:
    auth = getattr(request, "auth", None)
    return auth if isinstance(auth, UserProfile) else None


def _confirm_private_discovery_policy(response: HttpResponse) -> None:
    """Static capability only. No identity, count, token, submission or reading history."""
    response["X-ReaderPod-Discover-Policy"] = "completed-v3"
    from readerpod.release_readiness import mounted_artifact_id
    artifact = mounted_artifact_id()
    if artifact:
        response["X-ReaderPod-Django-Artifact"] = artifact
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"


def _get_required_user(request: Any) -> UserProfile:
    auth = getattr(request, "auth", None)
    if not isinstance(auth, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return auth


def _serialize_preferences(user: UserProfile) -> DiscoverPreferencesResponseSchema:
    pref = get_or_create_preferences(user)
    counts = get_dismissed_counts(user)
    return DiscoverPreferencesResponseSchema(
        personalization_enabled=pref.personalization_enabled,
        preferred_topics=list(pref.preferred_topics or []),
        dismissed_counts=DismissedCountsSchema(**counts),
        last_reset_at=pref.last_reset_at,
    )


def _validate_idempotency_key(key: str | None) -> str | None:
    if not key or not (8 <= len(key.strip()) <= 128):
        return None
    return key.strip()


@router.get(
    "/feed",
    auth=optional_clerk_auth,
    response={200: DiscoverFeedResponseSchema},
    operation_id="getDiscoverFeed",
)
def get_discover_feed(
    request: Any,
    response: HttpResponse,
    preferred_lang: str | None = Query(default=None),
    limit_per_section: int = Query(default=10, ge=4, le=20),
    topics: str | None = Query(default=None),
):
    user = _get_optional_user(request)
    projected = user is not None and request.headers.get("X-ReaderPod-Discover-Projection") == "personalized"
    verified_trending_window = None
    if user is not None:
        response["Cache-Control"] = "private, no-store"
        patch_vary_headers(response, ("Authorization",))
        if projected:
            version = request.headers.get("X-ReaderPod-Discover-Projection-Version")
            window = request.headers.get("X-ReaderPod-Discover-Window")
            if version == "3":
                _confirm_private_discovery_policy(response)
                positions = completed_window_positions(user, window or "")
                if positions is not None:
                    response["X-ReaderPod-Discover-Completed-V3"] = positions or "-"
                    # completed_window_positions has already validated this exact bounded input.
                    verified_trending_window = tuple((window or "").split(","))
                    response["X-ReaderPod-Discover-Trending"] = "verified-reads-v1"
            elif version is not None or window is not None:
                return HttpResponse(status=503, headers={"Cache-Control": "private, no-store", "Vary": "Authorization"})
            # Stock predecessor Worker: authenticated as before, no version or window.
            # Send its existing personalized sections only. Do not emit any v3
            # capability or ordinal receipt: its Edge rails have no per-window proof.

    payload = build_discover_feed(
        user=user,
        preferred_lang=preferred_lang,
        limit_per_section=limit_per_section,
        query_topics=[part for part in (topics or "").split(",") if part.strip()],
        # A projection can omit rails, never bypass auth or select another reader.
        personalized_only=projected,
        verified_trending_window=verified_trending_window,
    )
    return Status(200, DiscoverFeedResponseSchema(**payload))


@router.get(
    "/sections/{section_key}",
    auth=optional_clerk_auth,
    response={
        200: DiscoverSectionPageResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="getDiscoverSectionDetail",
)
def get_discover_section_detail(
    request: Any,
    response: HttpResponse,
    section_key: str,
    preferred_lang: str | None = Query(default=None),
    cursor: str | None = Query(default=None),
    limit: int = Query(default=20, ge=1, le=50),
    topics: str | None = Query(default=None),
):
    if section_key not in VALID_SECTION_KEYS:
        return Status(
            404,
            ErrorResponseSchema(code="section_not_found", message=f"Unknown section: {section_key}"),
        )
    user = _get_optional_user(request)
    if section_key == "trending":
        # There is no user-facing Trending detail yet. Django's wider catalog
        # cannot prove an exhaustive landing page for the current R2 slate.
        return HttpResponse(
            status=401 if user is None else 503,
            headers={"Cache-Control": "private, no-store", "Vary": "Authorization"},
        )
    if section_key == "top_picks" and request.headers.get("X-ReaderPod-Discover-Projection") == "completed":
        # Internal projection only. The public Worker replaces all caller-supplied
        # projection headers and the same optional Clerk verifier runs first.
        private = {"Cache-Control": "private, no-store", "Vary": "Authorization"}
        if user is None:
            return HttpResponse(status=401, headers=private)
        if request.headers.get("X-ReaderPod-Discover-Projection-Version") != "3":
            return HttpResponse(status=503, headers=private)
        positions = completed_window_positions(user, request.headers.get("X-ReaderPod-Discover-Window", ""))
        if positions is None:
            return HttpResponse(status=400, headers=private)
        # Never interpret a missing receipt on a mixed-version request as zero.
        private["X-ReaderPod-Discover-Completed-V3"] = positions or "-"
        receipt = HttpResponse(status=204, headers=private)
        _confirm_private_discovery_policy(receipt)
        return receipt
    try:
        payload = get_discover_section_page(
            section_key=section_key,
            user=user,
            preferred_lang=preferred_lang,
            cursor=cursor,
            limit=limit,
            query_topics=[part for part in (topics or "").split(",") if part.strip()],
        )
    except ValueError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_cursor", message=str(exc)))
    if user is not None:
        _confirm_private_discovery_policy(response)
    return Status(200, DiscoverSectionPageResponseSchema(**payload))


@router.post(
    "/feedback",
    response={200: DiscoverFeedbackResponseSchema, 400: ErrorResponseSchema},
    operation_id="submitDiscoverFeedback",
)
def submit_discover_feedback(
    request: Any,
    payload: DiscoverFeedbackRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    if _validate_idempotency_key(idempotency_key) is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header (8-128 chars) is required.",
            ),
        )
    user = _get_required_user(request)
    applied = submit_feedback(
        user=user,
        action=payload.action,
        target_type=payload.target_type,
        target_value=payload.target_value,
    )
    return Status(
        200,
        DiscoverFeedbackResponseSchema(
            applied=applied,
            target_type=payload.target_type,
            target_value=payload.target_value,
        ),
    )


@router.get(
    "/preferences",
    response={200: DiscoverPreferencesResponseSchema},
    operation_id="getDiscoverPreferences",
)
def get_discover_preferences(request: Any):
    user = _get_required_user(request)
    return Status(200, _serialize_preferences(user))


@router.patch(
    "/preferences",
    response={200: DiscoverPreferencesResponseSchema, 400: ErrorResponseSchema},
    operation_id="updateDiscoverPreferences",
)
def update_discover_preferences(request: Any, payload: DiscoverPreferencesUpdateRequestSchema):
    user = _get_required_user(request)
    update_preferences(
        user,
        personalization_enabled=payload.personalization_enabled,
        preferred_topics=payload.preferred_topics,
    )
    return Status(200, _serialize_preferences(user))


@router.post(
    "/preferences/reset",
    response={200: DiscoverPreferencesResponseSchema, 400: ErrorResponseSchema},
    operation_id="resetDiscoverPersonalization",
)
def reset_discover_personalization(
    request: Any,
    payload: ResetPersonalizationRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    if _validate_idempotency_key(idempotency_key) is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header (8-128 chars) is required.",
            ),
        )
    user = _get_required_user(request)
    reset_personalization(user, payload.scope)
    return Status(200, _serialize_preferences(user))


class DiscoverRelatedResponseSchema(Schema):
    anchor_article_id: UUID | None = None
    ranking_engine: str = "sql_rules_hybrid"
    cards: list[DiscoverCardSchema]
    items: list[DiscoverCardSchema]


@router.get(
    "/related",
    auth=optional_clerk_auth,
    response={200: DiscoverRelatedResponseSchema},
    operation_id="getDiscoverRelated",
)
def get_discover_related(
    request: Any,
    response: HttpResponse,
    article_id: UUID | None = Query(default=None),
    url: str | None = Query(default=None),
    limit: int = Query(default=6, ge=1, le=20),
):
    user = _get_optional_user(request)
    cards = get_related_catalog_items(
        article_id=article_id,
        anchor_url=url,
        user=user,
        limit=limit,
    )
    if user is not None:
        _confirm_private_discovery_policy(response)
    return Status(
        200,
        DiscoverRelatedResponseSchema(
            anchor_article_id=article_id,
            ranking_engine="sql_rules_hybrid",
            cards=cards,
            items=cards,
        ),
    )


@router.post(
    "/signals",
    response={202: DiscoverUrlSignalResponseSchema},
    operation_id="recordDiscoverUrlSignal",
)
def record_discover_url_signal_endpoint(request: Any, payload: DiscoverUrlSignalRequestSchema):
    user = _get_required_user(request)
    accepted = record_discover_url_signal(
        user=user,
        item_url=payload.item_url,
        signal=payload.signal,
        occurred_at=payload.timestamp,
    )
    return Status(202, DiscoverUrlSignalResponseSchema(accepted=accepted))


@router.post(
    "/reading-receipts-v1",
    response={202: PublishedReadReceiptSchema},
    exclude_none=True,
    operation_id="confirmPublishedReadingReceiptV1",
)
def record_published_reading_event_endpoint(request: Any, payload: PublishedReadSchema, response: HttpResponse):
    user = _get_required_user(request)
    secret = _get_worker_shared_secret()
    # Require the established user-forwarding form AND the private versioned
    # check. A bearer alone or an unversioned old proxy cannot bind a proof.
    if (
        not secret
        or not hmac.compare_digest(request.headers.get("X-Worker-Secret", "").encode(), secret.encode())
        or request.headers.get("X-ReaderPod-Api-User-Id") != user.clerk_user_id
        or request.headers.get("X-ReaderPod-Discover-Projection-Version") != "3"
        or request.headers.get("X-ReaderPod-Discover-Projection") != "completed"
    ):
        return HttpResponse(status=403, headers={"Cache-Control": "private, no-store", "Vary": "Authorization"})
    from readerpod.release_readiness import mounted_artifact_id
    mounted = mounted_artifact_id()
    expected = request.headers.get("X-ReaderPod-Expected-Django-Artifact")
    if (mounted is not None or expected is not None) and (not mounted or mounted != expected):
        return HttpResponse(status=503, headers={"Cache-Control": "private, no-store", "Vary": "Authorization"})
    accepted = record_published_reading_event(
        user=user,
        digest=request.headers.get("X-ReaderPod-Discover-Window", ""),
        event_type=payload.event_type,
        dwell_seconds=payload.dwell_seconds,
        session_id=payload.session_id, occurred_at=payload.occurred_at,
    )
    _confirm_private_discovery_policy(response)
    return Status(202, PublishedReadReceiptSchema(
        accepted=accepted, event_type=payload.event_type, session_id=payload.session_id if accepted else None,
    ))


@router.post(
    "/events",
    response={202: EngagementEventResponseSchema},
    operation_id="recordDiscoverEngagementEvent",
)
def record_discover_engagement_event(request: Any, payload: EngagementEventRequestSchema):
    user = _get_required_user(request)
    accepted = record_engagement_event(
        user=user,
        catalog_item_id=payload.catalog_item_id,
        event_type=payload.event_type,
        dwell_seconds=payload.dwell_seconds,
    )
    return Status(202, EngagementEventResponseSchema(accepted=accepted))
