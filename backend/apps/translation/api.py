from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.models import UserProfile
from apps.extraction.locators import LOCATOR_ANY_PATTERN
from apps.library.api import ErrorResponseSchema
from apps.library.models import CanonicalArticle
from apps.library.storage import TenantIsolationError
from apps.translation.service import (
    InvalidLanguageTagError,
    QuotaExceededError,
    cancel_translation_job,
    get_article_translation,
    get_translation_job_status,
    get_user_language_preferences,
    request_article_translation,
    translate_discover_cards,
    update_user_language_preferences,
)

router = Router(tags=["translation"])
user_preferences_router = Router(tags=["translation"])

ReaderDisplayModeLiteral = Literal["original", "full_translation", "bilingual"]
VisibilityZoneLiteral = Literal["public", "private"]
TranslationStatusLiteral = Literal[
    "queued", "in_progress", "partial_failed", "completed", "cancelled", "failed"
]
BlockStatusLiteral = Literal["pending", "completed", "failed", "skipped_passthrough"]
RichSpanKindLiteral = Literal["link", "bold", "italic", "inline_code", "code", "strike"]
ErrorCategoryLiteral = Literal[
    "provider_timeout", "rate_limited", "quota_exceeded", "validation_failed", "cancelled"
]


class LanguagePreferencesSchema(Schema):
    preferred_read_lang: str
    preferred_audio_lang: str
    default_reader_mode: ReaderDisplayModeLiteral
    translate_discover_cards: bool


class LanguagePreferencesUpdateSchema(Schema):
    preferred_read_lang: str | None = None
    preferred_audio_lang: str | None = None
    default_reader_mode: ReaderDisplayModeLiteral | None = None
    translate_discover_cards: bool | None = None


class DiscoverCardTranslationRequestSchema(Schema):
    catalog_item_ids: list[UUID] = Field(min_length=1, max_length=20)
    target_lang: str


class DiscoverCardTranslationItemSchema(Schema):
    catalog_item_id: UUID
    source_lang: str
    target_lang: str
    is_translated: bool
    translated_title: str | None = None
    translated_summary: str | None = None
    disclosure_label: str | None = None
    cache_hit: bool


class DiscoverCardTranslationResponseSchema(Schema):
    target_lang: str
    items: list[DiscoverCardTranslationItemSchema]


class ArticleTranslationRequestSchema(Schema):
    target_lang: str
    priority_locator_id: str | None = Field(
        default=None, pattern=LOCATOR_ANY_PATTERN
    )
    retry_failed_only: bool = False


class TranslatedRichSpanSchema(Schema):
    start: int
    end: int
    kind: RichSpanKindLiteral
    href: str | None = None


class TranslatedBlockSchema(Schema):
    locator_id: str
    segment_index: int
    status: BlockStatusLiteral
    is_passthrough: bool
    translated_text: str | None = None
    translated_rich_spans: list[TranslatedRichSpanSchema] = Field(default_factory=list)


class TranslationJobSchema(Schema):
    id: UUID
    article_id: UUID
    target_lang: str
    status: TranslationStatusLiteral
    completed_segments: int
    total_segments: int
    first_segment_latency_ms: int | None = None
    error_category: ErrorCategoryLiteral | None = None
    created_at: datetime
    completed_at: datetime | None = None


class ArticleTranslationResponseSchema(Schema):
    article_id: UUID
    content_version: int
    source_lang: str
    target_lang: str
    visibility_zone: VisibilityZoneLiteral
    cache_hit: bool
    status: TranslationStatusLiteral
    completed_segments: int
    total_segments: int
    failed_segment_indices: list[int]
    disclosure_label: str
    job: TranslationJobSchema | None = None
    blocks: list[TranslatedBlockSchema]
    content_format: str | None = None
    translated_markdown: str | None = None
    content_sha256: str | None = None


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def _validate_idempotency_key(key: str | None) -> str | None:
    if not key or not (8 <= len(key.strip()) <= 128):
        return None
    return key.strip()


@user_preferences_router.get(
    "/me/language-preferences",
    response={200: LanguagePreferencesSchema},
    operation_id="getLanguagePreferences",
)
def get_language_preferences(request: Any):
    user = _get_current_user(request)
    return Status(200, LanguagePreferencesSchema(**get_user_language_preferences(user)))


@user_preferences_router.patch(
    "/me/language-preferences",
    response={200: LanguagePreferencesSchema, 400: ErrorResponseSchema},
    operation_id="updateLanguagePreferences",
)
def update_language_preferences(request: Any, payload: LanguagePreferencesUpdateSchema):
    user = _get_current_user(request)
    try:
        updated = update_user_language_preferences(
            user,
            preferred_read_lang=payload.preferred_read_lang,
            preferred_audio_lang=payload.preferred_audio_lang,
            default_reader_mode=payload.default_reader_mode,
            translate_discover_cards=payload.translate_discover_cards,
        )
    except InvalidLanguageTagError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_language_tag", message=str(exc)))
    return Status(200, LanguagePreferencesSchema(**updated))


@router.post(
    "/discover-cards",
    response={
        200: DiscoverCardTranslationResponseSchema,
        400: ErrorResponseSchema,
        429: ErrorResponseSchema,
    },
    operation_id="translateDiscoverCards",
)
def translate_discover_cards_endpoint(request: Any, payload: DiscoverCardTranslationRequestSchema):
    user = _get_current_user(request)
    try:
        data = translate_discover_cards(
            user=user,
            catalog_item_ids=payload.catalog_item_ids,
            target_lang=payload.target_lang,
        )
    except InvalidLanguageTagError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_language_tag", message=str(exc)))
    except QuotaExceededError as exc:
        return Status(429, ErrorResponseSchema(code="quota_exceeded", message=str(exc)))
    return Status(200, DiscoverCardTranslationResponseSchema(**data))


@router.post(
    "/articles/{article_id}",
    response={
        200: ArticleTranslationResponseSchema,
        202: ArticleTranslationResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
        429: ErrorResponseSchema,
    },
    operation_id="requestArticleTranslation",
)
def request_article_translation_endpoint(
    request: Any,
    article_id: UUID,
    payload: ArticleTranslationRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    validated_key = _validate_idempotency_key(idempotency_key)
    if validated_key is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header (8-128 chars) is required.",
            ),
        )
    user = _get_current_user(request)
    try:
        data, is_full_cache_hit = request_article_translation(
            user=user,
            article_id=article_id,
            target_lang=payload.target_lang,
            idempotency_key=validated_key,
            priority_locator_id=payload.priority_locator_id,
            retry_failed_only=payload.retry_failed_only,
        )
    except InvalidLanguageTagError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_language_tag", message=str(exc)))
    except CanonicalArticle.DoesNotExist:
        return Status(404, ErrorResponseSchema(code="article_not_found", message="Article not found."))
    except TenantIsolationError as exc:
        return Status(403, ErrorResponseSchema(code="forbidden", message=str(exc)))
    except QuotaExceededError as exc:
        return Status(429, ErrorResponseSchema(code="quota_exceeded", message=str(exc)))

    status_code = 200 if is_full_cache_hit else 202
    return Status(status_code, ArticleTranslationResponseSchema(**data))


@router.get(
    "/articles/{article_id}",
    response={
        200: ArticleTranslationResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="getArticleTranslation",
)
def get_article_translation_endpoint(
    request: Any,
    article_id: UUID,
    target_lang: str = Query(...),
    content_version: int | None = Query(default=None, ge=1),
    after_segment_index: int | None = Query(default=None, ge=0),
):
    user = _get_current_user(request)
    try:
        data = get_article_translation(
            user=user,
            article_id=article_id,
            target_lang=target_lang,
            content_version=content_version,
            after_segment_index=after_segment_index,
        )
    except InvalidLanguageTagError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_language_tag", message=str(exc)))
    except CanonicalArticle.DoesNotExist:
        return Status(404, ErrorResponseSchema(code="article_not_found", message="Article not found."))
    except TenantIsolationError as exc:
        return Status(403, ErrorResponseSchema(code="forbidden", message=str(exc)))

    if data is None:
        return Status(
            404,
            ErrorResponseSchema(
                code="translation_not_found",
                message="No translation exists yet for this article and target language.",
            ),
        )
    return Status(200, ArticleTranslationResponseSchema(**data))


@router.get(
    "/jobs/{job_id}",
    response={200: TranslationJobSchema, 404: ErrorResponseSchema},
    operation_id="getTranslationJobStatus",
)
def get_translation_job_status_endpoint(request: Any, job_id: UUID):
    user = _get_current_user(request)
    data = get_translation_job_status(user=user, job_id=job_id)
    if data is None:
        return Status(404, ErrorResponseSchema(code="job_not_found", message="Translation job not found."))
    return Status(200, TranslationJobSchema(**data))


@router.post(
    "/jobs/{job_id}/cancel",
    response={200: TranslationJobSchema, 404: ErrorResponseSchema},
    operation_id="cancelTranslationJob",
)
def cancel_translation_job_endpoint(request: Any, job_id: UUID):
    user = _get_current_user(request)
    data = cancel_translation_job(user=user, job_id=job_id)
    if data is None:
        return Status(404, ErrorResponseSchema(code="job_not_found", message="Translation job not found."))
    return Status(200, TranslationJobSchema(**data))
