import os
import secrets
from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from django.conf import settings
from django.http import HttpResponse, JsonResponse
from django.utils import timezone
from ninja import Header, Router, Schema, Status
from ninja.security import HttpBearer
from pydantic import Field

from apps.accounts.auth import ExistingClerkBearerAuth, _extract_header
from apps.accounts.models import UserProfile
from apps.audio.api import (
    AnnotationSchema,
    HighlightColorLiteral,
    PresentationStyleLiteral,
)
from apps.audio.service import AudioNotFoundError, AudioValidationError
from apps.extended.models import (
    AiPodcastEpisode,
    BrowserExtensionToken,
    ExportIntegration,
    ExtendedDocument,
    NewsletterAlias,
)
from apps.extended.service import (
    ACTIVE_EXPORT_PROVIDERS,
    DEFAULT_EXTENSION_OAUTH_SCOPES,
    OAUTH_CODE_TTL_SECONDS,
    AiPodcastQuotaExceededError,
    DocumentSizeLimitError,
    ExtensionPayloadTooLargeError,
    ExtensionValidationError,
    ExtractionPolicyBlockedError,
    ForwardingInboxAccessError,
    InvalidAuthorizedCaptureError,
    InvalidExtensionKeyError,
    ProEntitlementRequiredError,
    _serialize_extension_highlight,
    authenticate_browser_extension_token_with_record,
    complete_document_upload,
    configure_export_integration,
    connect_gmail_oauth,
    create_ai_podcast_episode,
    create_document_upload,
    create_extension_highlight,
    create_extension_oauth_code,
    delete_extension_highlight,
    disable_newsletter_alias,
    disconnect_export_integration,
    disconnect_gmail_oauth,
    document_binary_store,
    exchange_extension_oauth_code,
    get_gmail_status,
    get_or_provision_newsletter_alias,
    import_from_browser_extension,
    ingest_inbound_newsletter,
    issue_browser_extension_token,
    list_extension_highlights,
    list_owned_forwarded_newsletters,
    lookup_browser_extension_url,
    revoke_browser_extension_token_record,
    rotate_newsletter_alias,
    serialize_ai_podcast,
    serialize_document_status,
    trigger_export_sync,
    update_blocked_newsletter_senders,
    update_extension_highlight,
    update_extension_library_item,
)
from apps.extraction.security import UnsafeURLError
from apps.library.api import PreextractedContentSchema, _can_trust_preextracted_content

router = Router(tags=["extended"])

ProviderLiteral = Literal["readwise", "obsidian"]
TriggerProviderLiteral = Literal["readwise"]
BrowserLiteral = Literal["safari", "chrome", "firefox"]


class ExtensionImportAuth(HttpBearer):
    """Authenticates scoped desktop browser extension opaque bearer tokens."""

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        resolved = authenticate_browser_extension_token_with_record(token)
        if resolved is None:
            return None
        user, token_obj = resolved
        request.extension_token = token_obj
        return user


class EmailWorkerSecretAuth(HttpBearer):
    """Authenticates internal Cloudflare Email Routing Worker inbound deliveries before schema parsing."""

    def authenticate(self, request: Any, token: str) -> str | None:
        return "email_worker" if _verify_email_worker_auth(request) else None


extension_import_auth = ExtensionImportAuth()
existing_clerk_auth = ExistingClerkBearerAuth()
email_worker_auth = EmailWorkerSecretAuth()


class ErrorResponseSchema(Schema):
    error_code: str
    message: str
    request_id: str | None = None


class NewsletterAliasSchema(Schema):
    id: UUID
    address: str
    status: Literal["active", "rotated", "disabled"]
    blocked_senders: list[str]
    forward_confirmations: bool
    created_at: datetime


class UpdateBlockedSenderRequestSchema(Schema):
    action: Literal["block", "unblock"]
    sender: str = Field(max_length=255)


class InboundNewsletterPayloadSchema(Schema):
    recipient_local_part: str
    sender_email: str
    sender_name: str | None = None
    message_id: str
    subject: str
    html_body: str | None = None
    text_body: str | None = None
    spf_pass: bool
    dkim_pass: bool
    received_at: datetime | None = None
    list_id: str | None = None
    snippet: str | None = None
    hero_image_url: str | None = None
    markdown_body: str | None = None
    blocks: list[dict[str, Any]] | None = None
    sidecar: dict[str, Any] | None = None


class InboundNewsletterResponseSchema(Schema):
    status: Literal["queued", "rejected_blocked_sender", "ignored_duplicate"]
    job_id: UUID | None = None


class ForwardedNewsletterItemSchema(Schema):
    id: str
    thread_id: str | None = None
    title: str
    sender_name: str
    sender_email: str
    list_id: str | None = None
    received_at: str
    snippet: str
    html_content: str | None = None
    plain_text: str
    blocks: list[dict[str, Any]] = Field(default_factory=list)
    markdown_body: str | None = None
    content_format: str | None = None
    content_sha256: str | None = None
    sidecar: dict[str, Any] | None = None
    hero_image_url: str | None = None
    word_count: int
    estimated_read_minutes: int
    source: Literal["forwarding"] = "forwarding"
    url: str | None = None


class ForwardingInboxResponseSchema(Schema):
    ok: Literal[True] = True
    token: str
    forwarding_address: str
    count: int
    items: list[ForwardedNewsletterItemSchema]


class ForwardingInboxErrorSchema(Schema):
    ok: Literal[False] = False
    code: str
    error_code: str
    message: str


class GmailConnectionSchema(Schema):
    gmail_address: str | None = None
    status: Literal["disconnected", "active", "revoked", "error"]
    selected_senders: list[str]
    selected_labels: list[str]
    last_synced_at: datetime | None = None
    last_error_code: str | None = None


class ConnectGmailRequestSchema(Schema):
    authorization_code: str
    redirect_uri: str
    selected_senders: list[str] = Field(default_factory=list)
    selected_labels: list[str] = Field(default_factory=list)


class BrowserExtensionTokenInfoSchema(Schema):
    id: UUID
    browser: BrowserLiteral
    label: str
    scopes: list[str]
    last_used_at: datetime | None = None
    created_at: datetime


class BrowserExtensionTokenListSchema(Schema):
    tokens: list[BrowserExtensionTokenInfoSchema]


class IssueExtensionTokenRequestSchema(Schema):
    browser: BrowserLiteral
    label: str = Field(max_length=128)


class IssueExtensionTokenResponseSchema(Schema):
    token_info: BrowserExtensionTokenInfoSchema
    access_token: str


class BrowserExtensionImportRequestSchema(Schema):
    url: str
    capture_mode: Literal["url_only", "authorized_dom"]
    state: Literal["queue", "archive"] = "queue"
    page_title: str | None = None
    dom_html: str | None = None
    tags: list[str] = Field(default_factory=list)
    note: str = Field(default="", max_length=4000)
    pre_extracted: PreextractedContentSchema | None = None
    preextracted_content: PreextractedContentSchema | None = None


class DocumentImportResponseSchema(Schema):
    library_item_id: UUID
    article_id: UUID
    import_status: Literal["queued", "processing", "ready", "fallback", "failed"]
    visibility_zone: Literal["public", "private"]
    state: Literal["inbox", "queue", "archive"]
    deduplicated: bool


class ExtensionOAuthAuthorizeRequestSchema(Schema):
    client_id: str
    redirect_uri: str = Field(max_length=512)
    code_challenge: str
    code_challenge_method: str = "S256"
    scopes: list[str] = Field(default_factory=lambda: list(DEFAULT_EXTENSION_OAUTH_SCOPES))
    browser: BrowserLiteral = "chrome"
    label: str = Field(default="ReaderPod Browser Extension", max_length=128)


class ExtensionOAuthAuthorizeResponseSchema(Schema):
    code: str
    expires_in: int
    scopes: list[str]


class ExtensionOAuthTokenRequestSchema(Schema):
    grant_type: str
    client_id: str
    code: str
    code_verifier: str
    redirect_uri: str


class ExtensionUserSchema(Schema):
    email: str


class ExtensionOAuthTokenResponseSchema(Schema):
    access_token: str
    token_type: Literal["Bearer"] = "Bearer"
    scopes: list[str]
    token_info: BrowserExtensionTokenInfoSchema
    user: ExtensionUserSchema


class ExtensionMeResponseSchema(Schema):
    token_info: BrowserExtensionTokenInfoSchema
    user: ExtensionUserSchema


class ExtensionLookupResponseSchema(Schema):
    saved: bool
    normalized_url: str
    library_item_id: UUID | None = None
    article_id: UUID | None = None
    state: Literal["inbox", "queue", "archive"] | None = None
    tags: list[str] = Field(default_factory=list)
    note: str = ""
    highlights: list[AnnotationSchema] = Field(default_factory=list)


class ExtensionItemUpdateRequestSchema(Schema):
    tags: list[str] | None = None
    note: str | None = Field(default=None, max_length=4000)
    state: Literal["queue", "archive"] | None = None


class ExtensionItemUpdateResponseSchema(Schema):
    library_item_id: UUID
    article_id: UUID
    state: Literal["inbox", "queue", "archive"]
    tags: list[str] = Field(default_factory=list)
    note: str = ""
    updated_at: datetime


class ExtensionHighlightListResponseSchema(Schema):
    highlights: list[AnnotationSchema] = Field(default_factory=list)


class ExtensionHighlightCreateRequestSchema(Schema):
    url: str | None = None
    page_title: str | None = None
    library_item_id: UUID | None = None
    quoted_text: str = Field(min_length=1, max_length=8000)
    prefix_context: str = Field(default="", max_length=128)
    suffix_context: str = Field(default="", max_length=128)
    note_body: str = Field(default="", max_length=16000)
    color: HighlightColorLiteral = "yellow"
    presentation_style: PresentationStyleLiteral = "highlight"
    web_selector: dict[str, Any] | None = None
    dom_html: str | None = None


class ExtensionHighlightCreateResponseSchema(Schema):
    highlight: AnnotationSchema
    library_item_id: UUID
    article_id: UUID


class ExtensionHighlightUpdateRequestSchema(Schema):
    note_body: str | None = Field(default=None, max_length=16000)
    color: HighlightColorLiteral | None = None
    presentation_style: PresentationStyleLiteral | None = None


class ExtensionHighlightUpdateResponseSchema(Schema):
    highlight: AnnotationSchema


class CreateDocumentUploadRequestSchema(Schema):
    asset_kind: Literal["pdf", "epub"]
    filename: str = Field(max_length=255)
    file_size_bytes: int = Field(ge=1)
    sha256: str = Field(min_length=64, max_length=64)
    tags: list[str] = Field(default_factory=list)


class DocumentUploadSessionSchema(Schema):
    document_id: UUID
    upload_url: str | None = None
    expires_at: datetime | None = None


class DocumentAssetStatusSchema(Schema):
    document_id: UUID
    article_id: UUID | None = None
    asset_kind: Literal["pdf", "epub"]
    status: Literal["uploading", "processing", "ready", "fallback_original_only", "failed"]
    drm_status: Literal["pending", "drm_free", "drm_rejected"]
    has_text_layer: bool
    page_or_spine_count: int
    toc: list[dict[str, Any]]
    signed_binary_url: str | None = None
    signed_locator_map_url: str | None = None
    error_code: str | None = None


class ExportIntegrationSchema(Schema):
    provider: ProviderLiteral
    status: Literal["disconnected", "active", "paused", "revoked", "error"]
    auto_sync_enabled: bool
    config: dict[str, Any] = Field(default_factory=dict)
    last_synced_at: datetime | None = None
    last_error_code: str | None = None


class ExportIntegrationListSchema(Schema):
    integrations: list[ExportIntegrationSchema]


class ConfigureExportIntegrationRequestSchema(Schema):
    oauth_code: str | None = None
    api_token: str | None = None
    auto_sync_enabled: bool | None = None
    config: dict[str, Any] | None = None


class TriggerExportRequestSchema(Schema):
    library_item_ids: list[UUID] | None = None


class TriggerExportResponseSchema(Schema):
    job_id: UUID
    status: Literal["queued"]


class GenerateAiPodcastRequestSchema(Schema):
    article_id: UUID
    target_language: str = Field(min_length=2, max_length=16)


class AiPodcastEpisodeSchema(Schema):
    id: UUID
    article_id: UUID
    target_language: str
    status: Literal["queued", "scripting", "synthesizing", "ready", "failed"]
    disclosure_label: str
    signed_audio_url: str | None = None
    signed_script_url: str | None = None
    duration_seconds: int | None = None
    created_at: datetime


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def _verify_email_worker_auth(request: Any) -> bool:
    # Distinct inbound email ingestion service credential; never accept user-proxied headers
    # or hardcoded fallback secrets when EMAIL_WORKER_SECRET is not configured.
    if _extract_header(request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID"):
        return False
    configured = getattr(settings, "EMAIL_WORKER_SECRET", None)
    if configured is None:
        configured = os.environ.get("EMAIL_WORKER_SECRET", "")
    expected = str(configured).strip()
    if not expected:
        return False
    auth_header = request.headers.get("Authorization", "")
    if not auth_header.startswith("Bearer "):
        return False
    provided = auth_header[len("Bearer ") :].strip()
    return bool(provided) and secrets.compare_digest(provided, expected)


def _private_json(payload: dict[str, Any], status: int = 200) -> JsonResponse:
    return JsonResponse(
        payload,
        status=status,
        headers={"Cache-Control": "private, no-store", "Vary": "Authorization"},
    )


def _private_no_content() -> HttpResponse:
    response = HttpResponse(status=204)
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    return response


def _get_extension_token_record(request: Any) -> BrowserExtensionToken:
    token_obj = getattr(request, "extension_token", None)
    if not isinstance(token_obj, BrowserExtensionToken):
        raise PermissionError("Authenticated BrowserExtensionToken required")
    return token_obj


def _require_extension_scope(request: Any, required_scope: str) -> JsonResponse | None:
    token_obj = getattr(request, "extension_token", None)
    scopes = list(token_obj.scopes or []) if isinstance(token_obj, BrowserExtensionToken) else []
    if required_scope not in scopes:
        return _private_json(
            {
                "error_code": "insufficient_scope",
                "message": f"Extension token lacks required scope '{required_scope}'.",
            },
            status=403,
        )
    return None


def _serialize_alias(alias: NewsletterAlias) -> NewsletterAliasSchema:
    return NewsletterAliasSchema(
        id=alias.id,
        address=alias.address,
        status=alias.status,  # type: ignore[arg-type]
        blocked_senders=list(alias.blocked_senders or []),
        forward_confirmations=alias.forward_confirmations,
        created_at=alias.created_at,
    )


def _serialize_token(token: BrowserExtensionToken) -> BrowserExtensionTokenInfoSchema:
    return BrowserExtensionTokenInfoSchema(
        id=token.id,
        browser=token.browser,  # type: ignore[arg-type]
        label=token.label,
        scopes=list(token.scopes or []),
        last_used_at=token.last_used_at,
        created_at=token.created_at,
    )


def _serialize_integration(integration: ExportIntegration) -> ExportIntegrationSchema:
    return ExportIntegrationSchema(
        provider=integration.provider,  # type: ignore[arg-type]
        status=integration.status,  # type: ignore[arg-type]
        auto_sync_enabled=integration.auto_sync_enabled,
        config=dict(integration.config_json or {}),
        last_synced_at=integration.last_synced_at,
        last_error_code=integration.last_error_code,
    )


# --- Newsletters ---


@router.get(
    "/newsletters/alias",
    response={200: NewsletterAliasSchema},
    operation_id="getNewsletterAlias",
)
def get_newsletter_alias(request: Any):
    user = _get_current_user(request)
    alias = get_or_provision_newsletter_alias(user)
    return _private_json(_serialize_alias(alias).model_dump(mode="json"), status=200)


@router.post(
    "/newsletters/alias",
    response={201: NewsletterAliasSchema},
    operation_id="rotateNewsletterAlias",
)
def rotate_newsletter_alias_endpoint(request: Any):
    user = _get_current_user(request)
    alias = rotate_newsletter_alias(user)
    return _private_json(_serialize_alias(alias).model_dump(mode="json"), status=201)


@router.delete(
    "/newsletters/alias",
    response={200: NewsletterAliasSchema, 404: ErrorResponseSchema},
    operation_id="disableNewsletterAlias",
)
def disable_newsletter_alias_endpoint(request: Any):
    user = _get_current_user(request)
    alias = disable_newsletter_alias(user)
    if alias is None:
        return _private_json(
            {"error_code": "not_found", "message": "No newsletter forwarding alias found."},
            status=404,
        )
    return _private_json(_serialize_alias(alias).model_dump(mode="json"), status=200)


@router.post(
    "/newsletters/alias/blocked-senders",
    response={200: NewsletterAliasSchema},
    operation_id="updateBlockedNewsletterSenders",
)
def update_blocked_newsletter_senders_endpoint(
    request: Any, payload: UpdateBlockedSenderRequestSchema
):
    user = _get_current_user(request)
    alias = update_blocked_newsletter_senders(
        user=user, action=payload.action, sender=payload.sender
    )
    return _private_json(_serialize_alias(alias).model_dump(mode="json"), status=200)


@router.get(
    "/newsletters/inbox",
    auth=existing_clerk_auth,
    response={
        200: ForwardingInboxResponseSchema,
        400: ForwardingInboxErrorSchema,
        403: ForwardingInboxErrorSchema,
    },
    operation_id="getForwardedNewsletterInbox",
)
def get_forwarded_newsletter_inbox(
    request: Any,
    token: str | None = None,
    address: str | None = None,
    limit: int = 25,
):
    user = _get_current_user(request)
    requested = (token or "").strip() or (address or "").strip() or None
    try:
        payload = list_owned_forwarded_newsletters(
            user=user,
            requested_alias=requested,
            limit=limit,
        )
    except ForwardingInboxAccessError as exc:
        return _private_json(
            {
                "ok": False,
                "code": exc.code,
                "error_code": exc.code,
                "message": exc.message,
            },
            status=exc.status_code,
        )
    return _private_json(payload, status=200)


@router.post(
    "/internal/newsletters/inbound",
    auth=email_worker_auth,
    response={202: InboundNewsletterResponseSchema, 401: ErrorResponseSchema},
    operation_id="ingestInboundNewsletterEmail",
)
def ingest_inbound_newsletter_email(request: Any, payload: InboundNewsletterPayloadSchema):
    res = ingest_inbound_newsletter(payload.model_dump())
    return Status(202, InboundNewsletterResponseSchema(**res))


# --- Gmail OAuth ---


@router.get(
    "/newsletters/gmail",
    response={200: GmailConnectionSchema},
    operation_id="getGmailConnectionStatus",
)
def get_gmail_connection_status(request: Any):
    user = _get_current_user(request)
    return Status(200, GmailConnectionSchema(**get_gmail_status(user)))


@router.post(
    "/newsletters/gmail",
    response={200: GmailConnectionSchema},
    operation_id="connectGmailOAuth",
)
def connect_gmail_oauth_endpoint(request: Any, payload: ConnectGmailRequestSchema):
    user = _get_current_user(request)
    res = connect_gmail_oauth(
        user=user,
        authorization_code=payload.authorization_code,
        selected_senders=payload.selected_senders,
        selected_labels=payload.selected_labels,
    )
    return Status(200, GmailConnectionSchema(**res))


@router.delete(
    "/newsletters/gmail",
    response={204: None},
    operation_id="disconnectGmailOAuth",
)
def disconnect_gmail_oauth_endpoint(request: Any):
    user = _get_current_user(request)
    disconnect_gmail_oauth(user)
    return Status(204, None)


# --- Browser Extension Tokens & Imports ---


@router.get(
    "/extensions/tokens",
    response={200: BrowserExtensionTokenListSchema},
    operation_id="listBrowserExtensionTokens",
)
def list_browser_extension_tokens(request: Any):
    user = _get_current_user(request)
    tokens = BrowserExtensionToken.objects.filter(user=user, revoked_at__isnull=True).order_by(
        "-created_at"
    )
    return Status(
        200,
        BrowserExtensionTokenListSchema(tokens=[_serialize_token(t) for t in tokens]),
    )


@router.post(
    "/extensions/tokens",
    response={201: IssueExtensionTokenResponseSchema},
    operation_id="issueBrowserExtensionToken",
)
def issue_browser_extension_token_endpoint(
    request: Any, payload: IssueExtensionTokenRequestSchema
):
    user = _get_current_user(request)
    token_obj, plaintext = issue_browser_extension_token(
        user=user, browser=payload.browser, label=payload.label
    )
    return Status(
        201,
        IssueExtensionTokenResponseSchema(
            token_info=_serialize_token(token_obj),
            access_token=plaintext,
        ),
    )


@router.delete(
    "/extensions/tokens/{token_id}",
    response={204: None},
    operation_id="revokeBrowserExtensionToken",
)
def revoke_browser_extension_token(request: Any, token_id: UUID):
    user = _get_current_user(request)
    BrowserExtensionToken.objects.filter(
        id=token_id, user=user, revoked_at__isnull=True
    ).update(revoked_at=timezone.now())
    return Status(204, None)


@router.post(
    "/extensions/oauth/authorize",
    auth=existing_clerk_auth,
    response={
        201: ExtensionOAuthAuthorizeResponseSchema,
        400: ErrorResponseSchema,
    },
    operation_id="authorizeBrowserExtensionOAuth",
)
def authorize_browser_extension_oauth(
    request: Any,
    payload: ExtensionOAuthAuthorizeRequestSchema,
):
    user = _get_current_user(request)
    try:
        _, code, scopes = create_extension_oauth_code(
            user=user,
            client_id=payload.client_id,
            redirect_uri=payload.redirect_uri,
            code_challenge=payload.code_challenge,
            code_challenge_method=payload.code_challenge_method,
            scopes=payload.scopes,
            browser=payload.browser,
            label=payload.label,
        )
    except ExtensionValidationError as exc:
        return _private_json(
            {"error_code": exc.error_code, "message": exc.message},
            status=400,
        )
    return _private_json(
        {
            "code": code,
            "expires_in": OAUTH_CODE_TTL_SECONDS,
            "scopes": scopes,
        },
        status=201,
    )


@router.post(
    "/extensions/oauth/token",
    auth=None,
    response={
        200: ExtensionOAuthTokenResponseSchema,
        400: ErrorResponseSchema,
    },
    operation_id="exchangeBrowserExtensionOAuthToken",
)
def exchange_browser_extension_oauth_token(
    request: Any,
    payload: ExtensionOAuthTokenRequestSchema,
):
    try:
        owner, token_obj, plaintext = exchange_extension_oauth_code(
            grant_type=payload.grant_type,
            client_id=payload.client_id,
            code=payload.code,
            code_verifier=payload.code_verifier,
            redirect_uri=payload.redirect_uri,
        )
    except ExtensionValidationError as exc:
        return _private_json(
            {"error_code": exc.error_code, "message": exc.message},
            status=400,
        )
    return _private_json(
        {
            "access_token": plaintext,
            "token_type": "Bearer",
            "scopes": list(token_obj.scopes or []),
            "token_info": _serialize_token(token_obj).model_dump(mode="json"),
            "user": {"email": owner.email or ""},
        },
        status=200,
    )


@router.post(
    "/extensions/oauth/revoke",
    auth=extension_import_auth,
    response={204: None},
    operation_id="revokeCurrentBrowserExtensionOAuthToken",
)
def revoke_current_browser_extension_oauth_token(request: Any):
    _get_current_user(request)
    token_obj = _get_extension_token_record(request)
    revoke_browser_extension_token_record(token_obj)
    return _private_no_content()


@router.get(
    "/extensions/me",
    auth=extension_import_auth,
    response={200: ExtensionMeResponseSchema},
    operation_id="getBrowserExtensionMe",
)
def get_browser_extension_me(request: Any):
    user = _get_current_user(request)
    token_obj = _get_extension_token_record(request)
    return _private_json(
        {
            "token_info": _serialize_token(token_obj).model_dump(mode="json"),
            "user": {"email": user.email or ""},
        },
        status=200,
    )


@router.post(
    "/extensions/imports",
    auth=extension_import_auth,
    response={
        200: DocumentImportResponseSchema,
        201: DocumentImportResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        413: ErrorResponseSchema,
    },
    operation_id="importFromBrowserExtension",
)
def import_from_browser_extension_endpoint(
    request: Any,
    payload: BrowserExtensionImportRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "import:write")
    if scope_denied is not None:
        return scope_denied
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return _private_json(
            {
                "error_code": "invalid_idempotency_key",
                "message": "Idempotency-Key header is required (8-128 chars).",
            },
            status=400,
        )

    incoming_pre = payload.pre_extracted or payload.preextracted_content
    trusted_pre = incoming_pre if (incoming_pre is not None and _can_trust_preextracted_content(request)) else None
    explicit_state = "state" in payload.model_fields_set

    try:
        item, deduplicated = import_from_browser_extension(
            user=user,
            url=payload.url,
            capture_mode=payload.capture_mode,
            state=payload.state,
            explicit_state=explicit_state,
            page_title=payload.page_title,
            dom_html=payload.dom_html,
            tags=payload.tags,
            note=payload.note,
            idempotency_key=idempotency_key.strip(),
            pre_extracted=trusted_pre,
        )
    except InvalidExtensionKeyError:
        return _private_json(
            {
                "error_code": "invalid_idempotency_key",
                "message": "Idempotency-Key header is required (8-128 chars).",
            },
            status=400,
        )
    except InvalidAuthorizedCaptureError:
        return _private_json(
            {
                "error_code": "content_not_ready",
                "message": "Authorized page capture did not contain readable article content.",
            },
            status=400,
        )
    except ExtensionPayloadTooLargeError:
        return _private_json(
            {
                "error_code": "payload_too_large",
                "message": "Authorized DOM payload exceeds the maximum supported size.",
            },
            status=413,
        )
    except ExtensionValidationError as exc:
        return _private_json({"error_code": exc.error_code, "message": exc.message}, status=400)
    except ExtractionPolicyBlockedError:
        return _private_json(
            {
                "error_code": "domain_blocklisted",
                "message": "This URL cannot be imported under ReaderPod extraction policy.",
            },
            status=403,
        )
    except UnsafeURLError:
        return _private_json(
            {
                "error_code": "invalid_url",
                "message": "The supplied URL is not a valid public http(s) address.",
            },
            status=400,
        )

    return _private_json(
        {
            "library_item_id": str(item.id),
            "article_id": str(item.article_id),
            "import_status": item.import_status,
            "visibility_zone": item.article.visibility_zone,
            "state": item.state,
            "deduplicated": deduplicated,
        },
        status=200 if deduplicated else 201,
    )


@router.patch(
    "/extensions/items/{item_id}",
    auth=extension_import_auth,
    response={
        200: ExtensionItemUpdateResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="updateExtensionLibraryItem",
)
def update_extension_library_item_endpoint(
    request: Any,
    item_id: UUID,
    payload: ExtensionItemUpdateRequestSchema,
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "import:write")
    if scope_denied is not None:
        return scope_denied

    fields_set = payload.model_fields_set
    try:
        item = update_extension_library_item(
            user=user,
            item_id=item_id,
            tags=payload.tags,
            update_tags=("tags" in fields_set and payload.tags is not None),
            note=payload.note,
            update_note=("note" in fields_set and payload.note is not None),
            state=payload.state,
            update_state=("state" in fields_set and payload.state is not None),
        )
    except ExtensionValidationError as exc:
        return _private_json({"error_code": exc.error_code, "message": exc.message}, status=400)
    except AudioNotFoundError:
        return _private_json(
            {"error_code": "not_found", "message": "Library item not found."}, status=404
        )

    return _private_json(
        {
            "library_item_id": str(item.id),
            "article_id": str(item.article_id),
            "state": item.state,
            "tags": list(item.tags or []),
            "note": item.note or "",
            "updated_at": timezone.now().isoformat(),
        },
        status=200,
    )


@router.get(
    "/extensions/lookup",
    auth=extension_import_auth,
    response={
        200: ExtensionLookupResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
    },
    operation_id="lookupBrowserExtensionUrl",
)
def lookup_browser_extension_url_endpoint(request: Any, url: str):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "highlights:read")
    if scope_denied is not None:
        return scope_denied
    try:
        result = lookup_browser_extension_url(user=user, raw_url=url)
    except UnsafeURLError:
        return _private_json(
            {
                "error_code": "invalid_url",
                "message": "The supplied URL is not a valid public http(s) address.",
            },
            status=400,
        )
    return _private_json(result, status=200)


@router.get(
    "/extensions/highlights",
    auth=extension_import_auth,
    response={
        200: ExtensionHighlightListResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="listBrowserExtensionHighlights",
)
def list_browser_extension_highlights_endpoint(
    request: Any,
    url: str | None = None,
    library_item_id: UUID | None = None,
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "highlights:read")
    if scope_denied is not None:
        return scope_denied
    try:
        highlights = list_extension_highlights(
            user=user, url=url, library_item_id=library_item_id
        )
    except ExtensionValidationError as exc:
        return _private_json({"error_code": exc.error_code, "message": exc.message}, status=400)
    except UnsafeURLError:
        return _private_json(
            {
                "error_code": "invalid_url",
                "message": "The supplied URL is not a valid public http(s) address.",
            },
            status=400,
        )
    except AudioNotFoundError:
        return _private_json(
            {"error_code": "not_found", "message": "Library item not found."}, status=404
        )
    return _private_json({"highlights": highlights}, status=200)


@router.post(
    "/extensions/highlights",
    auth=extension_import_auth,
    response={
        200: ExtensionHighlightCreateResponseSchema,
        201: ExtensionHighlightCreateResponseSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
        413: ErrorResponseSchema,
    },
    operation_id="createBrowserExtensionHighlight",
)
def create_browser_extension_highlight_endpoint(
    request: Any,
    payload: ExtensionHighlightCreateRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "highlights:write")
    if scope_denied is not None:
        return scope_denied
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return _private_json(
            {
                "error_code": "invalid_idempotency_key",
                "message": "Idempotency-Key header is required (8-128 chars).",
            },
            status=400,
        )
    try:
        highlight, item, created = create_extension_highlight(
            user=user,
            url=payload.url,
            page_title=payload.page_title,
            library_item_id=payload.library_item_id,
            quoted_text=payload.quoted_text,
            prefix_context=payload.prefix_context,
            suffix_context=payload.suffix_context,
            note_body=payload.note_body,
            color=payload.color,
            presentation_style=payload.presentation_style,
            web_selector=payload.web_selector,
            dom_html=payload.dom_html,
            idempotency_key=idempotency_key.strip(),
        )
    except InvalidExtensionKeyError:
        return _private_json(
            {
                "error_code": "invalid_idempotency_key",
                "message": "Idempotency-Key header is required (8-128 chars).",
            },
            status=400,
        )
    except InvalidAuthorizedCaptureError:
        return _private_json(
            {
                "error_code": "content_not_ready",
                "message": "Authorized page capture did not contain readable article content.",
            },
            status=400,
        )
    except ExtensionPayloadTooLargeError:
        return _private_json(
            {
                "error_code": "payload_too_large",
                "message": "Authorized DOM payload exceeds the maximum supported size.",
            },
            status=413,
        )
    except ExtractionPolicyBlockedError:
        return _private_json(
            {
                "error_code": "domain_blocklisted",
                "message": "This URL cannot be imported under ReaderPod extraction policy.",
            },
            status=403,
        )
    except ExtensionValidationError as exc:
        return _private_json({"error_code": exc.error_code, "message": exc.message}, status=400)
    except (UnsafeURLError, AudioValidationError):
        return _private_json(
            {
                "error_code": "invalid_request",
                "message": "Invalid highlight request or URL.",
            },
            status=400,
        )
    except AudioNotFoundError:
        return _private_json(
            {"error_code": "not_found", "message": "Library item not found."}, status=404
        )

    return _private_json(
        {
            "highlight": _serialize_extension_highlight(highlight),
            "library_item_id": str(item.id),
            "article_id": str(item.article_id),
        },
        status=201 if created else 200,
    )


@router.patch(
    "/extensions/highlights/{highlight_id}",
    auth=extension_import_auth,
    response={
        200: ExtensionHighlightUpdateResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="updateBrowserExtensionHighlight",
)
def update_browser_extension_highlight_endpoint(
    request: Any,
    highlight_id: UUID,
    payload: ExtensionHighlightUpdateRequestSchema,
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "highlights:write")
    if scope_denied is not None:
        return scope_denied
    try:
        highlight = update_extension_highlight(
            user=user,
            highlight_id=highlight_id,
            note_body=payload.note_body,
            color=payload.color,
            presentation_style=payload.presentation_style,
        )
    except AudioNotFoundError:
        return _private_json(
            {"error_code": "not_found", "message": "Highlight not found."}, status=404
        )
    return _private_json(
        {"highlight": _serialize_extension_highlight(highlight)},
        status=200,
    )


@router.delete(
    "/extensions/highlights/{highlight_id}",
    auth=extension_import_auth,
    response={
        204: None,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="deleteBrowserExtensionHighlight",
)
def delete_browser_extension_highlight_endpoint(
    request: Any,
    highlight_id: UUID,
):
    user = _get_current_user(request)
    scope_denied = _require_extension_scope(request, "highlights:write")
    if scope_denied is not None:
        return scope_denied
    try:
        delete_extension_highlight(user=user, highlight_id=highlight_id)
    except AudioNotFoundError:
        return _private_json(
            {"error_code": "not_found", "message": "Highlight not found."}, status=404
        )
    return _private_no_content()


# --- DRM-Free PDF & EPUB Documents ---


@router.post(
    "/documents/uploads",
    response={
        201: DocumentUploadSessionSchema,
        400: ErrorResponseSchema,
        413: ErrorResponseSchema,
    },
    operation_id="createDocumentUpload",
)
def create_document_upload_endpoint(
    request: Any,
    payload: CreateDocumentUploadRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_idempotency_key",
                message="Idempotency-Key header is required (8-128 chars).",
            ),
        )
    try:
        session = create_document_upload(
            user=user,
            asset_kind=payload.asset_kind,
            filename=payload.filename,
            file_size_bytes=payload.file_size_bytes,
            sha256=payload.sha256,
            idempotency_key=idempotency_key.strip(),
            tags=payload.tags,
        )
    except DocumentSizeLimitError as exc:
        return Status(
            413,
            ErrorResponseSchema(error_code="file_too_large", message=str(exc)),
        )
    return Status(201, DocumentUploadSessionSchema(**session))


@router.post(
    "/documents/{document_id}/complete",
    response={202: DocumentAssetStatusSchema, 404: ErrorResponseSchema},
    operation_id="completeDocumentUpload",
)
def complete_document_upload_endpoint(request: Any, document_id: UUID):
    user = _get_current_user(request)
    doc = complete_document_upload(user=user, document_id=document_id)
    if doc is None:
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="Document not found."),
        )
    return Status(202, DocumentAssetStatusSchema(**serialize_document_status(doc)))


@router.get(
    "/documents/{document_id}",
    response={200: DocumentAssetStatusSchema, 404: ErrorResponseSchema},
    operation_id="getDocumentAsset",
)
def get_document_asset(request: Any, document_id: UUID):
    user = _get_current_user(request)
    doc = ExtendedDocument.objects.filter(id=document_id, user=user).first()
    if doc is None:
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="Document not found."),
        )
    return Status(200, DocumentAssetStatusSchema(**serialize_document_status(doc)))


def _safe_download_filename(filename: str | None, fallback: str) -> str:
    base = os.path.basename((filename or "").replace("\\", "/")).strip()
    cleaned = "".join(
        ch for ch in base if 32 <= ord(ch) < 127 and ch not in {'"', "\\", "/", ";"}
    ).strip()
    return cleaned or fallback


@router.get(
    "/documents/{document_id}/download",
    response={404: ErrorResponseSchema},
    operation_id="downloadDocumentAsset",
)
def download_document_asset(request: Any, document_id: UUID):
    user = _get_current_user(request)
    doc = ExtendedDocument.objects.filter(
        id=document_id,
        user=user,
        drm_status=ExtendedDocument.DrmStatus.DRM_FREE,
    ).first()
    if doc is None or not doc.r2_binary_key.startswith(f"private/{user.id}/"):
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="Document not found."),
        )
    raw_bytes = document_binary_store.get_bytes(doc.r2_binary_key)
    if raw_bytes is None:
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="Document binary not found."),
        )
    content_type = (
        "application/pdf"
        if doc.asset_kind == ExtendedDocument.AssetKind.PDF
        else "application/epub+zip"
    )
    safe_name = _safe_download_filename(doc.original_filename, f"{doc.id}.{doc.asset_kind}")
    response = HttpResponse(raw_bytes, content_type=content_type)
    response["Content-Disposition"] = f'attachment; filename="{safe_name}"'
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    response["X-Content-Type-Options"] = "nosniff"
    response["X-ReaderPod-Source-Type"] = doc.asset_kind
    return response


# --- Export Integrations ---


# Exact paths precede the active provider parameter. Preserve router authentication
# but never deserialize old credentials, mutate records or create delivery jobs.
@router.api_operation(["PUT", "DELETE"], "/exports/integrations/notion", include_in_schema=False)
@router.api_operation(["PUT", "DELETE"], "/exports/integrations/kindle", include_in_schema=False)
@router.post("/exports/integrations/notion/trigger", include_in_schema=False)
@router.post("/exports/integrations/kindle/trigger", include_in_schema=False)
def retired_export_integration(request: Any):
    return JsonResponse(
        {"error_code": "INTEGRATION_RETIRED", "message": "This integration has been removed."},
        status=410,
        headers={"Cache-Control": "private, no-store"},
    )


@router.get(
    "/exports/integrations",
    response={200: ExportIntegrationListSchema},
    operation_id="listExportIntegrations",
)
def list_export_integrations(request: Any):
    user = _get_current_user(request)
    integrations = ExportIntegration.objects.filter(user=user, provider__in=ACTIVE_EXPORT_PROVIDERS).order_by("provider")
    return Status(
        200,
        ExportIntegrationListSchema(
            integrations=[_serialize_integration(i) for i in integrations]
        ),
    )


@router.put(
    "/exports/integrations/{provider}",
    response={200: ExportIntegrationSchema},
    operation_id="configureExportIntegration",
)
def configure_export_integration_endpoint(
    request: Any,
    provider: ProviderLiteral,
    payload: ConfigureExportIntegrationRequestSchema,
):
    user = _get_current_user(request)
    integration = configure_export_integration(
        user=user,
        provider=provider,
        oauth_code=payload.oauth_code,
        api_token=payload.api_token,
        auto_sync_enabled=payload.auto_sync_enabled,
        config=payload.config,
    )
    return Status(200, _serialize_integration(integration))


@router.delete(
    "/exports/integrations/{provider}",
    response={204: None},
    operation_id="disconnectExportIntegration",
)
def disconnect_export_integration_endpoint(request: Any, provider: ProviderLiteral):
    user = _get_current_user(request)
    disconnect_export_integration(user=user, provider=provider)
    return Status(204, None)


@router.post(
    "/exports/integrations/{provider}/trigger",
    response={202: TriggerExportResponseSchema, 400: ErrorResponseSchema},
    operation_id="triggerExportSync",
)
def trigger_export_sync_endpoint(
    request: Any,
    provider: TriggerProviderLiteral,
    payload: TriggerExportRequestSchema | None = None,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_idempotency_key",
                message="Idempotency-Key header is required (8-128 chars).",
            ),
        )
    try:
        res = trigger_export_sync(
            user=user,
            provider=provider,
            library_item_ids=payload.library_item_ids if payload else None,
        )
    except ValueError as exc:
        return Status(
            400,
            ErrorResponseSchema(error_code="integration_not_active", message=str(exc)),
        )
    return Status(202, TriggerExportResponseSchema(**res))


# --- Pro-Gated AI Dual-Host Podcasts ---


@router.post(
    "/audio/ai-podcasts",
    response={
        202: AiPodcastEpisodeSchema,
        400: ErrorResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
        429: ErrorResponseSchema,
    },
    operation_id="generateAiDualHostPodcast",
)
def generate_ai_dual_host_podcast(
    request: Any,
    payload: GenerateAiPodcastRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_idempotency_key",
                message="Idempotency-Key header is required (8-128 chars).",
            ),
        )
    try:
        ep = create_ai_podcast_episode(
            user=user,
            article_id=payload.article_id,
            target_language=payload.target_language,
            idempotency_key=idempotency_key.strip(),
        )
    except ProEntitlementRequiredError as exc:
        return Status(403, ErrorResponseSchema(error_code="pro_required", message=str(exc)))
    except AiPodcastQuotaExceededError as exc:
        return Status(429, ErrorResponseSchema(error_code="quota_exceeded", message=str(exc)))
    except ValueError as exc:
        return Status(404, ErrorResponseSchema(error_code="not_found", message=str(exc)))

    return Status(202, AiPodcastEpisodeSchema(**serialize_ai_podcast(ep)))


@router.get(
    "/audio/ai-podcasts/{episode_id}",
    response={200: AiPodcastEpisodeSchema, 404: ErrorResponseSchema},
    operation_id="getAiDualHostPodcast",
)
def get_ai_dual_host_podcast(request: Any, episode_id: UUID):
    user = _get_current_user(request)
    ep = AiPodcastEpisode.objects.filter(id=episode_id, user=user).first()
    if ep is None:
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="AI podcast episode not found."),
        )
    return Status(200, AiPodcastEpisodeSchema(**serialize_ai_podcast(ep)))
