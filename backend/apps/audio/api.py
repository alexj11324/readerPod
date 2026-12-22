import logging
from datetime import datetime
from typing import Annotated, Any, Literal
from uuid import UUID, uuid4

from django.db import transaction
from django.utils import timezone
from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.models import UserProfile
from apps.audio.models import AudioPlaybackQueueItem, AudioSegment, AudioTrack, Highlight
from apps.audio.service import (
    AudioNotFoundError,
    AudioQuotaExceededError,
    AudioValidationError,
    audio_store,
    cancel_audio_track,
    create_or_upsert_highlight,
    get_audio_quota_snapshot,
    get_authorized_audio_track,
    get_related_articles,
    get_tts_provider,
    list_notebook_entries,
    request_audio_track,
    retry_audio_segment,
    soft_delete_highlight,
    update_highlight,
    update_reading_progress,
)
from apps.library.models import LibraryItem
from apps.library.reading import ProgressConflict, completion_fields

logger = logging.getLogger(__name__)
router = Router(tags=["reader-audio"])

AnnotationKindLiteral = Literal["highlight", "note", "bookmark"]
HighlightColorLiteral = Literal["yellow", "blue", "green", "pink", "purple"]
ViewModeLiteral = Literal["original", "translated", "bilingual"]
HighlightTrackLiteral = Literal["original", "translation", "translated"]
PresentationStyleLiteral = Literal["highlight", "underline"]
SourceContextLiteral = Literal["reader", "web"]
AudioModeLiteral = Literal["original", "translated"]
VisibilityZoneLiteral = Literal["public", "private"]
AudioTrackStatusLiteral = Literal["queued", "synthesizing", "partial", "ready", "failed", "cancelled"]
AudioSegmentStatusLiteral = Literal["queued", "synthesizing", "ready", "failed", "cancelled"]
AudioFormatLiteral = Literal["aac", "mp3", "opus"]


class ErrorResponseSchema(Schema):
    code: str
    message: str
    request_id: str | None = None


class AnnotationCreateRequestSchema(Schema):
    id: UUID = Field(default_factory=uuid4)
    kind: AnnotationKindLiteral = "highlight"
    content_version: int = Field(default=1, ge=1)
    start_locator_id: str = ""
    end_locator_id: str = ""
    start_offset: int = Field(default=0, ge=0)
    end_offset: int = Field(default=0, ge=0)
    quoted_text: str = Field(default="", max_length=8000)
    prefix_context: str = Field(default="", max_length=128)
    suffix_context: str = Field(default="", max_length=128)
    note_body: str = Field(default="", max_length=16000)
    color: HighlightColorLiteral = "yellow"
    view_language: str = "en"
    view_mode: ViewModeLiteral = "original"
    track: HighlightTrackLiteral = "original"
    presentation_style: PresentationStyleLiteral = "highlight"
    source_context: SourceContextLiteral = "reader"
    web_selector: dict[str, Any] | None = None


class AnnotationUpdateRequestSchema(Schema):
    note_body: str | None = Field(default=None, max_length=16000)
    color: HighlightColorLiteral | None = None
    presentation_style: PresentationStyleLiteral | None = None


class AnnotationSchema(Schema):
    id: UUID
    library_item_id: UUID
    article_id: UUID
    content_version: int
    kind: AnnotationKindLiteral
    start_locator_id: str
    end_locator_id: str
    start_offset: int
    end_offset: int
    quoted_text: str
    prefix_context: str = ""
    suffix_context: str = ""
    note_body: str
    color: HighlightColorLiteral
    view_language: str
    view_mode: ViewModeLiteral
    track: HighlightTrackLiteral = "original"
    presentation_style: PresentationStyleLiteral = "highlight"
    source_context: SourceContextLiteral = "reader"
    web_selector: dict[str, Any] = Field(default_factory=dict)
    created_at: datetime
    updated_at: datetime


class AnnotationListResponseSchema(Schema):
    items: list[AnnotationSchema]


class NotebookEntrySchema(Schema):
    annotation: AnnotationSchema
    article_title: str
    article_url: str = ""
    article_domain: str = ""
    source_domain: str
    tags: list[str] = Field(default_factory=list)


class NotebookListResponseSchema(Schema):
    items: list[NotebookEntrySchema]
    next_cursor: str | None = None


class ProgressUpdateRequestSchema(Schema):
    progress_locator_id: str
    progress_ratio: float = Field(ge=0.0, le=1.0, strict=True)
    read_revision: int | None = Field(default=None, ge=0, strict=True)
    audio_track_id: UUID | None = None
    audio_offset_ms: int | None = Field(default=None, ge=0)


class ProgressUpdateResponseSchema(Schema):
    progress_locator_id: str
    progress_ratio: float
    read_revision: int
    is_completed: bool
    audio_offset_ms: int | None = None
    updated_at: datetime


class RelatedArticleCardSchema(Schema):
    article_id: UUID
    title: str
    translated_title: str | None = None
    source_domain: str
    author_name: str | None = None
    reason_label: str
    in_user_library: bool


class RelatedArticlesResponseSchema(Schema):
    items: list[RelatedArticleCardSchema]


class TTSVoiceSchema(Schema):
    voice_id: str
    display_name: str
    language: str
    provider_name: str
    supports_word_timestamps: bool
    preview_url: str | None = None


class TTSVoicesResponseSchema(Schema):
    voices: list[TTSVoiceSchema]


class AudioTrackCreateRequestSchema(Schema):
    library_item_id: UUID
    audio_mode: AudioModeLiteral
    language: str
    voice_id: str | None = None
    start_locator_id: str | None = None


class AudioTimestampCueSchema(Schema):
    locator_id: str
    start_ms: int
    end_ms: int


class AudioSegmentSchema(Schema):
    segment_index: int
    locator_ids: list[str]
    status: AudioSegmentStatusLiteral
    audio_format: AudioFormatLiteral
    duration_ms: int
    signed_audio_url: str | None = None
    signed_url_expires_at: datetime | None = None
    error_code: str | None = None
    timestamp_cues: list[AudioTimestampCueSchema]


class AudioTrackResponseSchema(Schema):
    id: UUID
    article_id: UUID
    content_version: int
    translation_version: int | None = None
    audio_mode: AudioModeLiteral
    language: str
    voice_id: str
    provider_name: str
    visibility_zone: VisibilityZoneLiteral
    status: AudioTrackStatusLiteral
    total_segments: int
    ready_segments: int
    total_duration_ms: int
    cache_hit: bool
    segments: list[AudioSegmentSchema]


class AudioPlaybackQueueItemSchema(Schema):
    library_item_id: UUID
    article_title: str
    audio_mode: AudioModeLiteral
    language: str
    voice_id: str | None = None
    queue_order: float
    last_locator_id: str | None = None
    last_offset_ms: int = 0


class AudioPlaybackQueueResponseSchema(Schema):
    items: list[AudioPlaybackQueueItemSchema]


class AudioPlaybackQueuePutItemSchema(Schema):
    library_item_id: UUID
    audio_mode: AudioModeLiteral
    language: str
    voice_id: str | None = None
    queue_order: float


class AudioPlaybackQueuePutRequestSchema(Schema):
    items: list[AudioPlaybackQueuePutItemSchema]


class AudioQuotaSnapshotSchema(Schema):
    billing_period: str
    tier: Literal["free", "pro"]
    chars_used: int
    chars_limit: int
    remaining_chars: int
    reset_at: datetime


class QuotaExceededErrorSchema(Schema):
    code: Literal["quota_exceeded"] = "quota_exceeded"
    message: str
    quota: AudioQuotaSnapshotSchema
    request_id: str | None = None


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def _validate_idempotency_key(raw: str | None) -> str | None:
    if not raw or not (8 <= len(raw.strip()) <= 128):
        return None
    return raw.strip()


def _serialize_annotation(h: Highlight) -> AnnotationSchema:
    return AnnotationSchema(
        id=h.id,
        library_item_id=h.library_item_id,
        article_id=h.article_id,
        content_version=h.content_version,
        kind=h.kind,  # type: ignore[arg-type]
        start_locator_id=h.start_locator_id,
        end_locator_id=h.end_locator_id,
        start_offset=h.start_offset,
        end_offset=h.end_offset,
        quoted_text=h.quoted_text or "",
        prefix_context=h.prefix_context or "",
        suffix_context=h.suffix_context or "",
        note_body=h.note_body or "",
        color=h.color,  # type: ignore[arg-type]
        view_language=h.view_language,
        view_mode=h.view_mode,  # type: ignore[arg-type]
        track=h.track or "original",  # type: ignore[arg-type]
        presentation_style=h.presentation_style or "highlight",  # type: ignore[arg-type]
        source_context=h.source_context or "reader",  # type: ignore[arg-type]
        web_selector=dict(h.web_selector_json or {}),
        created_at=h.created_at,
        updated_at=h.updated_at,
    )


def _serialize_segment(seg: AudioSegment, user: UserProfile) -> AudioSegmentSchema:
    signed_url: str | None = None
    expires_at: datetime | None = None
    if seg.status == AudioSegment.Status.READY and seg.r2_audio_key:
        signed_url, expires_at = audio_store.generate_signed_url(
            seg.r2_audio_key, user_id=user.id
        )
    cues = [
        AudioTimestampCueSchema(
            locator_id=c["locator_id"],
            start_ms=int(c["start_ms"]),
            end_ms=int(c["end_ms"]),
        )
        for c in (seg.timestamp_cues or [])
    ]
    return AudioSegmentSchema(
        segment_index=seg.segment_index,
        locator_ids=list(seg.locator_ids or []),
        status=seg.status,  # type: ignore[arg-type]
        audio_format=seg.audio_format,  # type: ignore[arg-type]
        duration_ms=seg.duration_ms,
        signed_audio_url=signed_url,
        signed_url_expires_at=expires_at,
        error_code=seg.error_code,
        timestamp_cues=cues,
    )


def _serialize_track(
    track: AudioTrack, user: UserProfile, *, cache_hit: bool = False
) -> AudioTrackResponseSchema:
    segments = [
        _serialize_segment(seg, user) for seg in track.segments.all().order_by("segment_index")
    ]
    return AudioTrackResponseSchema(
        id=track.id,
        article_id=track.article_id,
        content_version=track.content_version,
        translation_version=track.translation_version,
        audio_mode=track.audio_mode,  # type: ignore[arg-type]
        language=track.language,
        voice_id=track.voice_id,
        provider_name=track.provider_name,
        visibility_zone=track.visibility_zone,  # type: ignore[arg-type]
        status=track.status,  # type: ignore[arg-type]
        total_segments=track.total_segments,
        ready_segments=track.ready_segments,
        total_duration_ms=track.total_duration_ms,
        cache_hit=cache_hit,
        segments=segments,
    )


@router.get(
    "/library/items/{item_id}/annotations",
    response={200: AnnotationListResponseSchema, 404: ErrorResponseSchema},
    operation_id="listItemAnnotations",
)
def list_item_annotations(
    request: Any,
    item_id: UUID,
    kind: AnnotationKindLiteral | None = None,
):
    user = _get_current_user(request)
    if not LibraryItem.objects.filter(id=item_id, user=user).exists():
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    qs = Highlight.objects.filter(
        user=user, library_item_id=item_id, deleted_at__isnull=True
    ).order_by("created_at")
    if kind:
        qs = qs.filter(kind=kind)
    return Status(200, AnnotationListResponseSchema(items=[_serialize_annotation(h) for h in qs]))


@router.post(
    "/library/items/{item_id}/annotations",
    response={
        200: AnnotationSchema,
        201: AnnotationSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="createItemAnnotation",
)
def create_item_annotation(
    request: Any,
    item_id: UUID,
    payload: AnnotationCreateRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    idem_key = _validate_idempotency_key(idempotency_key)
    if idem_key is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header is required and must be 8-128 characters.",
            ),
        )
    try:
        highlight, created = create_or_upsert_highlight(
            user=user,
            library_item_id=item_id,
            annotation_id=payload.id,
            kind=payload.kind,
            content_version=payload.content_version,
            start_locator_id=payload.start_locator_id,
            end_locator_id=payload.end_locator_id,
            start_offset=payload.start_offset,
            end_offset=payload.end_offset,
            quoted_text=payload.quoted_text,
            prefix_context=payload.prefix_context,
            suffix_context=payload.suffix_context,
            note_body=payload.note_body,
            color=payload.color,
            view_language=payload.view_language,
            view_mode=payload.view_mode,
            track=payload.track,
            presentation_style=payload.presentation_style,
            source_context=payload.source_context,
            web_selector=payload.web_selector,
            idempotency_key=idem_key,
        )
    except AudioValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_annotation", message=str(exc)))
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))

    return Status(201 if created else 200, _serialize_annotation(highlight))


@router.patch(
    "/library/items/{item_id}/annotations/{annotation_id}",
    response={200: AnnotationSchema, 404: ErrorResponseSchema},
    operation_id="updateItemAnnotation",
)
def update_item_annotation(
    request: Any,
    item_id: UUID,
    annotation_id: UUID,
    payload: AnnotationUpdateRequestSchema,
):
    user = _get_current_user(request)
    try:
        highlight = update_highlight(
            user=user,
            library_item_id=item_id,
            annotation_id=annotation_id,
            note_body=payload.note_body,
            color=payload.color,
            presentation_style=payload.presentation_style,
        )
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    return Status(200, _serialize_annotation(highlight))


@router.delete(
    "/library/items/{item_id}/annotations/{annotation_id}",
    response={204: None, 404: ErrorResponseSchema},
    operation_id="deleteItemAnnotation",
)
def delete_item_annotation(request: Any, item_id: UUID, annotation_id: UUID):
    user = _get_current_user(request)
    try:
        soft_delete_highlight(user=user, library_item_id=item_id, annotation_id=annotation_id)
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    return Status(204, None)


@router.get(
    "/notebook/annotations",
    response={200: NotebookListResponseSchema, 400: ErrorResponseSchema},
    operation_id="listNotebookAnnotations",
)
def list_notebook_annotations(
    request: Any,
    q: str | None = None,
    kind: AnnotationKindLiteral | None = None,
    color: HighlightColorLiteral | None = None,
    tag: str | None = None,
    cursor: str | None = None,
):
    user = _get_current_user(request)
    try:
        rows, next_cursor = list_notebook_entries(
            user=user, q=q, kind=kind, color=color, tag=tag, cursor=cursor
        )
    except AudioValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_cursor", message=str(exc)))

    entries = [
        NotebookEntrySchema(
            annotation=_serialize_annotation(h),
            article_title=h.article.title,
            article_url=h.article.canonical_url,
            article_domain=h.article.source_domain,
            source_domain=h.article.source_domain,
            tags=list(h.library_item.tags or []),
        )
        for h in rows
    ]
    return Status(200, NotebookListResponseSchema(items=entries, next_cursor=next_cursor))


@router.patch(
    "/library/items/{item_id}/progress",
    response={200: ProgressUpdateResponseSchema, 400: ErrorResponseSchema, 404: ErrorResponseSchema, 409: ErrorResponseSchema},
    operation_id="updateReadingListeningProgress",
)
def update_reading_listening_progress(
    request: Any,
    item_id: UUID,
    payload: ProgressUpdateRequestSchema,
):
    user = _get_current_user(request)
    try:
        item, offset_ms = update_reading_progress(
            user=user,
            library_item_id=item_id,
            progress_locator_id=payload.progress_locator_id,
            progress_ratio=payload.progress_ratio,
            read_revision=payload.read_revision,
            audio_track_id=payload.audio_track_id,
            audio_offset_ms=payload.audio_offset_ms,
        )
    except ProgressConflict as exc:
        return Status(409, ErrorResponseSchema(code=str(exc), message="Reload this item and try again."))
    except AudioValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_locator", message=str(exc)))
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))

    return Status(
        200,
        ProgressUpdateResponseSchema(
            progress_locator_id=item.progress_locator_id or payload.progress_locator_id,
            progress_ratio=item.progress_ratio,
            **completion_fields(item),
            audio_offset_ms=offset_ms,
            updated_at=timezone.now(),
        ),
    )


@router.get(
    "/articles/{article_id}/related",
    response={200: RelatedArticlesResponseSchema},
    operation_id="getMoreLikeThis",
)
def get_more_like_this(
    request: Any,
    article_id: UUID,
    limit: Annotated[int, Query(ge=1, le=10)] = 5,
):
    user = _get_current_user(request)
    items = get_related_articles(user=user, article_id=article_id, limit=limit)
    return Status(
        200,
        RelatedArticlesResponseSchema(items=[RelatedArticleCardSchema(**item) for item in items]),
    )


@router.get(
    "/audio/voices",
    response={200: TTSVoicesResponseSchema},
    operation_id="listAudioVoices",
)
def list_audio_voices(request: Any, language: str | None = None):
    _get_current_user(request)
    voices = get_tts_provider().list_voices(language=language)
    return Status(
        200,
        TTSVoicesResponseSchema(
            voices=[
                TTSVoiceSchema(
                    voice_id=v.voice_id,
                    display_name=v.display_name,
                    language=v.language,
                    provider_name=v.provider_name,
                    supports_word_timestamps=v.supports_word_timestamps,
                    preview_url=v.preview_url,
                )
                for v in voices
            ]
        ),
    )


@router.post(
    "/audio/tracks",
    response={
        200: AudioTrackResponseSchema,
        202: AudioTrackResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        429: QuotaExceededErrorSchema,
    },
    operation_id="requestAudioTrack",
)
def request_audio_track_endpoint(
    request: Any,
    payload: AudioTrackCreateRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    idem_key = _validate_idempotency_key(idempotency_key)
    if idem_key is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header is required and must be 8-128 characters.",
            ),
        )
    try:
        track, cache_hit = request_audio_track(
            user=user,
            library_item_id=payload.library_item_id,
            audio_mode=payload.audio_mode,
            language=payload.language,
            voice_id=payload.voice_id,
            start_locator_id=payload.start_locator_id,
            idempotency_key=idem_key,
        )
    except AudioValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_request", message=str(exc)))
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    except AudioQuotaExceededError as exc:
        return Status(
            429,
            QuotaExceededErrorSchema(
                code="quota_exceeded",
                message=exc.message,
                quota=AudioQuotaSnapshotSchema(**exc.snapshot),
            ),
        )

    status_code = 200 if cache_hit else 202
    return Status(status_code, _serialize_track(track, user, cache_hit=cache_hit))


@router.get(
    "/audio/tracks/{track_id}",
    response={200: AudioTrackResponseSchema, 404: ErrorResponseSchema},
    operation_id="getAudioTrack",
)
def get_audio_track_endpoint(request: Any, track_id: UUID):
    user = _get_current_user(request)
    try:
        track = get_authorized_audio_track(user, track_id)
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    return Status(200, _serialize_track(track, user, cache_hit=False))


@router.post(
    "/audio/tracks/{track_id}/segments/{segment_index}/retry",
    response={
        202: AudioSegmentSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        429: QuotaExceededErrorSchema,
    },
    operation_id="retryAudioSegment",
)
def retry_audio_segment_endpoint(request: Any, track_id: UUID, segment_index: int):
    user = _get_current_user(request)
    try:
        segment = retry_audio_segment(user=user, track_id=track_id, segment_index=segment_index)
    except AudioValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_request", message=str(exc)))
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    except AudioQuotaExceededError as exc:
        return Status(
            429,
            QuotaExceededErrorSchema(
                code="quota_exceeded",
                message=exc.message,
                quota=AudioQuotaSnapshotSchema(**exc.snapshot),
            ),
        )
    return Status(202, _serialize_segment(segment, user))


@router.post(
    "/audio/tracks/{track_id}/cancel",
    response={200: AudioTrackResponseSchema, 404: ErrorResponseSchema},
    operation_id="cancelAudioTrackSynthesis",
)
def cancel_audio_track_endpoint(request: Any, track_id: UUID):
    user = _get_current_user(request)
    try:
        track = cancel_audio_track(user=user, track_id=track_id)
    except AudioNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    return Status(200, _serialize_track(track, user, cache_hit=False))


@router.get(
    "/audio/queue",
    response={200: AudioPlaybackQueueResponseSchema},
    operation_id="getAudioPlaybackQueue",
)
def get_audio_playback_queue(request: Any):
    user = _get_current_user(request)
    rows = (
        AudioPlaybackQueueItem.objects.select_related("library_item__article")
        .defer("library_item__article__content_json")
        .filter(user=user)
        .order_by("queue_order")
    )
    items = [
        AudioPlaybackQueueItemSchema(
            library_item_id=row.library_item_id,
            article_title=row.library_item.article.title,
            audio_mode=row.audio_mode,  # type: ignore[arg-type]
            language=row.language,
            voice_id=row.voice_id,
            queue_order=row.queue_order,
            last_locator_id=row.last_locator_id,
            last_offset_ms=row.last_offset_ms,
        )
        for row in rows
    ]
    return Status(200, AudioPlaybackQueueResponseSchema(items=items))


@router.put(
    "/audio/queue",
    response={200: AudioPlaybackQueueResponseSchema, 400: ErrorResponseSchema},
    operation_id="replaceAudioPlaybackQueue",
)
def replace_audio_playback_queue(
    request: Any,
    payload: AudioPlaybackQueuePutRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if _validate_idempotency_key(idempotency_key) is None:
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header is required and must be 8-128 characters.",
            ),
        )

    requested_ids = [entry.library_item_id for entry in payload.items]
    owned_items = {
        item.id: item
        for item in LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(user=user, id__in=requested_ids)
    }
    if len(owned_items) != len(set(requested_ids)):
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_library_item",
                message="One or more library items do not belong to the user.",
            ),
        )

    with transaction.atomic():
        existing_positions = {
            q.library_item_id: (q.last_locator_id, q.last_offset_ms)
            for q in AudioPlaybackQueueItem.objects.filter(user=user)
        }
        AudioPlaybackQueueItem.objects.filter(user=user).delete()
        new_queue_items = [
            AudioPlaybackQueueItem(
                user=user,
                library_item=owned_items[entry.library_item_id],
                audio_mode=entry.audio_mode,
                language=entry.language,
                voice_id=entry.voice_id,
                queue_order=entry.queue_order,
                last_locator_id=existing_positions.get(entry.library_item_id, (None, 0))[0],
                last_offset_ms=existing_positions.get(entry.library_item_id, (None, 0))[1],
            )
            for entry in payload.items
        ]
        if new_queue_items:
            AudioPlaybackQueueItem.objects.bulk_create(new_queue_items)

    return get_audio_playback_queue(request)


@router.get(
    "/audio/quota",
    response={200: AudioQuotaSnapshotSchema},
    operation_id="getAudioQuota",
)
def get_audio_quota(request: Any):
    user = _get_current_user(request)
    return Status(200, AudioQuotaSnapshotSchema(**get_audio_quota_snapshot(user)))


class TranscribeRequestSchema(Schema):
    audio_url: str | None = None
    language: str | None = None
    verbatim: bool = False
    keyterms: list[str] | None = None
    library_item_id: UUID | None = None
    transcript_url: str | None = None
    transcript_type: str | None = None
    rss_feed_url: str | None = None
    episode_title: str | None = None


@router.post("/audio/transcribe")
def transcribe_missing_transcript(
    request: Any,
    payload: TranscribeRequestSchema,
) -> Any:
    """Transcript-first resolution & approved commercial STT fallback (Issue #7).

    Strict resolution order:
    1. Persisted completed transcript (`TranscriptDocument`) -> read-only reuse (0 origin/STT calls).
    2. Publisher-supplied transcript (`transcript_url` / `rss_feed_url`) -> reuse with 0 STT calls.
    3. Approved commercial STT fallback (`Fish Audio transcribe-2-pro` via Cloudflare AI Gateway)
       with frame-accurate long-podcast chunking, speaker turns, continuous timestamps, and
       write-once persistence on complete success.

    Completed transcripts are strictly read-only and never re-transcribed. Failed/unwritten items
    persist nothing and may be retried cleanly.
    """
    import concurrent.futures
    import json
    import time

    from django.http import StreamingHttpResponse

    from apps.audio.transcript_store import load_completed_transcript, persist_completed_transcript
    from apps.audio.tts_providers import (
        FishAudioSTTService,
        FishSTTError,
        stitch_chunk_results,
    )
    from apps.core.provider_governance import (
        BudgetAdmissionError,
        PaidFallbackNotApprovedError,
        TranscriptAvailabilityState,
    )
    from apps.extraction.security import UnsafeURLError
    from apps.extraction.transcripts import (
        PublisherPodcastTranscriptProvider,
        TranscriptResolver,
    )
    from apps.library.storage import TenantIsolationError

    accept_header = str(request.headers.get("Accept", "") or "").lower()
    wants_sse = "text/event-stream" in accept_header

    def _sse_frame(event_payload: dict[str, Any]) -> str:
        return f"data: {json.dumps(event_payload, ensure_ascii=False, separators=(',', ':'))}\n\n"

    def _replay_result(result_payload: dict[str, Any]) -> Any:
        if not wants_sse:
            return 200, result_payload

        def _replay_events():
            segments = result_payload.get("segments") or []
            total = len(segments)
            for idx, seg in enumerate(segments):
                yield _sse_frame(
                    {
                        "type": "segment",
                        "index": idx,
                        "total": total,
                        "segment": seg,
                    }
                )
            yield _sse_frame({"type": "done", **result_payload})

        response = StreamingHttpResponse(_replay_events(), content_type="text/event-stream")
        response["Cache-Control"] = "no-cache"
        response["X-Accel-Buffering"] = "no"
        return response

    # 1. Account-isolated read-only reuse for persisted LibraryItem transcripts
    item: LibraryItem | None = None
    current_user: UserProfile | None = None
    if payload.library_item_id is not None:
        auth_user = getattr(request, "auth", None)
        if not isinstance(auth_user, UserProfile):
            return 401, {
                "code": "UNAUTHORIZED",
                "message": "Authentication required to access library item transcripts.",
            }
        current_user = auth_user
        item = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(id=payload.library_item_id, user=current_user)
            .first()
        )
        if item is None:
            return 404, {
                "code": "not_found",
                "message": "Library item not found.",
            }
        try:
            existing = load_completed_transcript(item.article, requesting_user_id=current_user.id)
        except TenantIsolationError:
            return 404, {
                "code": "not_found",
                "message": "Library item not found.",
            }
        if existing is not None:
            return _replay_result(existing)

    def _persist_if_item(result_payload: dict[str, Any], *, source_kind: str) -> dict[str, Any]:
        if item is None or current_user is None:
            return result_payload
        segs = result_payload.get("segments") or []
        if not segs and str(result_payload.get("text") or "").strip():
            dur_ms = max(0, int(round(float(result_payload.get("duration_seconds") or 0) * 1000)))
            segs = [
                {
                    "start_ms": 0,
                    "end_ms": dur_ms,
                    "speaker": None,
                    "text": str(result_payload["text"]).strip(),
                }
            ]
        persisted = persist_completed_transcript(
            article=item.article,
            requesting_user_id=current_user.id,
            segments=segs,
            source_kind=source_kind,
            audio_language=result_payload.get("audio_language") or result_payload.get("language") or payload.language,
            transcript_language=result_payload.get("transcript_language") or result_payload.get("language") or payload.language,
            is_translated_track=bool(result_payload.get("is_translated_track", False)),
            provider=str(result_payload.get("provider") or source_kind),
            model=result_payload.get("model"),
            routed_via=str(result_payload.get("routed_via") or ""),
            duration_seconds=result_payload.get("duration_seconds"),
            text=str(result_payload.get("text") or ""),
        )
        return persisted if persisted is not None else result_payload

    # 2. Publisher-supplied transcript first (zero STT calls when available)
    transcript_url = (payload.transcript_url or "").strip() or None
    rss_feed_url = (payload.rss_feed_url or "").strip() or None
    if transcript_url or rss_feed_url:
        provider = PublisherPodcastTranscriptProvider(
            transcript_url=transcript_url,
            transcript_type=payload.transcript_type,
            rss_feed_url=rss_feed_url,
            episode_audio_url=payload.audio_url,
            episode_title=payload.episode_title or (item.article.title if item is not None else None),
        )
        resolver = TranscriptResolver(existing_providers=[provider], stt_provider=None)
        canonical_target = (
            (item.article.canonical_url if item is not None else None)
            or (payload.audio_url or "").strip()
            or transcript_url
            or rss_feed_url
            or ""
        )
        try:
            resolved_pub, availability = resolver.resolve_with_status(
                canonical_url=canonical_target,
                audio_language_hint=payload.language,
            )
        except UnsafeURLError as exc:
            return 400, {
                "code": "unsafe_transcript_url",
                "message": str(exc),
            }
        if resolved_pub is not None and resolved_pub.segments:
            segments_out = [seg.to_dict() for seg in resolved_pub.segments]
            max_end_ms = max(int(s["end_ms"]) for s in segments_out)
            pub_result: dict[str, Any] = {
                "provider": "publisher_transcript",
                "model": None,
                "routed_via": "publisher",
                "source_kind": resolved_pub.source_kind,
                "audio_language": resolved_pub.audio_language,
                "transcript_language": resolved_pub.transcript_language,
                "is_translated_track": resolved_pub.is_translated_track,
                "language": resolved_pub.transcript_language,
                "duration_seconds": round(max_end_ms / 1000.0, 3) if max_end_ms > 0 else None,
                "text": " ".join(s["text"] for s in segments_out),
                "segments": segments_out,
                "reused": False,
            }
            pub_result = _persist_if_item(pub_result, source_kind=resolved_pub.source_kind)
            return _replay_result(pub_result)
        if availability == TranscriptAvailabilityState.PROVIDER_TEMPORARY_FAILURE:
            return 503, {
                "code": "PUBLISHER_TRANSCRIPT_TEMPORARY_ERROR",
                "message": "Publisher transcript endpoint failed temporarily; retry without invoking paid STT.",
            }

    # 3. Approved commercial STT fallback when no transcript exists
    audio_url = (payload.audio_url or "").strip()
    if not audio_url:
        return 400, {
            "code": "invalid_audio",
            "message": "audio_url is required when no existing or publisher transcript is available.",
        }

    stt = FishAudioSTTService()
    if not stt.is_configured:
        return 503, {
            "code": "STT_GATEWAY_NOT_CONFIGURED",
            "message": "Cloudflare AI Gateway credentials are not configured for Fish Audio transcribe-2-pro.",
        }

    def _map_stt_exception(exc: Exception) -> tuple[int, str, str]:
        if isinstance(exc, FishSTTError):
            http_status = (
                exc.status_code
                if exc.status_code in {400, 413, 415, 429, 502, 503, 504}
                else 502
            )
            return http_status, exc.error_code, exc.message
        if isinstance(exc, BudgetAdmissionError):
            return exc.http_status, exc.reason.value, str(exc)
        if isinstance(exc, PaidFallbackNotApprovedError):
            return 403, "PAID_FALLBACK_NOT_APPROVED", str(exc)
        if isinstance(exc, UnsafeURLError):
            return 400, "unsafe_audio_url", str(exc)
        return 502, "STT_UPSTREAM_ERROR", f"Fish Audio transcribe-2-pro request failed: {exc}"

    if not wants_sse:
        try:
            result = stt.transcribe_audio_url(
                audio_url,
                language=payload.language,
                verbatim=payload.verbatim,
                keyterms=payload.keyterms,
            )
            result = _persist_if_item(result, source_kind="stt")
            return 200, result
        except (FishSTTError, PaidFallbackNotApprovedError, UnsafeURLError) as exc:
            status_code, code, message = _map_stt_exception(exc)
            return status_code, {"code": code, "message": message}
        except Exception as exc:
            status_code, code, message = _map_stt_exception(exc)
            return status_code, {"code": code, "message": message}

    def _stream_events():
        yield _sse_frame(
            {
                "type": "status",
                "stage": "downloading",
                "message": "Fetching episode audio…",
            }
        )
        try:
            prev_override = getattr(stt, "_download_cap_override", None)
            stt._download_cap_override = stt.MAX_LONG_AUDIO_BYTES
            try:
                audio_bytes, content_type, filename = stt.download_audio_url(audio_url)
            finally:
                stt._download_cap_override = prev_override

            chunks = stt.plan_chunks(audio_bytes, filename=filename, content_type=content_type)
            total_chunks = len(chunks)
            yield _sse_frame(
                {
                    "type": "status",
                    "stage": "transcribing",
                    "message": (
                        f"Transcribing with Fish Audio ({total_chunks} parts)…"
                        if total_chunks > 1
                        else "Transcribing with Fish Audio…"
                    ),
                    "audio_bytes": len(audio_bytes),
                    "total_chunks": total_chunks,
                }
            )

            started_at = time.monotonic()
            heartbeat_interval = max(0.01, float(getattr(stt, "HEARTBEAT_INTERVAL_SECONDS", 5.0)))

            if total_chunks == 1:
                with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                    future = pool.submit(
                        stt.transcribe_bytes,
                        audio_bytes,
                        filename=filename,
                        content_type=content_type,
                        language=payload.language,
                        verbatim=payload.verbatim,
                        keyterms=payload.keyterms,
                    )
                    while True:
                        try:
                            result = future.result(timeout=heartbeat_interval)
                            break
                        except concurrent.futures.TimeoutError:
                            elapsed = round(time.monotonic() - started_at, 1)
                            yield _sse_frame(
                                {
                                    "type": "heartbeat",
                                    "stage": "transcribing",
                                    "elapsed_seconds": elapsed,
                                }
                            )

                result = _persist_if_item(result, source_kind="stt")
                segments = result.get("segments") or []
                total = len(segments)
                for idx, seg in enumerate(segments):
                    yield _sse_frame(
                        {
                            "type": "segment",
                            "index": idx,
                            "total": total,
                            "segment": seg,
                        }
                    )
                yield _sse_frame({"type": "done", **result})
                return

            # Multi-chunk long-podcast streaming: transcribe sequentially and emit offset-aligned turns progressively
            chunk_results: list[dict[str, Any]] = []
            emitted_count = 0
            prev_start_ms = 0
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                for chunk in chunks:
                    yield _sse_frame(
                        {
                            "type": "status",
                            "stage": "transcribing",
                            "message": f"Transcribing part {chunk.index + 1} of {total_chunks}…",
                            "chunk_index": chunk.index,
                            "total_chunks": total_chunks,
                        }
                    )
                    future = pool.submit(
                        stt.transcribe_chunk,
                        chunk,
                        language=payload.language,
                        verbatim=payload.verbatim,
                        keyterms=payload.keyterms,
                    )
                    while True:
                        try:
                            part_res = future.result(timeout=heartbeat_interval)
                            break
                        except concurrent.futures.TimeoutError:
                            elapsed = round(time.monotonic() - started_at, 1)
                            yield _sse_frame(
                                {
                                    "type": "heartbeat",
                                    "stage": "transcribing",
                                    "elapsed_seconds": elapsed,
                                    "chunk_index": chunk.index,
                                    "total_chunks": total_chunks,
                                }
                            )
                    chunk_results.append(part_res)
                    for seg in part_res.get("segments") or []:
                        seg_text = str(seg.get("text", "")).strip()
                        if not seg_text:
                            continue
                        shifted_start = max(prev_start_ms, chunk.offset_ms + max(0, int(seg.get("start_ms", 0))))
                        shifted_end = max(
                            shifted_start,
                            chunk.offset_ms + max(0, int(seg.get("end_ms", seg.get("start_ms", 0)))),
                        )
                        prev_start_ms = shifted_start
                        yield _sse_frame(
                            {
                                "type": "segment",
                                "index": emitted_count,
                                "segment": {
                                    "start_ms": shifted_start,
                                    "end_ms": shifted_end,
                                    "text": seg_text,
                                    "speaker": seg.get("speaker"),
                                },
                            }
                        )
                        emitted_count += 1

            stitched = stitch_chunk_results(chunks, chunk_results)
            stitched = _persist_if_item(stitched, source_kind="stt")
            yield _sse_frame({"type": "done", **stitched})
        except (FishSTTError, PaidFallbackNotApprovedError, UnsafeURLError) as exc:
            _status, code, message = _map_stt_exception(exc)
            yield _sse_frame(
                {
                    "type": "error",
                    "code": code,
                    "message": message,
                }
            )
        except Exception:
            logger.exception("Fish Audio transcribe-2-pro request failed")
            yield _sse_frame(
                {
                    "type": "error",
                    "code": "STT_UPSTREAM_ERROR",
                    "message": "Fish Audio transcribe-2-pro request failed.",
                }
            )

    response = StreamingHttpResponse(_stream_events(), content_type="text/event-stream")
    response["Cache-Control"] = "no-cache"
    response["X-Accel-Buffering"] = "no"
    return response
