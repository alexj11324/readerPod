from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from django.db.models import Count
from django.http import HttpResponse
from ninja import Header, Router, Schema, Status
from pydantic import Field

from apps.accounts.models import UserProfile
from apps.ai_companion.models import CoReaderMessage, CoReaderThread
from apps.ai_companion.service import (
    CoReaderGatewayError,
    CoReaderGatewayTimeoutError,
    CoReaderNotFoundError,
    CoReaderQuotaExceededError,
    CoReaderValidationError,
    cancel_co_reader_message,
    create_thread,
    format_sse_stream,
    get_authorized_thread,
    get_co_reader_quota_snapshot,
    send_co_reader_message,
    soft_delete_thread,
)
from apps.core.provider_governance import PaidFallbackNotApprovedError

router = Router(tags=["co-reader"])

RoleLiteral = Literal["user", "assistant"]
ActionKindLiteral = Literal["qa", "explain_term", "background", "followup"]
MessageStatusLiteral = Literal["streaming", "completed", "cancelled", "failed"]
VerificationStatusLiteral = Literal[
    "all_verified", "stripped_invalid", "no_citations", "not_applicable"
]
EvidenceKindLiteral = Literal["in_article", "external_retrieval", "general_context"]
ExternalEvidenceKindLiteral = Literal["external_retrieval", "general_context"]


class ErrorResponseSchema(Schema):
    code: str
    message: str
    request_id: str | None = None


class CoReaderThreadCreateRequestSchema(Schema):
    library_item_id: UUID
    allow_external_context: bool = True
    title: str = Field(default="", max_length=255)


class CoReaderThreadSummarySchema(Schema):
    id: UUID
    library_item_id: UUID
    article_id: UUID
    content_version: int
    title: str
    allow_external_context: bool
    message_count: int
    updated_at: datetime


class CoReaderThreadListResponseSchema(Schema):
    items: list[CoReaderThreadSummarySchema]


class AnswerSectionSchema(Schema):
    evidence_kind: EvidenceKindLiteral
    body_markdown: str
    citation_indices: list[int]
    external_ref_indices: list[int] = Field(default_factory=list)
    unverified_flag: bool = False


class CitationClaimSchema(Schema):
    citation_index: int = Field(ge=1)
    locator_id: str
    evidence_kind: Literal["in_article"] = "in_article"
    quoted_snippet: str = Field(max_length=1000)
    verified: Literal[True] = True


class ExternalSourceRefSchema(Schema):
    ref_index: int = Field(ge=1)
    evidence_kind: ExternalEvidenceKindLiteral
    title: str
    url: str | None = None
    domain: str | None = None
    disclaimer: str


class CoReaderMessageSchema(Schema):
    id: UUID
    thread_id: UUID
    role: RoleLiteral
    action_kind: ActionKindLiteral
    response_language: str
    selected_locator_ids: list[str] = Field(default_factory=list)
    selected_quote: str = ""
    content_markdown: str
    answer_sections: list[AnswerSectionSchema] = Field(default_factory=list)
    citations: list[CitationClaimSchema] = Field(default_factory=list)
    external_sources: list[ExternalSourceRefSchema] = Field(default_factory=list)
    status: MessageStatusLiteral
    verification_status: VerificationStatusLiteral
    stripped_citation_count: int = Field(ge=0)
    error_code: str | None = None
    created_at: datetime


class CoReaderThreadDetailSchema(Schema):
    thread: CoReaderThreadSummarySchema
    messages: list[CoReaderMessageSchema]


class CoReaderMessageRequestSchema(Schema):
    action_kind: ActionKindLiteral
    prompt: str = Field(min_length=1, max_length=4000)
    response_language: str
    selected_locator_ids: list[str] = Field(default_factory=list)
    selected_quote: str = Field(default="", max_length=4000)
    allow_external_context: bool | None = None


class CoReaderMessageResponseSchema(Schema):
    user_message: CoReaderMessageSchema
    assistant_message: CoReaderMessageSchema


class CoReaderCancelResponseSchema(Schema):
    message_id: UUID
    status: Literal["cancelled", "completed"]


class CoReaderQuotaSnapshotSchema(Schema):
    billing_period: str
    tier: Literal["free", "pro"]
    messages_used: int
    messages_limit: int
    remaining_messages: int
    reset_at: datetime


class CoReaderQuotaExceededErrorSchema(Schema):
    code: Literal["quota_exceeded", "budget_exceeded"] = "quota_exceeded"
    message: str
    quota: CoReaderQuotaSnapshotSchema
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


def _serialize_thread_summary(
    thread: CoReaderThread, *, message_count: int | None = None
) -> CoReaderThreadSummarySchema:
    if message_count is None:
        annotated = getattr(thread, "message_count", None)
        message_count = int(annotated) if annotated is not None else thread.messages.count()
    return CoReaderThreadSummarySchema(
        id=thread.id,
        library_item_id=thread.library_item_id,
        article_id=thread.article_id,
        content_version=thread.content_version,
        title=thread.title or "",
        allow_external_context=thread.allow_external_context,
        message_count=message_count,
        updated_at=thread.updated_at,
    )


def _serialize_message(msg: CoReaderMessage) -> CoReaderMessageSchema:
    return CoReaderMessageSchema(
        id=msg.id,
        thread_id=msg.thread_id,
        role=msg.role,  # type: ignore[arg-type]
        action_kind=msg.action_kind,  # type: ignore[arg-type]
        response_language=msg.response_language,
        selected_locator_ids=list(msg.selected_locator_ids or []),
        selected_quote=msg.selected_quote or "",
        content_markdown=msg.content_markdown or "",
        answer_sections=[AnswerSectionSchema(**sec) for sec in (msg.answer_sections or [])],
        citations=[CitationClaimSchema(**cit) for cit in (msg.citations or [])],
        external_sources=[ExternalSourceRefSchema(**ext) for ext in (msg.external_sources or [])],
        status=msg.status,  # type: ignore[arg-type]
        verification_status=msg.verification_status,  # type: ignore[arg-type]
        stripped_citation_count=msg.stripped_citation_count,
        error_code=msg.error_code,
        created_at=msg.created_at,
    )


@router.get(
    "/co-reader/threads",
    response={200: CoReaderThreadListResponseSchema},
    operation_id="listCoReaderThreads",
)
def list_co_reader_threads(request: Any, library_item_id: UUID):
    user = _get_current_user(request)
    threads = (
        CoReaderThread.objects.filter(
            user=user, library_item_id=library_item_id, deleted_at__isnull=True
        )
        .annotate(message_count=Count("messages"))
        .order_by("-updated_at")
    )
    return Status(
        200,
        CoReaderThreadListResponseSchema(items=[_serialize_thread_summary(t) for t in threads]),
    )


@router.post(
    "/co-reader/threads",
    response={
        201: CoReaderThreadDetailSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="createCoReaderThread",
)
def create_co_reader_thread(
    request: Any,
    payload: CoReaderThreadCreateRequestSchema,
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
        thread = create_thread(
            user=user,
            library_item_id=payload.library_item_id,
            allow_external_context=payload.allow_external_context,
            title=payload.title,
            idempotency_key=idem_key,
        )
    except CoReaderNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))

    messages = [_serialize_message(m) for m in thread.messages.all().order_by("created_at")]
    return Status(
        201,
        CoReaderThreadDetailSchema(
            thread=_serialize_thread_summary(thread, message_count=len(messages)),
            messages=messages,
        ),
    )


@router.get(
    "/co-reader/threads/{thread_id}",
    response={200: CoReaderThreadDetailSchema, 404: ErrorResponseSchema},
    operation_id="getCoReaderThread",
)
def get_co_reader_thread(request: Any, thread_id: UUID):
    user = _get_current_user(request)
    try:
        thread = get_authorized_thread(user, thread_id)
    except CoReaderNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))

    messages = [_serialize_message(m) for m in thread.messages.all().order_by("created_at")]
    return Status(
        200,
        CoReaderThreadDetailSchema(
            thread=_serialize_thread_summary(thread, message_count=len(messages)),
            messages=messages,
        ),
    )


@router.delete(
    "/co-reader/threads/{thread_id}",
    response={204: None, 404: ErrorResponseSchema},
    operation_id="deleteCoReaderThread",
)
def delete_co_reader_thread(request: Any, thread_id: UUID):
    user = _get_current_user(request)
    try:
        soft_delete_thread(user, thread_id)
    except CoReaderNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    return Status(204, None)


@router.post(
    "/co-reader/threads/{thread_id}/messages",
    response={
        200: CoReaderMessageResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        429: CoReaderQuotaExceededErrorSchema,
        502: ErrorResponseSchema,
        504: ErrorResponseSchema,
    },
    operation_id="sendCoReaderMessage",
)
def send_co_reader_message_endpoint(
    request: Any,
    thread_id: UUID,
    payload: CoReaderMessageRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
    accept: str | None = Header(default="application/json", alias="Accept"),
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
        user_msg, assistant_msg = send_co_reader_message(
            user=user,
            thread_id=thread_id,
            action_kind=payload.action_kind,
            prompt=payload.prompt,
            response_language=payload.response_language,
            selected_locator_ids=payload.selected_locator_ids,
            selected_quote=payload.selected_quote,
            allow_external_context=payload.allow_external_context,
            idempotency_key=idem_key,
        )
    except CoReaderValidationError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_request", message=str(exc)))
    except CoReaderNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))
    except CoReaderQuotaExceededError as exc:
        return Status(
            429,
            CoReaderQuotaExceededErrorSchema(
                code="quota_exceeded",
                message=exc.message,
                quota=CoReaderQuotaSnapshotSchema(**exc.snapshot),
            ),
        )
    except CoReaderGatewayTimeoutError as exc:
        return Status(504, ErrorResponseSchema(code="gateway_timeout", message=str(exc)))
    except PaidFallbackNotApprovedError as exc:
        if getattr(exc, "http_status", 403) == 429:
            return Status(
                429,
                CoReaderQuotaExceededErrorSchema(
                    code="budget_exceeded",
                    message=str(exc),
                    quota=CoReaderQuotaSnapshotSchema(**get_co_reader_quota_snapshot(user)),
                ),
            )
        return Status(502, ErrorResponseSchema(code="budget_rejected", message=str(exc)))
    except CoReaderGatewayError as exc:
        return Status(502, ErrorResponseSchema(code=exc.error_code, message=exc.message))

    response_obj = CoReaderMessageResponseSchema(
        user_message=_serialize_message(user_msg),
        assistant_message=_serialize_message(assistant_msg),
    )

    if accept and "text/event-stream" in accept.lower():
        sse_body = format_sse_stream(response_obj.model_dump(mode="json"))
        return HttpResponse(sse_body, content_type="text/event-stream", status=200)

    return Status(200, response_obj)


@router.post(
    "/co-reader/messages/{message_id}/cancel",
    response={200: CoReaderCancelResponseSchema, 404: ErrorResponseSchema},
    operation_id="cancelCoReaderMessage",
)
def cancel_co_reader_message_endpoint(request: Any, message_id: UUID):
    user = _get_current_user(request)
    try:
        msg = cancel_co_reader_message(user=user, message_id=message_id)
    except CoReaderNotFoundError as exc:
        return Status(404, ErrorResponseSchema(code="not_found", message=str(exc)))

    effective_status: Literal["cancelled", "completed"] = (
        "cancelled" if msg.status == CoReaderMessage.Status.CANCELLED else "completed"
    )
    return Status(200, CoReaderCancelResponseSchema(message_id=msg.id, status=effective_status))


@router.get(
    "/co-reader/quota",
    response={200: CoReaderQuotaSnapshotSchema},
    operation_id="getCoReaderQuota",
)
def get_co_reader_quota(request: Any):
    user = _get_current_user(request)
    return Status(200, CoReaderQuotaSnapshotSchema(**get_co_reader_quota_snapshot(user)))
