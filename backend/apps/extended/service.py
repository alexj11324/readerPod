import base64
import hashlib
import io
import json
import os
import posixpath
import re
import secrets
import threading
import xml.etree.ElementTree as ET
import zipfile
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from datetime import datetime, timedelta
from types import SimpleNamespace
from typing import Any
from urllib.parse import quote, urlsplit
from uuid import UUID, uuid4

from django.conf import settings
from django.db import transaction
from django.db.models import Max
from django.db.models.fields.json import KeyTransform
from django.utils import timezone

from apps.accounts.auth import active_product_profile
from apps.accounts.membership import has_pro_membership
from apps.accounts.models import UserProfile
from apps.audio.models import Highlight
from apps.audio.service import (
    AudioNotFoundError,
    create_or_upsert_highlight,
    soft_delete_highlight,
    update_highlight,
)
from apps.extended.models import (
    AI_PODCAST_DISCLOSURE_LABEL,
    AiPodcastEpisode,
    BrowserExtensionToken,
    ExportDeliveryLog,
    ExportIntegration,
    ExtendedDocument,
    ExtensionOAuthCode,
    GmailConnection,
    NewsletterAlias,
)
from apps.extraction.locators import (
    ALLOWED_BLOCK_TYPES,
    LOCATOR_ANY_RE,
    LOCATOR_BLOCK_RE,
    build_content_blocks,
)
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_MARKDOWN_V1,
    html_to_canonical_markdown,
    parse_markdown_to_canonical_document,
    sha256_text,
    verify_text_quote_selector,
)
from apps.extraction.models import ImportJob
from apps.extraction.security import (
    canonicalize_url,
    detect_source_type,
    evaluate_extraction_policy,
)
from apps.library.import_processing import (
    ARTICLE_EXTRACTION_UPDATE_FIELDS,
    _normalize_article_authors,
    article_has_stored_content,
    compute_word_count_from_blocks,
    finish_unreadable_web_import,
    has_readable_text_blocks,
    infer_language_from_blocks,
    mark_import_job_extracted,
    matching_import_items,
    reserve_import_job,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    build_r2_content_key,
    content_store,
    effective_article_metadata,
    is_failed_fetch,
)
from apps.sync.models import SyncChangeLog
from apps.sync.service import (
    append_highlight_change,
    append_library_item_change,
    lock_change_stream,
)

PDF_MAX_BYTES = 50 * 1024 * 1024
EPUB_MAX_BYTES = 100 * 1024 * 1024
DOCUMENT_PROCESSING_STALE_SECONDS = 300
EXTENSION_DOM_HTML_MAX_BYTES = 2 * 1024 * 1024  # 2,097,152 bytes UTF-8
AI_PODCAST_MONTHLY_LIMIT = 20
NEWSLETTER_DOMAIN = os.environ.get("READERPOD_NEWSLETTER_DOMAIN", "mail.readerpod.example")

OAUTH_CLIENT_ID_CHROMIUM = "readerpod-chromium"
OAUTH_CODE_TTL_SECONDS = 120
ALLOWED_EXTENSION_SCOPES = frozenset({"import:write", "highlights:read", "highlights:write"})
DEFAULT_EXTENSION_OAUTH_SCOPES = ("import:write", "highlights:read", "highlights:write")
_PKCE_CHALLENGE_RE = re.compile(r"^[A-Za-z0-9_-]{43,128}$")
_PKCE_VERIFIER_RE = re.compile(r"^[A-Za-z0-9._~-]{43,128}$")


class ExtensionValidationError(ValueError):
    """Raised when an extension OAuth, import, or highlight request fails validation."""

    def __init__(self, error_code: str, message: str) -> None:
        super().__init__(message)
        self.error_code = error_code
        self.message = message


class ExtensionPayloadTooLargeError(ValueError):
    """Raised when an extension DOM capture exceeds the 2 MB UTF-8 ceiling."""


class ExtractionPolicyBlockedError(PermissionError):
    """Raised when a submitted URL matches the explicit domain extraction blocklist."""


class InvalidAuthorizedCaptureError(ValueError):
    """An authorized web capture cannot create a save without readable text."""


class InvalidExtensionKeyError(ValueError):
    """A prior import owns this key, even if its save has since been removed."""


class DocumentSizeLimitError(ValueError):
    """Raised when a PDF or EPUB exceeds the allowed upload size ceiling."""


class DrmRejectedError(ValueError):
    """Raised when a DRM-encrypted PDF or EPUB is rejected."""


class DocumentBinaryStore:
    """Zone C binary R2 store for PDFs, EPUBs, and AI podcasts with in-memory test fallback."""

    def __init__(self) -> None:
        self._memory: dict[str, bytes] = {}
        self._client_lock = threading.Lock()
        self._cached_client: Any = None
        self._cached_client_key: tuple[str, str, str] | None = None

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    def _client(self) -> Any:
        key = (
            str(settings.CLOUDFLARE_R2_ENDPOINT or ""),
            str(settings.CLOUDFLARE_R2_ACCESS_KEY_ID or ""),
            str(settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY or ""),
        )
        if self._cached_client is not None and self._cached_client_key == key:
            return self._cached_client
        with self._client_lock:
            if self._cached_client is not None and self._cached_client_key == key:
                return self._cached_client
            import boto3
            from botocore.config import Config

            self._cached_client = boto3.client(
                "s3",
                endpoint_url=key[0],
                aws_access_key_id=key[1],
                aws_secret_access_key=key[2],
                region_name="auto",
                config=Config(
                    connect_timeout=5,
                    read_timeout=60,
                    max_pool_connections=16,
                ),
            )
            self._cached_client_key = key
            return self._cached_client

    def put_bytes(
        self, key: str, data: bytes, content_type: str = "application/octet-stream"
    ) -> None:
        if self._r2_enabled():
            self._client().put_object(
                Bucket=settings.CLOUDFLARE_R2_BUCKET,
                Key=key,
                Body=data,
                ContentType=content_type,
            )
            return
        self._memory[key] = data

    def copy_object(
        self,
        src_key: str,
        dst_key: str,
        *,
        content_type: str = "application/octet-stream",
        fallback_data: bytes | None = None,
    ) -> None:
        """Promote a validated upload via server-side S3 copy_object with safe fallback."""
        if self._r2_enabled():
            from botocore.exceptions import ClientError

            client = self._client()
            copy_fn = getattr(client, "copy_object", None)
            if callable(copy_fn):
                try:
                    copy_fn(
                        Bucket=settings.CLOUDFLARE_R2_BUCKET,
                        CopySource={
                            "Bucket": settings.CLOUDFLARE_R2_BUCKET,
                            "Key": src_key,
                        },
                        Key=dst_key,
                        ContentType=content_type,
                        MetadataDirective="REPLACE",
                    )
                    return
                except NotImplementedError:
                    pass
                except ClientError as exc:
                    code = str(exc.response.get("Error", {}).get("Code", ""))
                    if code not in {"NoSuchKey", "404", "NotFound"} or fallback_data is None:
                        raise
            data = fallback_data if fallback_data is not None else self.get_bytes(src_key)
            if data is None:
                raise FileNotFoundError(f"Source object missing for copy: {src_key}")
            self.put_bytes(dst_key, data, content_type=content_type)
            return
        if src_key in self._memory:
            self._memory[dst_key] = self._memory[src_key]
            return
        if fallback_data is not None:
            self._memory[dst_key] = fallback_data
            return
        raise FileNotFoundError(f"Source object missing in local store: {src_key}")

    def get_bytes(self, key: str) -> bytes | None:
        if self._r2_enabled():
            from botocore.exceptions import ClientError

            try:
                resp = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                return resp["Body"].read()
            except ClientError:
                return None
        return self._memory.get(key)

    def delete_object(self, key: str) -> None:
        if self._r2_enabled():
            self._client().delete_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
            return
        self._memory.pop(key, None)

    def build_signed_url(self, key: str, method: str = "get_object", expires_in: int = 900) -> str:
        if self._r2_enabled():
            return self._client().generate_presigned_url(
                method,
                Params={"Bucket": settings.CLOUDFLARE_R2_BUCKET, "Key": key},
                ExpiresIn=expires_in,
            )
        op = "put" if method == "put_object" else "get"
        return f"https://r2.readerpod.example/{quote(key)}?op={op}&expires_in={expires_in}"

    def list_local_prefix(self, prefix: str) -> list[str]:
        if self._r2_enabled():
            return []
        return sorted(k for k in self._memory if k.startswith(prefix))

    def delete_local_prefix(self, prefix: str) -> int:
        if self._r2_enabled():
            return 0
        keys = [k for k in self._memory if k.startswith(prefix)]
        for key in keys:
            self._memory.pop(key, None)
        return len(keys)

    def clear_memory(self) -> None:
        self._memory.clear()


document_binary_store = DocumentBinaryStore()


def _normalize_text(text: str) -> str:
    return re.sub(r"\s+", " ", text.strip())


def _normalize_tags(tags: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for raw in tags:
        clean = str(raw).strip().lower()
        if clean and clean not in seen:
            seen.add(clean)
            out.append(clean)
    return out


# ---------------------------------------------------------------------------
# 1. Newsletter Alias & Inbound Cloudflare Email Routing Webhook
# ---------------------------------------------------------------------------

_FORWARDING_LOCAL_PART_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{2,63}$")


class ForwardingInboxAccessError(PermissionError):
    """Raised when a forwarded newsletter inbox read is denied before touching private bodies."""

    def __init__(self, *, code: str, message: str, status_code: int = 403) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.status_code = status_code


def get_newsletter_domain() -> str:
    configured = getattr(settings, "READERPOD_NEWSLETTER_DOMAIN", None)
    if configured is None:
        configured = os.environ.get("READERPOD_NEWSLETTER_DOMAIN", NEWSLETTER_DOMAIN)
    return str(configured).strip().lower() or "mail.readerpod.example"


def normalize_newsletter_alias_query(raw: str) -> tuple[str, str | None] | None:
    """Parse a caller-supplied alias local_part or full email address without guessing or prefix-stripping."""
    cleaned = raw.strip()
    if not cleaned or len(cleaned) > 254:
        return None
    if cleaned.startswith("<") and cleaned.endswith(">"):
        cleaned = cleaned[1:-1].strip()
    lowered = cleaned.lower()
    domain: str | None = None
    if "@" in lowered:
        local_raw, domain_raw = lowered.split("@", 1)
        if (
            "@" in domain_raw
            or not domain_raw
            or "/" in domain_raw
            or "\\" in domain_raw
            or any(ch.isspace() for ch in domain_raw)
        ):
            return None
        domain = domain_raw.strip()
    else:
        local_raw = lowered
    local_part = local_raw.split("+", 1)[0].strip()
    if not _FORWARDING_LOCAL_PART_RE.match(local_part):
        return None
    return local_part, domain


def _generate_local_part() -> str:
    return f"rp-{secrets.token_hex(5)}"


def get_or_provision_newsletter_alias(user: UserProfile) -> NewsletterAlias:
    active = (
        NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE)
        .order_by("-created_at")
        .first()
    )
    if active is not None:
        return active
    disabled = (
        NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.DISABLED)
        .order_by("-created_at")
        .first()
    )
    if disabled is not None:
        return disabled
    return NewsletterAlias.objects.create(
        user=user,
        local_part=_generate_local_part(),
        domain=get_newsletter_domain(),
        status=NewsletterAlias.Status.ACTIVE,
    )


def disable_newsletter_alias(user: UserProfile) -> NewsletterAlias | None:
    now = timezone.now()
    with transaction.atomic():
        active = (
            NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE)
            .order_by("-created_at")
            .first()
        )
        if active is None:
            return (
                NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.DISABLED)
                .order_by("-created_at")
                .first()
            )
        NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE).update(
            status=NewsletterAlias.Status.DISABLED,
            rotated_at=now,
        )
        active.refresh_from_db()
        return active


def rotate_newsletter_alias(user: UserProfile) -> NewsletterAlias:
    now = timezone.now()
    with transaction.atomic():
        previous = (
            NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE)
            .order_by("-created_at")
            .first()
        )
        inherited_blocked = list(previous.blocked_senders) if previous else []
        inherited_forward = previous.forward_confirmations if previous else True
        NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE).update(
            status=NewsletterAlias.Status.ROTATED,
            rotated_at=now,
        )
        return NewsletterAlias.objects.create(
            user=user,
            local_part=_generate_local_part(),
            domain=get_newsletter_domain(),
            status=NewsletterAlias.Status.ACTIVE,
            blocked_senders=inherited_blocked,
            forward_confirmations=inherited_forward,
        )


def resolve_owned_forwarding_alias(
    *,
    user: UserProfile,
    requested_alias: str | None = None,
) -> NewsletterAlias:
    """Resolve the signed-in owner's active NewsletterAlias strictly without provisioning or body reads."""
    if requested_alias is not None and requested_alias.strip():
        parsed = normalize_newsletter_alias_query(requested_alias)
        if parsed is None:
            raise ForwardingInboxAccessError(
                code="INVALID_FORWARDING_TOKEN",
                message="A valid ReaderPod forwarding token is required.",
                status_code=400,
            )
        local_part, requested_domain = parsed
        alias = (
            NewsletterAlias.objects.filter(user=user, local_part=local_part)
            .order_by("-created_at")
            .first()
        )
        if alias is None:
            # Uniform denial for both different-account and unowned legacy aliases;
            # never assign historical aliases/mail to the requesting account.
            raise ForwardingInboxAccessError(
                code="FORWARDING_ALIAS_FORBIDDEN",
                message="This forwarding inbox is not available for the signed-in account.",
                status_code=403,
            )
        if requested_domain is not None and requested_domain != alias.domain.strip().lower():
            raise ForwardingInboxAccessError(
                code="FORWARDING_ALIAS_FORBIDDEN",
                message="This forwarding inbox is not available for the signed-in account.",
                status_code=403,
            )
        if alias.status == NewsletterAlias.Status.DISABLED:
            raise ForwardingInboxAccessError(
                code="FORWARDING_ALIAS_DISABLED",
                message="This forwarding address is disabled.",
                status_code=403,
            )
        if alias.status != NewsletterAlias.Status.ACTIVE:
            raise ForwardingInboxAccessError(
                code="FORWARDING_ALIAS_INACTIVE",
                message="This forwarding address is no longer active.",
                status_code=403,
            )
        return alias

    active = (
        NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.ACTIVE)
        .order_by("-created_at")
        .first()
    )
    if active is not None:
        return active

    if NewsletterAlias.objects.filter(user=user, status=NewsletterAlias.Status.DISABLED).exists():
        raise ForwardingInboxAccessError(
            code="FORWARDING_ALIAS_DISABLED",
            message="This forwarding address is disabled.",
            status_code=403,
        )

    raise ForwardingInboxAccessError(
        code="FORWARDING_ALIAS_INACTIVE",
        message="No active forwarding address is configured for this account.",
        status_code=403,
    )


def update_blocked_newsletter_senders(
    *, user: UserProfile, action: str, sender: str
) -> NewsletterAlias:
    alias = get_or_provision_newsletter_alias(user)
    normalized = sender.strip().lower()
    current = [str(s).strip().lower() for s in (alias.blocked_senders or [])]
    if action == "block":
        if normalized and normalized not in current:
            current.append(normalized)
    elif action == "unblock":
        current = [s for s in current if s != normalized]
    alias.blocked_senders = current
    alias.save(update_fields=["blocked_senders"])
    return alias


def _is_sender_blocked(sender_email: str, blocked_senders: list[str]) -> bool:
    sender_lower = sender_email.strip().lower()
    domain = sender_lower.split("@", 1)[1] if "@" in sender_lower else ""
    for entry in blocked_senders:
        rule = entry.strip().lower()
        if not rule:
            continue
        if rule == sender_lower or (domain and (rule == domain or rule == f"@{domain}")):
            return True
    return False


def _extract_newsletter_blocks(html_body: str | None, text_body: str | None) -> list[dict[str, Any]]:
    from apps.extraction.markdown_content import (
        html_to_canonical_markdown,
        parse_markdown_to_canonical_document,
    )

    if html_body:
        doc = html_to_canonical_markdown(html_body)
        if doc["blocks"]:
            return list(doc["blocks"])
    if text_body:
        doc = parse_markdown_to_canonical_document(text_body)
        if doc["blocks"]:
            return list(doc["blocks"])
    return []


def _coerce_received_at(raw: Any) -> datetime:
    if isinstance(raw, datetime):
        return timezone.make_aware(raw) if timezone.is_naive(raw) else raw
    if isinstance(raw, str) and raw.strip():
        try:
            parsed = datetime.fromisoformat(raw.strip().replace("Z", "+00:00"))
            return timezone.make_aware(parsed) if timezone.is_naive(parsed) else parsed
        except ValueError:
            pass
    return timezone.now()


def ingest_inbound_newsletter(payload: dict[str, Any]) -> dict[str, Any]:
    """Parse Cloudflare Email Routing inbound webhook into a Zone C private newsletter item."""
    from apps.library.storage import article_content_repo

    parsed_recipient = normalize_newsletter_alias_query(str(payload.get("recipient_local_part") or ""))
    if parsed_recipient is None:
        return {"status": "rejected_blocked_sender", "job_id": None}
    local_part, _ = parsed_recipient

    sender_email = str(payload["sender_email"]).strip().lower()
    message_id = str(payload["message_id"]).strip()
    subject = str(payload.get("subject") or "Untitled Newsletter").strip()

    alias = (
        NewsletterAlias.objects.select_related("user")
        .filter(local_part=local_part, status=NewsletterAlias.Status.ACTIVE)
        .first()
    )
    if alias is None:
        return {"status": "rejected_blocked_sender", "job_id": None}

    if not payload.get("spf_pass") and not payload.get("dkim_pass"):
        return {"status": "rejected_blocked_sender", "job_id": None}

    if _is_sender_blocked(sender_email, list(alias.blocked_senders or [])):
        return {"status": "rejected_blocked_sender", "job_id": None}

    user = alias.user
    url_hash = hashlib.sha256(f"newsletter:{user.id}:{message_id}".encode()).hexdigest()
    existing = CanonicalArticle.objects.filter(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=user,
        url_hash=url_hash,
    ).first()
    if existing is not None:
        return {"status": "ignored_duplicate", "job_id": None}

    supplied_markdown = payload.get("markdown_body")
    supplied_sidecar = payload.get("sidecar")
    supplied_blocks = payload.get("blocks")
    fallback_blocks: list[dict[str, Any]] | None = None
    if isinstance(supplied_markdown, str) and supplied_markdown.strip():
        write_kwargs: dict[str, Any] = {
            "markdown_body": supplied_markdown,
            "sidecar": supplied_sidecar if isinstance(supplied_sidecar, dict) else None,
        }
    elif isinstance(supplied_blocks, list) and supplied_blocks:
        write_kwargs = {"blocks": supplied_blocks}
    else:
        fallback_blocks = _extract_newsletter_blocks(
            payload.get("html_body"), payload.get("text_body")
        )
        write_kwargs = {"blocks": fallback_blocks}

    sender_domain = sender_email.split("@", 1)[1] if "@" in sender_email else "newsletter.local"
    author_name = str(payload.get("sender_name") or sender_email).strip() or sender_email
    received_dt = _coerce_received_at(payload.get("received_at"))
    list_id_raw = payload.get("list_id")
    list_id = str(list_id_raw).strip() if isinstance(list_id_raw, str) and list_id_raw.strip() else None

    with transaction.atomic():
        article = CanonicalArticle.objects.create(
            source_type="newsletter",
            canonical_url=f"newsletter://{sender_domain}/{quote(message_id)}",
            url_hash=url_hash,
            external_media_id=message_id[:128] or None,
            visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
            owner_user=user,
            source_domain=sender_domain,
            title=subject,
            authors=[author_name],
            published_at=received_dt,
            detected_language="en",
            access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
            word_count=0,
        )
        written = article_content_repo.write_article_content(
            article,
            detected_language="en",
            save_article=False,
            **write_kwargs,
        )
        canonical_blocks = list(written.get("blocks") or fallback_blocks or [])
        plain_parts = [
            str(b.get("plain_text") or "").strip()
            for b in canonical_blocks
            if b.get("block_type") != "image" and str(b.get("plain_text") or "").strip()
        ]
        word_count = sum(len(part.split()) for part in plain_parts)
        snippet_raw = payload.get("snippet")
        snippet = (
            str(snippet_raw).strip()[:240]
            if isinstance(snippet_raw, str) and snippet_raw.strip()
            else _normalize_text(" ".join(plain_parts))[:240]
        )
        hero_raw = payload.get("hero_image_url")
        hero_image_url = (
            str(hero_raw).strip() if isinstance(hero_raw, str) and hero_raw.strip() else None
        )
        if not hero_image_url:
            for block in canonical_blocks:
                if block.get("block_type") == "image" and block.get("media_ref"):
                    hero_image_url = str(block["media_ref"])
                    break

        newsletter_metadata = {
            "alias_id": str(alias.id),
            "alias_local_part": alias.local_part,
            "sender_email": sender_email,
            "sender_name": author_name,
            "list_id": list_id,
            "thread_id": message_id,
            "snippet": snippet,
            "hero_image_url": hero_image_url,
            "received_at": received_dt.isoformat(),
            "source": "forwarding",
        }
        v1_payload = dict(article.content_json or written.get("v1_payload") or {})
        v1_payload["newsletter_metadata"] = newsletter_metadata
        article.content_json = v1_payload
        article.word_count = word_count
        if article.r2_content_key:
            content_store.put_json(article.r2_content_key, v1_payload)
        article.save(
            update_fields=[
                "r2_content_key",
                "content_json",
                "content_format",
                "r2_markdown_key",
                "r2_sidecar_key",
                "content_sha256",
                "word_count",
                "updated_at",
            ]
        )
        LibraryItem.objects.create(
            user=user,
            article=article,
            state=LibraryItem.State.INBOX,
            saved_via="newsletter_forwarding",
            import_status=LibraryItem.ImportStatus.READY,
        )

    return {"status": "queued", "job_id": article.id}


def _detached_article_read_proxy(article: CanonicalArticle) -> SimpleNamespace:
    """Detached scalar copy for worker-thread R2 reads (never triggers lazy DB access)."""
    return SimpleNamespace(
        id=article.id,
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        access_state=article.access_state,
        fallback_reason=article.fallback_reason,
        content_format=article.content_format,
        content_version=article.content_version,
        detected_language=article.detected_language,
        r2_markdown_key=article.r2_markdown_key,
        r2_sidecar_key=article.r2_sidecar_key,
        r2_content_key=article.r2_content_key,
        content_sha256=article.content_sha256,
        content_json=None,
    )


def list_owned_forwarded_newsletters(
    *,
    user: UserProfile,
    requested_alias: str | None = None,
    limit: int = 25,
) -> dict[str, Any]:
    """Return ONLY the signed-in owner's forwarded newsletters after active alias authorization."""
    from apps.library.storage import article_content_repo

    # Authorize ownership & active lifecycle BEFORE touching any private articles or R2 bodies.
    alias = resolve_owned_forwarding_alias(user=user, requested_alias=requested_alias)

    safe_limit = min(max(int(limit), 1), 50)
    library_items = list(
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .annotate(_newsletter_metadata=KeyTransform("newsletter_metadata", "article__content_json"))
        .filter(
            user=user,
            saved_via="newsletter_forwarding",
            article__visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
            article__owner_user=user,
            article__source_type="newsletter",
        )
        .order_by("-article__published_at", "-saved_at")[:safe_limit]
    )

    if len(library_items) > 1:
        proxies = [_detached_article_read_proxy(li.article) for li in library_items]
        with ThreadPoolExecutor(max_workers=min(8, len(proxies))) as pool:
            docs: list[dict[str, Any] | None] = list(
                pool.map(
                    lambda proxy: article_content_repo.read_article_content(
                        proxy, requesting_user_id=user.id
                    ),
                    proxies,
                )
            )
        # Main-thread fallback only for legacy PG-JSON-only rows missing R2 objects.
        for idx, doc in enumerate(docs):
            if doc is None:
                docs[idx] = article_content_repo.read_article_content(
                    library_items[idx].article, requesting_user_id=user.id
                )
    else:
        docs = [
            article_content_repo.read_article_content(li.article, requesting_user_id=user.id)
            for li in library_items
        ]

    items: list[dict[str, Any]] = []
    for lib_item, doc in zip(library_items, docs, strict=True):
        article = lib_item.article
        blocks = list((doc or {}).get("blocks") or [])
        raw_meta = getattr(lib_item, "_newsletter_metadata", None)
        if isinstance(raw_meta, str):
            try:
                raw_meta = json.loads(raw_meta)
            except ValueError:
                raw_meta = None
        meta: dict[str, Any] = raw_meta if isinstance(raw_meta, dict) else {}

        plain_text = "\n\n".join(
            str(b.get("plain_text") or "").strip()
            for b in blocks
            if b.get("block_type") != "image" and str(b.get("plain_text") or "").strip()
        )
        snippet = str(meta.get("snippet") or "").strip() or _normalize_text(plain_text)[:240]
        hero_image_url = meta.get("hero_image_url")
        if not hero_image_url:
            for block in blocks:
                if block.get("block_type") == "image" and block.get("media_ref"):
                    hero_image_url = str(block["media_ref"])
                    break

        fallback_author = (
            article.authors[0]
            if isinstance(article.authors, list) and article.authors
            else ""
        )
        sender_name = str(
            meta.get("sender_name") or fallback_author or article.source_domain or "Newsletter"
        )
        sender_email = str(meta.get("sender_email") or "")
        received_dt = article.published_at or lib_item.saved_at
        received_at = str(meta.get("received_at") or received_dt.isoformat())
        word_count = int(article.word_count or len(plain_text.split()))
        estimated_read_minutes = max(1, (word_count + 219) // 220) if word_count > 0 else 1

        items.append(
            {
                "id": str(article.id),
                "thread_id": meta.get("thread_id") or article.external_media_id,
                "title": article.title,
                "sender_name": sender_name,
                "sender_email": sender_email,
                "list_id": meta.get("list_id"),
                "received_at": received_at,
                "snippet": snippet,
                "html_content": None,
                "plain_text": plain_text,
                "blocks": blocks,
                "markdown_body": (doc or {}).get("markdown_body"),
                "content_format": (doc or {}).get("content_format"),
                "content_sha256": (doc or {}).get("content_sha256"),
                "sidecar": (doc or {}).get("sidecar"),
                "hero_image_url": hero_image_url,
                "word_count": word_count,
                "estimated_read_minutes": estimated_read_minutes,
                "source": "forwarding",
                "url": article.canonical_url,
            }
        )

    return {
        "ok": True,
        "token": alias.local_part,
        "forwarding_address": alias.address,
        "count": len(items),
        "items": items,
    }



# ---------------------------------------------------------------------------
# 2. Gmail OAuth & Desktop Browser Extension Import-Only Tokens
# ---------------------------------------------------------------------------


def get_gmail_status(user: UserProfile) -> dict[str, Any]:
    conn = GmailConnection.objects.filter(user=user).first()
    if conn is None:
        return {
            "gmail_address": None,
            "status": "disconnected",
            "selected_senders": [],
            "selected_labels": [],
            "last_synced_at": None,
            "last_error_code": None,
        }
    return {
        "gmail_address": conn.gmail_address or None,
        "status": conn.status,
        "selected_senders": list(conn.selected_senders or []),
        "selected_labels": list(conn.selected_labels or []),
        "last_synced_at": conn.last_synced_at,
        "last_error_code": conn.last_error_code,
    }


def connect_gmail_oauth(
    *,
    user: UserProfile,
    authorization_code: str,
    selected_senders: list[str],
    selected_labels: list[str],
) -> dict[str, Any]:
    encrypted = hashlib.sha256(authorization_code.encode("utf-8")).digest()
    conn, _ = GmailConnection.objects.update_or_create(
        user=user,
        defaults={
            "gmail_address": user.email or f"{user.clerk_user_id}@gmail.com",
            "encrypted_refresh_token": encrypted,
            "selected_senders": [s.strip().lower() for s in selected_senders if s.strip()],
            "selected_labels": [lb.strip() for lb in selected_labels if lb.strip()],
            "status": GmailConnection.Status.ACTIVE,
            "last_error_code": None,
            "last_synced_at": timezone.now(),
        },
    )
    return {
        "gmail_address": conn.gmail_address or None,
        "status": conn.status,
        "selected_senders": list(conn.selected_senders or []),
        "selected_labels": list(conn.selected_labels or []),
        "last_synced_at": conn.last_synced_at,
        "last_error_code": conn.last_error_code,
    }


def disconnect_gmail_oauth(user: UserProfile) -> None:
    conn = GmailConnection.objects.filter(user=user).first()
    if conn is not None:
        conn.encrypted_refresh_token = None
        conn.status = GmailConnection.Status.REVOKED
        conn.save(update_fields=["encrypted_refresh_token", "status"])


def issue_browser_extension_token(
    *,
    user: UserProfile,
    browser: str,
    label: str,
    scopes: list[str] | None = None,
) -> tuple[BrowserExtensionToken, str]:
    plaintext = f"rp_ext_{secrets.token_urlsafe(32)}"
    token_hash = hashlib.sha256(plaintext.encode("utf-8")).hexdigest()
    granted_scopes = list(scopes) if scopes is not None else ["import:write"]
    token_obj = BrowserExtensionToken.objects.create(
        user=user,
        browser=browser,
        label=label.strip() or DEFAULT_EXTENSION_LABEL,
        token_hash=token_hash,
        scopes=granted_scopes,
    )
    return token_obj, plaintext


def authenticate_browser_extension_token_with_record(
    raw_token: str,
) -> tuple[UserProfile, BrowserExtensionToken] | None:
    cleaned = raw_token.strip()
    if not cleaned:
        return None
    token_hash = hashlib.sha256(cleaned.encode("utf-8")).hexdigest()
    token_obj = (
        BrowserExtensionToken.objects.select_related("user")
        .filter(token_hash=token_hash, revoked_at__isnull=True)
        .first()
    )
    if token_obj is None:
        return None
    owner = active_product_profile(token_obj.user.clerk_user_id)
    if owner is None:
        return None
    token_obj.last_used_at = timezone.now()
    token_obj.save(update_fields=["last_used_at"])
    return owner, token_obj


def authenticate_browser_extension_token(raw_token: str) -> UserProfile | None:
    resolved = authenticate_browser_extension_token_with_record(raw_token)
    return resolved[0] if resolved is not None else None


def revoke_browser_extension_token_record(token_obj: BrowserExtensionToken) -> None:
    BrowserExtensionToken.objects.filter(id=token_obj.id, revoked_at__isnull=True).update(
        revoked_at=timezone.now()
    )


DEFAULT_EXTENSION_LABEL = "ReaderPod Browser Extension"
PROD_OAUTH_CALLBACK_ORIGINS = frozenset(
    {"https://app.getreaderpod.app", "https://getreaderpod.app"}
)
STAGING_OAUTH_CALLBACK_ORIGIN = "https://readerpod-web-staging.orvilo-preview.workers.dev"


def _effective_readerpod_environment() -> str:
    raw = getattr(settings, "READERPOD_ENVIRONMENT", "")
    if raw is not None and str(raw).strip():
        return str(raw).strip().lower()
    return os.environ.get("READERPOD_ENVIRONMENT", "").strip().lower()


def _effective_extra_callback_origins() -> str:
    raw = getattr(settings, "READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS", "")
    if raw is not None and str(raw).strip():
        return str(raw).strip()
    return os.environ.get("READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS", "").strip()


def _parse_exact_https_origin(raw: str) -> str | None:
    cleaned = (raw or "").strip().rstrip("/")
    if not cleaned or "*" in cleaned:
        return None
    try:
        parsed = urlsplit(cleaned)
        port = parsed.port
    except ValueError:
        return None
    if parsed.scheme.lower() != "https":
        return None
    if (
        parsed.path not in {"", "/"}
        or parsed.query
        or parsed.fragment
        or parsed.username
        or parsed.password
    ):
        return None
    host = (parsed.hostname or "").lower()
    if not host or "*" in host:
        return None
    if port is None or port == 443:
        return f"https://{host}"
    return f"https://{host}:{port}"


def is_allowed_oauth_redirect_uri(redirect_uri: str) -> bool:
    """Validate OAuth redirect_uri with strict environment isolation (zero wildcards, zero cross-env leakage)."""
    cleaned = (redirect_uri or "").strip()
    if not cleaned or len(cleaned) > 512 or "*" in cleaned:
        return False
    try:
        parsed = urlsplit(cleaned)
        port = parsed.port
    except ValueError:
        return False
    if parsed.query or parsed.fragment or parsed.username or parsed.password:
        return False
    if parsed.path != "/oauth/callback":
        return False
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if not host:
        return False

    env_name = _effective_readerpod_environment()

    if env_name == "staging":
        if scheme == "https":
            allowed = {STAGING_OAUTH_CALLBACK_ORIGIN}
            extra_raw = _effective_extra_callback_origins()
            if extra_raw:
                for token in extra_raw.split(","):
                    origin = _parse_exact_https_origin(token)
                    if origin and origin not in PROD_OAUTH_CALLBACK_ORIGINS:
                        allowed.add(origin)
            candidate = f"https://{host}" if port in {None, 443} else f"https://{host}:{port}"
            return candidate in allowed
        if settings.DEBUG and scheme == "http" and host in {"localhost", "127.0.0.1"}:
            return True
        return False

    if env_name == "production" or (not env_name and not settings.DEBUG):
        if scheme == "https" and port in {None, 443}:
            return f"https://{host}" in PROD_OAUTH_CALLBACK_ORIGINS
        return False

    # Local dev/test (settings.DEBUG=True and env_name not in {"staging", "production"})
    if scheme == "https" and port in {None, 443}:
        return f"https://{host}" in PROD_OAUTH_CALLBACK_ORIGINS
    if settings.DEBUG and scheme == "http" and host in {"localhost", "127.0.0.1"}:
        return True
    return False


def normalize_extension_scopes(scopes: list[str] | None) -> list[str]:
    if not scopes:
        raise ExtensionValidationError("invalid_scope", "At least one valid scope is required.")
    seen: set[str] = set()
    normalized: list[str] = []
    for raw in scopes:
        clean = str(raw).strip()
        if clean not in ALLOWED_EXTENSION_SCOPES:
            raise ExtensionValidationError("invalid_scope", f"Unsupported scope: {clean}")
        if clean not in seen:
            seen.add(clean)
            normalized.append(clean)
    return normalized


def create_extension_oauth_code(
    *,
    user: UserProfile,
    client_id: str,
    redirect_uri: str,
    code_challenge: str,
    code_challenge_method: str,
    scopes: list[str],
    browser: str = BrowserExtensionToken.Browser.CHROME,
    label: str = DEFAULT_EXTENSION_LABEL,
) -> tuple[ExtensionOAuthCode, str, list[str]]:
    if (client_id or "").strip() != OAUTH_CLIENT_ID_CHROMIUM:
        raise ExtensionValidationError("invalid_client", "Unsupported OAuth client_id.")
    cleaned_redirect = (redirect_uri or "").strip()
    if not is_allowed_oauth_redirect_uri(cleaned_redirect):
        raise ExtensionValidationError("invalid_redirect_uri", "redirect_uri is not allowlisted.")
    if (code_challenge_method or "").strip() != "S256":
        raise ExtensionValidationError("invalid_request", "code_challenge_method must be 'S256'.")
    cleaned_challenge = (code_challenge or "").strip()
    if not _PKCE_CHALLENGE_RE.match(cleaned_challenge):
        raise ExtensionValidationError(
            "invalid_request",
            "code_challenge must be a 43-128 character base64url S256 digest.",
        )
    normalized_scopes = normalize_extension_scopes(scopes)
    plaintext_code = f"rp_code_{secrets.token_urlsafe(32)}"
    code_hash = hashlib.sha256(plaintext_code.encode("utf-8")).hexdigest()
    now = timezone.now()
    record = ExtensionOAuthCode.objects.create(
        user=user,
        code_hash=code_hash,
        client_id=OAUTH_CLIENT_ID_CHROMIUM,
        browser=browser or BrowserExtensionToken.Browser.CHROME,
        label=(label or DEFAULT_EXTENSION_LABEL).strip()[:128] or DEFAULT_EXTENSION_LABEL,
        scopes=normalized_scopes,
        code_challenge=cleaned_challenge,
        code_challenge_method="S256",
        redirect_uri=cleaned_redirect,
        expires_at=now + timedelta(seconds=OAUTH_CODE_TTL_SECONDS),
    )
    return record, plaintext_code, normalized_scopes


def exchange_extension_oauth_code(
    *,
    grant_type: str,
    client_id: str,
    code: str,
    code_verifier: str,
    redirect_uri: str,
) -> tuple[UserProfile, BrowserExtensionToken, str]:
    invalid_err = ExtensionValidationError("invalid_grant", "Invalid or expired authorization grant.")
    if (grant_type or "").strip() != "authorization_code":
        raise invalid_err
    cleaned_code = (code or "").strip()
    cleaned_verifier = (code_verifier or "").strip()
    cleaned_client = (client_id or "").strip()
    cleaned_redirect = (redirect_uri or "").strip()
    if not cleaned_code or not _PKCE_VERIFIER_RE.match(cleaned_verifier):
        raise invalid_err

    code_hash = hashlib.sha256(cleaned_code.encode("utf-8")).hexdigest()
    computed_challenge = (
        base64.urlsafe_b64encode(hashlib.sha256(cleaned_verifier.encode("ascii")).digest())
        .rstrip(b"=")
        .decode("ascii")
    )
    now = timezone.now()

    with transaction.atomic():
        record = (
            ExtensionOAuthCode.objects.select_for_update()
            .select_related("user")
            .filter(code_hash=code_hash)
            .first()
        )
        if record is None:
            raise invalid_err
        if record.consumed_at is not None or record.expires_at <= now:
            raise invalid_err
        if record.code_challenge_method != "S256":
            raise invalid_err
        if not secrets.compare_digest(record.client_id, cleaned_client):
            raise invalid_err
        if not secrets.compare_digest(record.redirect_uri, cleaned_redirect):
            raise invalid_err
        if not secrets.compare_digest(computed_challenge, record.code_challenge):
            raise invalid_err

        owner = active_product_profile(record.user.clerk_user_id)
        if owner is None:
            raise invalid_err

        record.consumed_at = now
        record.save(update_fields=["consumed_at"])

        granted_scopes = list(record.scopes or DEFAULT_EXTENSION_OAUTH_SCOPES)
        token_obj, plaintext_token = issue_browser_extension_token(
            user=owner,
            browser=record.browser,
            label=record.label or DEFAULT_EXTENSION_LABEL,
            scopes=granted_scopes,
        )
        return owner, token_obj, plaintext_token


def _find_user_library_item_for_url_hash(user: UserProfile, url_hash: str) -> LibraryItem | None:
    """Return user's LibraryItem for a canonical url_hash, preferring private Zone C copies."""
    candidates = list(
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(user=user, article__url_hash=url_hash)
    )
    for item in candidates:
        if (
            item.article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
            and item.article.owner_user_id == user.id
        ):
            return item
    for item in candidates:
        if item.article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC:
            return item
    return None


def _next_queue_order(user: UserProfile) -> float:
    max_order = (
        LibraryItem.objects.filter(user=user, state=LibraryItem.State.QUEUE)
        .aggregate(max_order=Max("queue_order"))
        .get("max_order")
    )
    return float(max_order if max_order is not None else 0.0) + 1000.0


def _merge_resaved_library_item(
    item: LibraryItem,
    *,
    tags: list[str],
    note: str,
    state: str | None,
    explicit_state: bool,
) -> bool:
    update_fields: list[str] = []
    normalized_tags = _normalize_tags(tags)
    if normalized_tags:
        merged_tags = _normalize_tags(list(item.tags or []) + normalized_tags)
        if merged_tags != list(item.tags or []):
            item.tags = merged_tags
            update_fields.append("tags")
    if note and note != (item.note or ""):
        item.note = note
        update_fields.append("note")
    if explicit_state and state in {LibraryItem.State.QUEUE, LibraryItem.State.ARCHIVE}:
        if item.state != state:
            item.state = state
            item.archived_at = timezone.now() if state == LibraryItem.State.ARCHIVE else None
            update_fields.extend(["state", "archived_at"])
    if update_fields:
        item.save(update_fields=list(dict.fromkeys(update_fields)))
        return True
    return False


def _prepare_preextracted_authorized_dom(
    pre_extracted: Any,
) -> tuple[dict[str, Any] | None, list[dict[str, Any]] | None, list[dict[str, Any]]]:
    """Parse Edge pre-extracted content outside the DB lock for private authorized_dom saves."""
    if is_failed_fetch(
        getattr(pre_extracted, "access_state", None),
        getattr(pre_extracted, "fallback_reason", None),
    ):
        return None, None, []

    use_markdown = (
        getattr(pre_extracted, "content_format", None) == CONTENT_FORMAT_MARKDOWN_V1
        and getattr(pre_extracted, "markdown_body", None) is not None
        and bool(str(pre_extracted.markdown_body).strip())
    )
    if use_markdown and getattr(pre_extracted, "content_sha256", None):
        normalized_md = str(pre_extracted.markdown_body).replace("\r\n", "\n").replace("\r", "\n")
        if sha256_text(normalized_md) != str(pre_extracted.content_sha256).strip().lower():
            use_markdown = False

    if use_markdown:
        parsed_doc = parse_markdown_to_canonical_document(
            str(pre_extracted.markdown_body or ""),
            sidecar=getattr(pre_extracted, "sidecar", None),
        )
        blocks = list(parsed_doc.get("blocks") or [])
        return parsed_doc, None, blocks

    raw_pre_blocks = list(getattr(pre_extracted, "blocks", None) or [])
    raw_blocks: list[dict[str, Any]] = []
    valid_incoming_locators: list[str | None] = []
    for blk in raw_pre_blocks:
        block_type = blk.block_type if hasattr(blk, "block_type") else blk.get("block_type")
        if block_type not in ALLOWED_BLOCK_TYPES:
            continue
        rich_spans = getattr(blk, "rich_spans", None) if hasattr(blk, "rich_spans") else blk.get("rich_spans")
        raw_entry: dict[str, Any] = {
            "block_type": block_type,
            "plain_text": getattr(blk, "plain_text", "") if hasattr(blk, "plain_text") else blk.get("plain_text", ""),
            "level": getattr(blk, "level", None) if hasattr(blk, "level") else blk.get("level"),
            "media_ref": getattr(blk, "media_ref", None) if hasattr(blk, "media_ref") else blk.get("media_ref"),
            "rich_spans": [
                sp.model_dump() if hasattr(sp, "model_dump") else dict(sp)
                for sp in (rich_spans or [])
            ],
        }
        for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type"):
            val = getattr(blk, meta_key, None) if hasattr(blk, meta_key) else (blk.get(meta_key) if isinstance(blk, dict) else None)
            if val is not None:
                raw_entry[meta_key] = val
        raw_blocks.append(raw_entry)
        loc = getattr(blk, "locator_id", None) if hasattr(blk, "locator_id") else (blk.get("locator_id") if isinstance(blk, dict) else None)
        valid_incoming_locators.append(str(loc) if loc else None)

    if not raw_blocks:
        return None, None, []

    built_blocks = build_content_blocks(raw_blocks)
    serialized_blocks: list[dict[str, Any]] = []
    for idx, built in enumerate(built_blocks):
        block_dict = built.to_dict()
        incoming_locator = valid_incoming_locators[idx] if idx < len(valid_incoming_locators) else None
        if incoming_locator and (
            LOCATOR_BLOCK_RE.match(incoming_locator) or LOCATOR_ANY_RE.match(incoming_locator)
        ):
            block_dict["locator_id"] = incoming_locator
        for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type"):
            if meta_key in raw_blocks[idx]:
                block_dict[meta_key] = raw_blocks[idx][meta_key]
        serialized_blocks.append(block_dict)

    return None, serialized_blocks, serialized_blocks


def import_from_browser_extension(
    *,
    user: UserProfile,
    url: str,
    capture_mode: str,
    page_title: str | None,
    dom_html: str | None,
    tags: list[str],
    note: str,
    idempotency_key: str,
    state: str = LibraryItem.State.QUEUE,
    explicit_state: bool = False,
    pre_extracted: Any | None = None,
    extraction_service: Any | None = None,
) -> tuple[LibraryItem, bool]:
    from apps.library.api import _apply_preextracted_content, validate_safe_public_url

    if dom_html is not None and len(dom_html.encode("utf-8")) > EXTENSION_DOM_HTML_MAX_BYTES:
        raise ExtensionPayloadTooLargeError(
            "dom_html exceeds the maximum size limit of 2 MB (2,097,152 bytes)."
        )

    safe_url = validate_safe_public_url(url, resolve_dns=False)
    canonical_url, url_hash = canonicalize_url(safe_url)
    policy = evaluate_extraction_policy(canonical_url)
    if policy.decision == "blocklisted":
        raise ExtractionPolicyBlockedError(
            f"Domain '{policy.domain}' is blocked by extraction policy."
        )

    is_private = capture_mode == "authorized_dom"
    effective_dom_html = dom_html if is_private else None
    target_state = (
        state
        if state in {LibraryItem.State.QUEUE, LibraryItem.State.ARCHIVE}
        else LibraryItem.State.QUEUE
    )
    source_type = detect_source_type(canonical_url)
    normalized_tags = _normalize_tags(tags)
    clean_title = (page_title or "").strip() or canonical_url
    matching = matching_import_items(user, canonical_url, url_hash, private=is_private)

    # Pre-parse candidate blocks for authorized_dom outside the DB lock.
    pre_parsed_doc: dict[str, Any] | None = None
    pre_serialized_blocks: list[dict[str, Any]] | None = None
    candidate_doc: dict[str, Any] | None = None
    candidate_blocks: list[dict[str, Any]] = []
    if is_private:
        if pre_extracted is not None:
            pre_parsed_doc, pre_serialized_blocks, candidate_blocks = (
                _prepare_preextracted_authorized_dom(pre_extracted)
            )
        if not has_readable_text_blocks(candidate_blocks) and effective_dom_html and effective_dom_html.strip():
            candidate_doc = html_to_canonical_markdown(effective_dom_html, base_url=canonical_url)
            candidate_blocks = list(candidate_doc.get("blocks") or [])
            pre_parsed_doc = None
            pre_serialized_blocks = None

    with transaction.atomic(), ExitStack() as unpublished:
        # The unique (user, key) row serializes retries, including requests for different URLs/modes.
        receipt, claimed = reserve_import_job(
            user,
            idempotency_key,
            canonical_url,
            source_type,
            provider=capture_mode,
        )
        if not claimed:
            if (
                receipt.submitted_url == canonical_url
                and receipt.provider_used == capture_mode
                and receipt.status == ImportJob.Status.COMPLETED
                and receipt.completed_at
            ):
                current = matching.filter(saved_at__lte=receipt.completed_at).first()
                if current is None:
                    by_url = _find_user_library_item_for_url_hash(user, url_hash)
                    if by_url is not None and by_url.saved_at <= receipt.completed_at:
                        current = by_url
                if current is not None:
                    return current, True
            raise InvalidExtensionKeyError(
                "Idempotency-Key does not match a current extension save."
            )

        if is_private:
            existing_private = matching.first()
            # First accepted publication is immutable (#910): never re-check R2 or overwrite it.
            if (
                existing_private is not None
                and existing_private.article.access_state
                in {
                    CanonicalArticle.AccessState.AUTHORIZED_FULL,
                    CanonicalArticle.AccessState.PUBLIC_FULL,
                }
                and article_has_stored_content(existing_private.article)
            ):
                receipt.status = ImportJob.Status.COMPLETED
                receipt.completed_at = timezone.now()
                receipt.save(update_fields=["status", "completed_at"])
                return existing_private, True

            if not has_readable_text_blocks(candidate_blocks):
                if existing_private is not None:
                    # No capture was accepted. A corrected submission can retry the same key.
                    transaction.set_rollback(True)
                    return existing_private, True
                if (effective_dom_html is None or not effective_dom_html.strip()) and pre_extracted is None:
                    raise ExtensionValidationError(
                        "missing_dom_html",
                        "dom_html is required when capture_mode is 'authorized_dom'.",
                    )
                raise InvalidAuthorizedCaptureError(
                    "Authorized web capture requires readable article text."
                )

            lock_change_stream(user)
            # Re-query under the per-user stream lock so concurrent authorized_dom saves with
            # distinct Idempotency-Keys never race into uniq_user_article_library_item IntegrityError.
            existing_private = matching.first()
            if (
                existing_private is not None
                and existing_private.article.access_state
                in {
                    CanonicalArticle.AccessState.AUTHORIZED_FULL,
                    CanonicalArticle.AccessState.PUBLIC_FULL,
                }
                and article_has_stored_content(existing_private.article)
            ):
                receipt.status = ImportJob.Status.COMPLETED
                receipt.completed_at = timezone.now()
                receipt.save(update_fields=["status", "completed_at"])
                return existing_private, True
            article, _ = CanonicalArticle.objects.select_for_update().get_or_create(
                visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                owner_user=user,
                url_hash=url_hash,
                defaults={
                    "source_type": source_type,
                    "canonical_url": canonical_url,
                    "source_domain": urlsplit(canonical_url).hostname or "",
                    "title": clean_title,
                    "access_state": CanonicalArticle.AccessState.METADATA_ONLY,
                },
            )
            # Upgrade an existing browser_extension url_only item in-place (preserving manual siblings).
            existing_ext_public = (
                LibraryItem.objects.select_related("article")
                .defer("article__content_json")
                .filter(
                    user=user,
                    article__url_hash=url_hash,
                    article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                    saved_via=LibraryItem.SavedVia.BROWSER_EXTENSION,
                )
                .first()
            )
            item_mutated = False
            repointed_highlights: list[Highlight] = []
            if existing_private is not None:
                deduplicated = True
                item = existing_private
                if item.article_id != article.id:
                    item.article = article
                    item.save(update_fields=["article"])
                    now = timezone.now()
                    repointed_highlights = list(
                        Highlight.objects.filter(
                            user=user, library_item=item, deleted_at__isnull=True
                        )
                    )
                    Highlight.objects.filter(user=user, library_item=item).update(
                        article=article, updated_at=now
                    )
                    for hl in repointed_highlights:
                        hl.article = article
                        hl.updated_at = now
                    item_mutated = True
                if _merge_resaved_library_item(
                    item,
                    tags=normalized_tags,
                    note=note,
                    state=target_state,
                    explicit_state=explicit_state,
                ):
                    item_mutated = True
            elif existing_ext_public is not None:
                deduplicated = True
                item = existing_ext_public
                item.article = article
                item.save(update_fields=["article"])
                now = timezone.now()
                repointed_highlights = list(
                    Highlight.objects.filter(
                        user=user, library_item=item, deleted_at__isnull=True
                    )
                )
                Highlight.objects.filter(user=user, library_item=item).update(
                    article=article, updated_at=now
                )
                for hl in repointed_highlights:
                    hl.article = article
                    hl.updated_at = now
                item_mutated = True
                _merge_resaved_library_item(
                    item,
                    tags=normalized_tags,
                    note=note,
                    state=target_state,
                    explicit_state=explicit_state,
                )
            else:
                deduplicated = False
                item = LibraryItem.objects.create(
                    user=user,
                    article=article,
                    state=target_state,
                    archived_at=timezone.now()
                    if target_state == LibraryItem.State.ARCHIVE
                    else None,
                    queue_order=_next_queue_order(user),
                    tags=normalized_tags,
                    note=note,
                    saved_via=LibraryItem.SavedVia.BROWSER_EXTENSION,
                    import_status=LibraryItem.ImportStatus.READY,
                    idempotency_key=idempotency_key,
                )
                item_mutated = True
            item.article = article

            accepted = article.access_state in {
                CanonicalArticle.AccessState.AUTHORIZED_FULL,
                CanonicalArticle.AccessState.PUBLIC_FULL,
            } and article_has_stored_content(article)
            if not accepted:
                previous = effective_article_metadata(article)
                if article_has_stored_content(article):
                    article.content_version += 1
                unpublished.callback(article_content_repo.discard_unpublished_edition, article)
                if pre_extracted is not None and (
                    pre_parsed_doc is not None or pre_serialized_blocks is not None
                ):
                    raw_pre_title = (getattr(pre_extracted, "title", None) or "").strip()
                    raw_page_title = (page_title or "").strip()
                    resolved_title = raw_pre_title or raw_page_title or previous.title
                    if raw_page_title and resolved_title == canonical_url:
                        resolved_title = raw_page_title
                    pre_lang = (getattr(pre_extracted, "detected_language", None) or "").strip()
                    detected_language = (
                        pre_lang
                        or infer_language_from_blocks(candidate_blocks, resolved_title)
                        or previous.detected_language
                    )
                    if pre_parsed_doc is not None:
                        written = article_content_repo.write_article_content(
                            article,
                            parsed_doc=pre_parsed_doc,
                            detected_language=detected_language,
                            save_article=False,
                        )
                    else:
                        assert pre_serialized_blocks is not None
                        written = article_content_repo.write_article_content(
                            article,
                            blocks=pre_serialized_blocks,
                            detected_language=detected_language,
                            save_article=False,
                        )
                    written_blocks = list(written.get("blocks") or candidate_blocks)
                    pre_authors = _normalize_article_authors(getattr(pre_extracted, "authors", None))
                    pre_published_at = getattr(pre_extracted, "published_at", None)
                    pre_word_count = getattr(pre_extracted, "word_count", None)
                    article.title = resolved_title
                    article.authors = pre_authors or previous.authors
                    article.published_at = (
                        pre_published_at if pre_published_at is not None else previous.published_at
                    )
                    article.detected_language = detected_language
                    article.word_count = (
                        int(pre_word_count)
                        if pre_word_count is not None and pre_word_count >= 0
                        else compute_word_count_from_blocks(written_blocks)
                    )
                else:
                    assert candidate_doc is not None
                    resolved_title = (page_title or "").strip() or previous.title
                    detected_language = (
                        infer_language_from_blocks(candidate_blocks, resolved_title)
                        or previous.detected_language
                    )
                    article.title = resolved_title
                    article.authors = previous.authors
                    article.published_at = previous.published_at
                    article.detected_language = detected_language
                    article.word_count = compute_word_count_from_blocks(candidate_blocks)
                    article_content_repo.write_article_content(
                        article,
                        markdown_body=candidate_doc["markdown_body"],
                        sidecar=candidate_doc["sidecar"],
                        detected_language=detected_language,
                        save_article=False,
                    )
                article.access_state = CanonicalArticle.AccessState.AUTHORIZED_FULL
                article.fallback_reason = None
                article.save(
                    update_fields=[
                        *ARTICLE_EXTRACTION_UPDATE_FIELDS,
                        "content_version",
                        "published_at",
                    ]
                )
                if item.import_status != LibraryItem.ImportStatus.READY:
                    item.import_status = LibraryItem.ImportStatus.READY
                    item.save(update_fields=["import_status"])
                item_mutated = True

            if item_mutated:
                append_library_item_change(
                    item,
                    operation=SyncChangeLog.Operation.UPSERT,
                    origin_device_id="server:extension",
                )
            for repointed in repointed_highlights:
                append_highlight_change(
                    repointed,
                    operation=SyncChangeLog.Operation.UPSERT,
                    origin_device_id="server:extension",
                )

            receipt.provider_used = capture_mode
            receipt.status = ImportJob.Status.COMPLETED
            receipt.completed_at = timezone.now()
            receipt.save(update_fields=["provider_used", "status", "completed_at"])
            unpublished.pop_all()
            return item, deduplicated

        # capture_mode == "url_only"
        lock_change_stream(user)
        deduplicated_url_only = False
        existing_for_url = matching.first()
        if existing_for_url is not None:
            changed = _merge_resaved_library_item(
                existing_for_url,
                tags=normalized_tags,
                note=note,
                state=target_state,
                explicit_state=explicit_state,
            )
            if changed:
                append_library_item_change(
                    existing_for_url,
                    operation=SyncChangeLog.Operation.UPSERT,
                    origin_device_id="server:extension",
                )
            receipt.provider_used = capture_mode
            receipt.status = ImportJob.Status.COMPLETED
            receipt.completed_at = timezone.now()
            receipt.save(update_fields=["provider_used", "status", "completed_at"])
            # Preserve #910 first-accepted immutability when stored content already exists;
            # recover unstored/failed public articles when trusted Edge pre_extracted arrives.
            if pre_extracted is not None and not article_has_stored_content(existing_for_url.article):
                item = existing_for_url
                article = existing_for_url.article
                job = receipt
                deduplicated_url_only = True
            else:
                return existing_for_url, True

        if not deduplicated_url_only:
            article, _ = CanonicalArticle.objects.get_or_create(
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                url_hash=url_hash,
                defaults={
                    "source_type": source_type,
                    "canonical_url": canonical_url,
                    "owner_user": None,
                    "source_domain": urlsplit(canonical_url).hostname or "",
                    "title": clean_title,
                    "access_state": CanonicalArticle.AccessState.PUBLIC_FULL,
                },
            )
            item = LibraryItem.objects.create(
                user=user,
                article=article,
                state=target_state,
                archived_at=timezone.now() if target_state == LibraryItem.State.ARCHIVE else None,
                queue_order=_next_queue_order(user),
                tags=normalized_tags,
                note=note,
                saved_via=LibraryItem.SavedVia.BROWSER_EXTENSION,
                import_status=LibraryItem.ImportStatus.QUEUED,
                idempotency_key=idempotency_key,
            )
            item.article = article
            receipt.provider_used = capture_mode
            receipt.status = ImportJob.Status.COMPLETED
            receipt.completed_at = timezone.now()
            receipt.save(update_fields=["provider_used", "status", "completed_at"])
            append_library_item_change(
                item,
                operation=SyncChangeLog.Operation.UPSERT,
                origin_device_id="server:extension",
            )
            job = receipt

    # Real extraction wiring outside the initial creation transaction (matches library/api.py)
    initial_import_status = item.import_status
    persisted_from_edge = False
    if pre_extracted is not None and not article_has_stored_content(article):
        try:
            persisted_from_edge = _apply_preextracted_content(
                article=article,
                item=item,
                job=job,
                preextracted=pre_extracted,
            )
        except Exception:
            article.refresh_from_db()
            persisted_from_edge = False

    if not persisted_from_edge and not deduplicated_url_only:
        has_stored = article_has_stored_content(article)
        if not has_stored and policy.decision == "paywall_handoff":
            article.access_state = CanonicalArticle.AccessState.PAYWALL_PREVIEW
            article.fallback_reason = "paywall_allowlist_handoff"
            article.save(update_fields=["access_state", "fallback_reason", "updated_at"])
            finish_unreadable_web_import(
                item,
                job,
                (
                    LibraryItem.ImportStatus.FALLBACK,
                    ImportJob.Status.FALLBACK,
                    "paywall_allowlist_handoff",
                ),
                provider=capture_mode,
            )
        elif has_stored or extraction_service is not None or not os.environ.get("PYTEST_CURRENT_TEST"):
            try:
                mark_import_job_extracted(
                    article=article,
                    item=item,
                    job=job,
                    extraction_service=extraction_service,
                )
            except Exception as exc:
                finish_unreadable_web_import(
                    item,
                    job,
                    (
                        LibraryItem.ImportStatus.FAILED,
                        ImportJob.Status.FAILED,
                        type(exc).__name__[:64],
                    ),
                    provider=capture_mode,
                )

    # Preserve capture_mode as receipt.provider_used for idempotency replay binding (#910)
    if job.provider_used != capture_mode or job.status != ImportJob.Status.COMPLETED or job.completed_at is None:
        job.provider_used = capture_mode
        if job.status == ImportJob.Status.QUEUED:
            job.status = ImportJob.Status.COMPLETED
        if job.completed_at is None:
            job.completed_at = timezone.now()
        job.save(update_fields=["provider_used", "status", "completed_at"])

    item.refresh_from_db()
    article.refresh_from_db()
    item.article = article
    if item.import_status != initial_import_status:
        with transaction.atomic():
            lock_change_stream(user)
            append_library_item_change(
                item,
                operation=SyncChangeLog.Operation.UPSERT,
                origin_device_id="server:extension",
            )

    return item, deduplicated_url_only


def update_extension_library_item(
    *,
    user: UserProfile,
    item_id: UUID,
    tags: list[str] | None = None,
    update_tags: bool = False,
    note: str | None = None,
    update_note: bool = False,
    state: str | None = None,
    update_state: bool = False,
) -> LibraryItem:
    with transaction.atomic():
        lock_change_stream(user)
        item = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(id=item_id, user=user)
            .first()
        )
        if item is None:
            raise AudioNotFoundError("Library item not found.")

        update_fields: list[str] = []
        if update_tags:
            normalized = _normalize_tags(tags or [])
            if normalized != list(item.tags or []):
                item.tags = normalized
                update_fields.append("tags")
        if update_note:
            cleaned_note = note or ""
            if cleaned_note != (item.note or ""):
                item.note = cleaned_note
                update_fields.append("note")
        if update_state:
            if state not in {LibraryItem.State.QUEUE, LibraryItem.State.ARCHIVE}:
                raise ExtensionValidationError(
                    "invalid_state",
                    "state must be either 'queue' or 'archive'.",
                )
            if item.state != state:
                item.state = state
                item.archived_at = (
                    timezone.now() if state == LibraryItem.State.ARCHIVE else None
                )
                update_fields.extend(["state", "archived_at"])

        if update_fields:
            item.save(update_fields=list(dict.fromkeys(update_fields)))
            append_library_item_change(
                item,
                operation=SyncChangeLog.Operation.UPSERT,
                origin_device_id="server:extension",
            )
        return item


def _serialize_extension_highlight(h: Highlight) -> dict[str, Any]:
    return {
        "id": str(h.id),
        "library_item_id": str(h.library_item_id),
        "article_id": str(h.article_id),
        "content_version": h.content_version,
        "kind": h.kind,
        "start_locator_id": h.start_locator_id,
        "end_locator_id": h.end_locator_id,
        "start_offset": h.start_offset,
        "end_offset": h.end_offset,
        "quoted_text": h.quoted_text or "",
        "prefix_context": h.prefix_context or "",
        "suffix_context": h.suffix_context or "",
        "note_body": h.note_body or "",
        "color": h.color,
        "view_language": h.view_language,
        "view_mode": h.view_mode,
        "track": h.track or Highlight.Track.ORIGINAL,
        "presentation_style": h.presentation_style or Highlight.PresentationStyle.HIGHLIGHT,
        "source_context": h.source_context or Highlight.SourceContext.READER,
        "web_selector": dict(h.web_selector_json or {}),
        "created_at": h.created_at.isoformat() if h.created_at else None,
        "updated_at": h.updated_at.isoformat() if h.updated_at else None,
    }


def lookup_browser_extension_url(*, user: UserProfile, raw_url: str) -> dict[str, Any]:
    canonical_url, url_hash = canonicalize_url(raw_url)
    item = _find_user_library_item_for_url_hash(user, url_hash)
    if item is None:
        return {
            "saved": False,
            "normalized_url": canonical_url,
            "library_item_id": None,
            "article_id": None,
            "state": None,
            "tags": [],
            "note": "",
            "highlights": [],
        }
    highlights = list(
        Highlight.objects.filter(
            user=user, library_item=item, deleted_at__isnull=True
        ).order_by("created_at")
    )
    return {
        "saved": True,
        "normalized_url": canonical_url,
        "library_item_id": str(item.id),
        "article_id": str(item.article_id),
        "state": item.state,
        "tags": list(item.tags or []),
        "note": item.note or "",
        "highlights": [_serialize_extension_highlight(h) for h in highlights],
    }


def resolve_quote_in_article_blocks(
    blocks: list[dict[str, Any]],
    quoted_text: str,
    prefix_context: str = "",
    suffix_context: str = "",
) -> tuple[str, int, int] | None:
    """Resolve a W3C TextQuoteSelector across canonical markdown_v1 blocks; fail closed on ambiguity."""
    if not quoted_text or not blocks:
        return None
    matches: list[tuple[str, int, int]] = []
    for blk in blocks:
        loc_id = str(blk.get("locator_id") or "").strip()
        plain = str(blk.get("plain_text") or "")
        if not loc_id or not plain:
            continue
        res = verify_text_quote_selector(
            plain,
            quoted_text,
            prefix=prefix_context,
            suffix=suffix_context,
        )
        if res["matched"] and res["start"] is not None and res["end"] is not None:
            matches.append((loc_id, int(res["start"]), int(res["end"])))
        elif res["status"] == "ambiguous":
            return None
    if len(matches) == 1:
        return matches[0]
    return None


def list_extension_highlights(
    *,
    user: UserProfile,
    url: str | None = None,
    library_item_id: UUID | None = None,
) -> list[dict[str, Any]]:
    if library_item_id is not None:
        item = LibraryItem.objects.filter(id=library_item_id, user=user).first()
        if item is None:
            raise AudioNotFoundError("Library item not found.")
        qs = Highlight.objects.filter(
            user=user, library_item=item, deleted_at__isnull=True
        ).order_by("created_at")
    elif url is not None and url.strip():
        _, url_hash = canonicalize_url(url)
        item = _find_user_library_item_for_url_hash(user, url_hash)
        if item is None:
            return []
        qs = Highlight.objects.filter(
            user=user, library_item=item, deleted_at__isnull=True
        ).order_by("created_at")
    else:
        raise ExtensionValidationError(
            "missing_filter",
            "Either url or library_item_id query parameter is required.",
        )
    return [_serialize_extension_highlight(h) for h in qs]


def create_extension_highlight(
    *,
    user: UserProfile,
    quoted_text: str,
    idempotency_key: str,
    url: str | None = None,
    page_title: str | None = None,
    library_item_id: UUID | None = None,
    prefix_context: str = "",
    suffix_context: str = "",
    note_body: str = "",
    color: str = Highlight.Color.YELLOW,
    presentation_style: str = Highlight.PresentationStyle.HIGHLIGHT,
    web_selector: dict[str, Any] | None = None,
    dom_html: str | None = None,
) -> tuple[Highlight, LibraryItem, bool]:
    from apps.library.api import validate_safe_public_url

    if dom_html is not None and len(dom_html.encode("utf-8")) > EXTENSION_DOM_HTML_MAX_BYTES:
        raise ExtensionPayloadTooLargeError(
            "dom_html exceeds the maximum size limit of 2 MB (2,097,152 bytes)."
        )

    cleaned_url = (url or "").strip()
    if library_item_id is None and not cleaned_url:
        raise ExtensionValidationError(
            "missing_target",
            "Either url or library_item_id is required.",
        )

    canonical_url = ""
    url_hash = ""
    if cleaned_url:
        safe_url = validate_safe_public_url(cleaned_url, resolve_dns=False)
        canonical_url, url_hash = canonicalize_url(safe_url)

    existing = (
        Highlight.objects.select_related("library_item", "article")
        .defer("article__content_json")
        .filter(user=user, idempotency_key=idempotency_key, deleted_at__isnull=True)
        .first()
    )
    if existing is not None:
        return existing, existing.library_item, False

    if library_item_id is not None:
        item = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(id=library_item_id, user=user)
            .first()
        )
        if item is None:
            raise AudioNotFoundError("Library item not found.")
        if not canonical_url:
            canonical_url = item.article.canonical_url
    else:
        item = _find_user_library_item_for_url_hash(user, url_hash)
        if item is None:
            has_dom = bool(dom_html and dom_html.strip())
            item, _ = import_from_browser_extension(
                user=user,
                url=canonical_url,
                capture_mode="authorized_dom" if has_dom else "url_only",
                page_title=page_title,
                dom_html=dom_html if has_dom else None,
                tags=[],
                note="",
                idempotency_key=f"hl_auto_{idempotency_key}"[:128],
                state=LibraryItem.State.QUEUE,
            )

    blocks: list[dict[str, Any]] = []
    try:
        stored = article_content_repo.read_article_content(item.article, requesting_user_id=user.id)
        if stored and isinstance(stored.get("blocks"), list):
            blocks = list(stored["blocks"])
    except TenantIsolationError:
        blocks = []

    resolved = resolve_quote_in_article_blocks(
        blocks,
        quoted_text,
        prefix_context=prefix_context,
        suffix_context=suffix_context,
    )
    if resolved is not None:
        start_locator_id, start_offset, end_offset = resolved
        end_locator_id = start_locator_id
    else:
        start_locator_id = ""
        end_locator_id = ""
        start_offset = 0
        end_offset = 0

    selector_payload: dict[str, Any] = (
        dict(web_selector)
        if isinstance(web_selector, dict) and web_selector
        else {
            "type": "TextQuoteSelector",
            "exact": quoted_text,
            "prefix": prefix_context,
            "suffix": suffix_context,
            "page_url": canonical_url,
        }
    )

    highlight, created = create_or_upsert_highlight(
        user=user,
        library_item_id=item.id,
        annotation_id=uuid4(),
        kind=Highlight.Kind.NOTE if note_body.strip() else Highlight.Kind.HIGHLIGHT,
        content_version=item.article.content_version,
        start_locator_id=start_locator_id,
        end_locator_id=end_locator_id,
        start_offset=start_offset,
        end_offset=end_offset,
        quoted_text=quoted_text,
        prefix_context=prefix_context,
        suffix_context=suffix_context,
        note_body=note_body,
        color=color,
        view_language=item.article.detected_language or "en",
        view_mode=Highlight.ViewMode.ORIGINAL,
        track=Highlight.Track.ORIGINAL,
        presentation_style=presentation_style,
        source_context=Highlight.SourceContext.WEB,
        web_selector=selector_payload,
        idempotency_key=idempotency_key,
        origin_device_id="server:extension",
    )
    return highlight, item, created


def update_extension_highlight(
    *,
    user: UserProfile,
    highlight_id: UUID,
    note_body: str | None = None,
    color: str | None = None,
    presentation_style: str | None = None,
) -> Highlight:
    highlight = Highlight.objects.filter(
        id=highlight_id, user=user, deleted_at__isnull=True
    ).first()
    if highlight is None:
        raise AudioNotFoundError("Highlight not found.")
    return update_highlight(
        user=user,
        library_item_id=highlight.library_item_id,
        annotation_id=highlight_id,
        note_body=note_body,
        color=color,
        presentation_style=presentation_style,
        origin_device_id="server:extension",
    )


def delete_extension_highlight(*, user: UserProfile, highlight_id: UUID) -> None:
    highlight = Highlight.objects.filter(
        id=highlight_id, user=user, deleted_at__isnull=True
    ).first()
    if highlight is None:
        raise AudioNotFoundError("Highlight not found.")
    soft_delete_highlight(
        user=user,
        library_item_id=highlight.library_item_id,
        annotation_id=highlight_id,
        origin_device_id="server:extension",
    )


# ---------------------------------------------------------------------------
# 3. DRM-Free PDF & EPUB Metadata / TOC / CFI <-> locator_id Bridge
# ---------------------------------------------------------------------------


def make_epub_locator(spine_index: int, position: int, plain_text: str) -> str:
    digest = hashlib.sha256(_normalize_text(plain_text).encode("utf-8")).hexdigest()[:8]
    return f"epub_v1_s{spine_index:03d}_{position:04d}_{digest}"


def make_pdf_locator(page_number: int, position: int, plain_text: str) -> str:
    digest = hashlib.sha256(_normalize_text(plain_text).encode("utf-8")).hexdigest()[:8]
    return f"pdf_v1_p{page_number:04d}_{position:04d}_{digest}"


def make_epub_cfi(spine_index: int, element_position: int) -> str:
    spine_step = (spine_index + 1) * 2
    elem_step = (element_position + 1) * 2
    return f"epubcfi(/6/{spine_step}!/4/{elem_step}/1:0)"


def resolve_cfi_to_locator(mappings: list[dict[str, Any]], cfi: str) -> str | None:
    for entry in mappings:
        if entry.get("cfi") == cfi:
            return str(entry["locator_id"])
    return None


def resolve_locator_to_cfi(mappings: list[dict[str, Any]], locator_id: str) -> str | None:
    for entry in mappings:
        if entry.get("locator_id") == locator_id:
            return str(entry["cfi"])
    return None


def _detect_epub_drm(zf: zipfile.ZipFile) -> bool:
    names_lower = {name.lower() for name in zf.namelist()}
    if "meta-inf/rights.xml" in names_lower:
        return True
    if "meta-inf/encryption.xml" in names_lower:
        enc_xml = zf.read(
            next(n for n in zf.namelist() if n.lower() == "meta-inf/encryption.xml")
        ).decode("utf-8", errors="ignore")
        # Font obfuscation (idpf/adobe font mangling) is allowed; content encryption / DRM is rejected.
        lower_xml = enc_xml.lower()
        drm_markers = (
            "xmlenc#aes",
            "ns.adobe.com/adept",
            "fairplay",
            "lcp",
            "encryptedkey",
            "cipherdata",
        )
        if any(m in lower_xml for m in drm_markers):
            return True
    return False


def _detect_pdf_drm(raw_bytes: bytes) -> bool:
    return b"/Encrypt" in raw_bytes


def _parse_epub_bytes(raw_bytes: bytes) -> dict[str, Any]:
    with zipfile.ZipFile(io.BytesIO(raw_bytes), mode="r") as zf:
        if _detect_epub_drm(zf):
            raise DrmRejectedError("DRM-encrypted EPUB files are not supported.")

        container_xml = zf.read("META-INF/container.xml")
        c_root = ET.fromstring(container_xml)
        rootfile_el = c_root.find(".//{*}rootfile")
        if rootfile_el is None or not rootfile_el.attrib.get("full-path"):
            raise ValueError("Invalid EPUB: missing rootfile in container.xml")

        opf_path = rootfile_el.attrib["full-path"]
        opf_dir = posixpath.dirname(opf_path)
        opf_root = ET.fromstring(zf.read(opf_path))

        title_el = opf_root.find(".//{*}metadata/{*}title")
        title = title_el.text.strip() if title_el is not None and title_el.text else "Untitled EPUB"
        authors = [
            el.text.strip()
            for el in opf_root.findall(".//{*}metadata/{*}creator")
            if el.text and el.text.strip()
        ]
        lang_el = opf_root.find(".//{*}metadata/{*}language")
        language = lang_el.text.strip() if lang_el is not None and lang_el.text else "en"

        manifest: dict[str, str] = {}
        for item in opf_root.findall(".//{*}manifest/{*}item"):
            item_id = item.attrib.get("id")
            href = item.attrib.get("href")
            if item_id and href:
                manifest[item_id] = posixpath.normpath(posixpath.join(opf_dir, href))

        spine_hrefs: list[str] = []
        for itemref in opf_root.findall(".//{*}spine/{*}itemref"):
            idref = itemref.attrib.get("idref")
            if idref and idref in manifest:
                spine_hrefs.append(manifest[idref])

        blocks: list[dict[str, Any]] = []
        mappings: list[dict[str, Any]] = []
        toc: list[dict[str, Any]] = []
        global_pos = 0

        from bs4 import BeautifulSoup

        for spine_idx, href in enumerate(spine_hrefs):
            if href not in zf.namelist():
                continue
            html = zf.read(href).decode("utf-8", errors="ignore")
            soup = BeautifulSoup(html, "html.parser")
            chapter_title = None
            first_locator: str | None = None
            first_cfi: str | None = None

            elem_idx = 0
            for el in soup.find_all(["h1", "h2", "h3", "p", "blockquote", "li"]):
                text = _normalize_text(el.get_text(" ", strip=True))
                if not text:
                    continue
                locator_id = make_epub_locator(spine_idx, elem_idx, text)
                cfi = make_epub_cfi(spine_idx, elem_idx)
                block_type = "paragraph"
                level = None
                if el.name in {"h1", "h2", "h3"}:
                    block_type = "heading"
                    level = int(el.name[1])
                    if chapter_title is None:
                        chapter_title = text
                elif el.name == "blockquote":
                    block_type = "blockquote"
                elif el.name == "li":
                    block_type = "list_item"

                if first_locator is None:
                    first_locator = locator_id
                    first_cfi = cfi

                blocks.append(
                    {
                        "locator_id": locator_id,
                        "position": global_pos,
                        "block_type": block_type,
                        "level": level,
                        "plain_text": text,
                        "spine_index": spine_idx,
                        "cfi": cfi,
                    }
                )
                mappings.append(
                    {
                        "locator_id": locator_id,
                        "spine_index": spine_idx,
                        "href": href,
                        "cfi": cfi,
                    }
                )
                elem_idx += 1
                global_pos += 1

            toc.append(
                {
                    "title": chapter_title or f"Chapter {spine_idx + 1}",
                    "spine_index": spine_idx,
                    "href": href,
                    "locator_id": first_locator,
                    "cfi": first_cfi,
                }
            )

        return {
            "title": title,
            "authors": authors,
            "language": language,
            "page_or_spine_count": len(spine_hrefs),
            "has_text_layer": bool(blocks),
            "toc": toc,
            "blocks": blocks,
            "mappings": mappings,
        }


_PDF_PAGE_RE = re.compile(rb"/Type\s*/Page\b(?!s)")
_PDF_TJ_RE = re.compile(rb"\(([^()]{2,})\)\s*Tj")


def _parse_pdf_bytes(raw_bytes: bytes, fallback_title: str) -> dict[str, Any]:
    if _detect_pdf_drm(raw_bytes):
        raise DrmRejectedError("DRM-encrypted or password-protected PDF files are not supported.")

    # Match directly on bytes to avoid duplicating a 50-100 MB buffer via latin-1 decode.
    page_count = max(1, sum(1 for _ in _PDF_PAGE_RE.finditer(raw_bytes)))

    # Extract text literals from PDF Tj / TJ operators.
    extracted_lines: list[str] = []
    for m in _PDF_TJ_RE.finditer(raw_bytes):
        cleaned = _normalize_text(m.group(1).decode("latin-1", errors="ignore"))
        if cleaned:
            extracted_lines.append(cleaned)

    blocks: list[dict[str, Any]] = []
    toc: list[dict[str, Any]] = []
    for idx, line in enumerate(extracted_lines):
        page_num = min(page_count, (idx // 10) + 1)
        loc = make_pdf_locator(page_num, idx, line)
        blocks.append(
            {
                "locator_id": loc,
                "position": idx,
                "block_type": "paragraph",
                "level": None,
                "plain_text": line,
                "page_number": page_num,
            }
        )
        if idx == 0:
            toc.append({"title": f"Page {page_num}", "page_number": page_num, "locator_id": loc})

    return {
        "title": fallback_title,
        "authors": [],
        "language": "en",
        "page_or_spine_count": page_count,
        "has_text_layer": bool(blocks),
        "toc": toc,
        "blocks": blocks,
        "mappings": [],
    }


def document_upload_key(document: ExtendedDocument) -> str:
    """Temporary intake only; the original key is never put-signed."""
    return f"private/{document.user_id}/document-uploads/{document.id}.{document.asset_kind}"


def _document_upload_session(document: ExtendedDocument) -> dict[str, Any]:
    if document.article_id is not None or document.drm_status == ExtendedDocument.DrmStatus.DRM_REJECTED:
        return {"document_id": document.id, "upload_url": None, "expires_at": None}
    return {
        "document_id": document.id,
        "upload_url": document_binary_store.build_signed_url(
            document_upload_key(document), method="put_object"
        ),
        "expires_at": timezone.now() + timedelta(minutes=15),
    }


def create_document_upload(
    *,
    user: UserProfile,
    asset_kind: str,
    filename: str,
    file_size_bytes: int,
    sha256: str,
    idempotency_key: str,
    tags: list[str] | None = None,
) -> dict[str, Any]:
    max_bytes = PDF_MAX_BYTES if asset_kind == "pdf" else EPUB_MAX_BYTES
    if file_size_bytes > max_bytes:
        raise DocumentSizeLimitError(
            f"{asset_kind.upper()} exceeds maximum size limit ({max_bytes // (1024 * 1024)} MB)."
        )

    existing = ExtendedDocument.objects.filter(user=user, sha256=sha256.lower()).first()
    if existing is not None:
        return _document_upload_session(existing)

    doc_id = uuid4()
    folder = "pdfs" if asset_kind == "pdf" else "epubs"
    r2_key = f"private/{user.id}/{folder}/{doc_id}.{asset_kind}"
    doc = ExtendedDocument.objects.create(
        id=doc_id,
        user=user,
        asset_kind=asset_kind,
        original_filename=os.path.basename(filename)[:255],
        r2_binary_key=r2_key,
        file_size_bytes=file_size_bytes,
        sha256=sha256.lower(),
        status=ExtendedDocument.Status.UPLOADING,
        drm_status=ExtendedDocument.DrmStatus.PENDING,
        tags=_normalize_tags(tags or []),
        idempotency_key=idempotency_key,
    )
    return _document_upload_session(doc)


def _mark_document_failed(
    *,
    document_id: UUID,
    user: UserProfile,
    error_code: str,
    drm_status: str | None = None,
    expected_updated_at: datetime | None = None,
) -> tuple[ExtendedDocument | None, bool]:
    """Transition a claimed PROCESSING document to FAILED if this attempt still owns the lease."""
    with transaction.atomic():
        doc = ExtendedDocument.objects.select_for_update().filter(id=document_id, user=user).first()
        if doc is None:
            return None, False
        if doc.drm_status == ExtendedDocument.DrmStatus.DRM_REJECTED:
            return doc, False
        if doc.article_id is not None and doc.status in {
            ExtendedDocument.Status.READY,
            ExtendedDocument.Status.FALLBACK_ORIGINAL_ONLY,
        }:
            return doc, False
        if expected_updated_at is not None and (
            doc.status != ExtendedDocument.Status.PROCESSING
            or doc.updated_at != expected_updated_at
        ):
            return doc, False
        update_fields = ["status", "error_code", "updated_at"]
        doc.status = ExtendedDocument.Status.FAILED
        doc.error_code = error_code
        if drm_status is not None:
            doc.drm_status = drm_status
            update_fields.append("drm_status")
        doc.save(update_fields=update_fields)
        return doc, True


def _cleanup_phase2_document_objects(
    *,
    binary_key: str | None = None,
    content_key: str | None = None,
    locator_key: str | None = None,
) -> None:
    if binary_key:
        try:
            document_binary_store.delete_object(binary_key)
        except Exception:
            pass
    if content_key:
        try:
            content_store.delete_object(content_key)
        except Exception:
            pass
    if locator_key:
        try:
            content_store.delete_object(locator_key)
        except Exception:
            pass


def complete_document_upload(
    *, user: UserProfile, document_id: UUID
) -> ExtendedDocument | None:
    # Phase 1 (short atomic tx): lock row, validate ownership/status, single-flight claim, release lock.
    with transaction.atomic():
        doc = ExtendedDocument.objects.select_for_update().filter(id=document_id, user=user).first()
        if doc is None:
            return None
        if doc.drm_status == ExtendedDocument.DrmStatus.DRM_REJECTED:
            return doc
        if doc.article_id is not None and doc.status in {
            ExtendedDocument.Status.READY,
            ExtendedDocument.Status.FALLBACK_ORIGINAL_ONLY,
        }:
            return doc
        if (
            doc.status == ExtendedDocument.Status.PROCESSING
            and doc.updated_at is not None
            and (timezone.now() - doc.updated_at)
            < timedelta(seconds=DOCUMENT_PROCESSING_STALE_SECONDS)
        ):
            return doc

        doc.status = ExtendedDocument.Status.PROCESSING
        doc.error_code = None
        doc.save(update_fields=["status", "error_code", "updated_at"])
        claimed_updated_at = doc.updated_at

        asset_kind = doc.asset_kind
        original_filename = doc.original_filename
        file_size_bytes = doc.file_size_bytes
        expected_sha256 = doc.sha256
        r2_binary_key = doc.r2_binary_key
        doc_tags = list(doc.tags or [])
        upload_key = document_upload_key(doc)

    # Phase 2 (OUTSIDE any DB transaction): download, validate, hash, parse, and promote in R2.
    written_binary = False
    r2_content_key: str | None = None
    r2_loc_key: str | None = None

    try:
        data = document_binary_store.get_bytes(upload_key)
        if data is None:
            failed_doc, _ = _mark_document_failed(
                document_id=document_id,
                user=user,
                error_code="binary_not_uploaded",
                expected_updated_at=claimed_updated_at,
            )
            return failed_doc

        if len(data) != file_size_bytes or hashlib.sha256(data).hexdigest() != expected_sha256:
            failed_doc, transitioned = _mark_document_failed(
                document_id=document_id,
                user=user,
                error_code="binary_integrity_mismatch",
                expected_updated_at=claimed_updated_at,
            )
            if transitioned:
                document_binary_store.delete_object(upload_key)
            return failed_doc

        base_title = os.path.splitext(original_filename)[0] or "Uploaded Document"
        try:
            if asset_kind == ExtendedDocument.AssetKind.EPUB:
                parsed = _parse_epub_bytes(data)
            else:
                parsed = _parse_pdf_bytes(data, fallback_title=base_title)
        except DrmRejectedError:
            failed_doc, transitioned = _mark_document_failed(
                document_id=document_id,
                user=user,
                error_code="drm_encrypted_rejected",
                drm_status=ExtendedDocument.DrmStatus.DRM_REJECTED,
                expected_updated_at=claimed_updated_at,
            )
            if transitioned:
                document_binary_store.delete_object(upload_key)
            return failed_doc
        except (ValueError, KeyError, zipfile.BadZipFile, ET.ParseError):
            failed_doc, _ = _mark_document_failed(
                document_id=document_id,
                user=user,
                error_code="document_parse_failed",
                expected_updated_at=claimed_updated_at,
            )
            return failed_doc

        if asset_kind == ExtendedDocument.AssetKind.EPUB and not parsed["has_text_layer"]:
            failed_doc, transitioned = _mark_document_failed(
                document_id=document_id,
                user=user,
                error_code="epub_no_readable_text",
                expected_updated_at=claimed_updated_at,
            )
            if transitioned:
                document_binary_store.delete_object(upload_key)
            return failed_doc

        content_type = (
            "application/pdf"
            if asset_kind == ExtendedDocument.AssetKind.PDF
            else "application/epub+zip"
        )
        document_binary_store.copy_object(
            upload_key,
            r2_binary_key,
            content_type=content_type,
            fallback_data=data,
        )
        written_binary = True

        article_id = uuid4()
        r2_content_key = build_r2_content_key(
            article_id=article_id,
            content_version=1,
            visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
            owner_user_id=user.id,
        )
        content_store.put_json(
            r2_content_key,
            {
                "schema_version": 1,
                "content_version": 1,
                "detected_language": parsed["language"],
                "blocks": parsed["blocks"],
            },
        )

        if asset_kind == ExtendedDocument.AssetKind.EPUB:
            # Scope locator map key by attempt article_id so concurrent/retried attempts
            # can never overwrite a committed READY document's locator map.
            r2_loc_key = f"private/{user.id}/epubs/{document_id}/{article_id}-locators-v1.json"
            content_store.put_json(
                r2_loc_key,
                {
                    "schema_version": 1,
                    "article_id": str(article_id),
                    "epub_version": "3.0",
                    "mappings": parsed["mappings"],
                },
            )

        # Phase 3 (short atomic tx): re-lock row, verify lease, persist finalized metadata/status.
        cleanup_after_tx: dict[str, str | None] | None = None
        result_doc: ExtendedDocument | None = None

        with transaction.atomic():
            doc = (
                ExtendedDocument.objects.select_for_update()
                .filter(id=document_id, user=user)
                .first()
            )
            if doc is None:
                cleanup_after_tx = {
                    "binary_key": r2_binary_key if written_binary else None,
                    "content_key": r2_content_key,
                    "locator_key": r2_loc_key,
                }
            elif doc.drm_status == ExtendedDocument.DrmStatus.DRM_REJECTED:
                cleanup_after_tx = {
                    "binary_key": r2_binary_key if written_binary else None,
                    "content_key": r2_content_key,
                    "locator_key": r2_loc_key,
                }
                result_doc = doc
            elif (
                (
                    doc.article_id is not None
                    and doc.status
                    in {
                        ExtendedDocument.Status.READY,
                        ExtendedDocument.Status.FALLBACK_ORIGINAL_ONLY,
                    }
                )
                or doc.status != ExtendedDocument.Status.PROCESSING
                or doc.updated_at != claimed_updated_at
            ):
                # Another worker won or reclaimed this upload: clean ONLY this attempt's unique keys.
                cleanup_after_tx = {
                    "binary_key": None,
                    "content_key": r2_content_key,
                    "locator_key": r2_loc_key,
                }
                result_doc = doc
            else:
                article = CanonicalArticle.objects.create(
                    id=article_id,
                    source_type=asset_kind,
                    canonical_url=f"document://{asset_kind}/{doc.id}",
                    url_hash=hashlib.sha256(
                        f"doc:{user.id}:{expected_sha256}".encode()
                    ).hexdigest(),
                    visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                    owner_user=user,
                    source_domain="local-document",
                    title=parsed["title"],
                    authors=parsed["authors"],
                    detected_language=parsed["language"],
                    access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
                    word_count=sum(len(b["plain_text"].split()) for b in parsed["blocks"]),
                    r2_content_key=r2_content_key,
                )

                LibraryItem.objects.get_or_create(
                    user=user,
                    article=article,
                    defaults={
                        "state": LibraryItem.State.QUEUE,
                        "tags": doc_tags,
                        "saved_via": "file_import",
                        "import_status": LibraryItem.ImportStatus.READY
                        if parsed["has_text_layer"]
                        else LibraryItem.ImportStatus.FALLBACK,
                    },
                )

                doc.article = article
                doc.drm_status = ExtendedDocument.DrmStatus.DRM_FREE
                doc.has_text_layer = bool(parsed["has_text_layer"])
                doc.page_or_spine_count = int(parsed["page_or_spine_count"])
                doc.toc_json = parsed["toc"]
                doc.locator_mappings_json = parsed["mappings"]
                doc.r2_locator_map_key = r2_loc_key
                doc.error_code = None
                doc.status = (
                    ExtendedDocument.Status.READY
                    if parsed["has_text_layer"]
                    else ExtendedDocument.Status.FALLBACK_ORIGINAL_ONLY
                )
                doc.save()

                transaction.on_commit(
                    lambda: document_binary_store.delete_object(upload_key), robust=True
                )
                result_doc = doc

        if cleanup_after_tx is not None:
            _cleanup_phase2_document_objects(**cleanup_after_tx)
        return result_doc
    except Exception:
        _, transitioned = _mark_document_failed(
            document_id=document_id,
            user=user,
            error_code="document_processing_failed",
            expected_updated_at=claimed_updated_at,
        )
        # Never delete the shared r2_binary_key unless THIS attempt actually transitioned to FAILED.
        _cleanup_phase2_document_objects(
            binary_key=r2_binary_key if (written_binary and transitioned) else None,
            content_key=r2_content_key,
            locator_key=r2_loc_key,
        )
        raise


def serialize_document_status(doc: ExtendedDocument) -> dict[str, Any]:
    signed_bin = (
        document_binary_store.build_signed_url(doc.r2_binary_key, method="get_object")
        if doc.drm_status == ExtendedDocument.DrmStatus.DRM_FREE
        else None
    )
    signed_loc = (
        document_binary_store.build_signed_url(doc.r2_locator_map_key, method="get_object")
        if doc.r2_locator_map_key
        else None
    )
    return {
        "document_id": doc.id,
        "article_id": doc.article_id,
        "asset_kind": doc.asset_kind,
        "status": doc.status,
        "drm_status": doc.drm_status,
        "has_text_layer": doc.has_text_layer,
        "page_or_spine_count": doc.page_or_spine_count,
        "toc": list(doc.toc_json or []),
        "signed_binary_url": signed_bin,
        "signed_locator_map_url": signed_loc,
        "error_code": doc.error_code,
    }


# ---------------------------------------------------------------------------
# 4. Pluggable Export Formatters (Markdown, Obsidian, Readwise, Quote Card)
# ---------------------------------------------------------------------------


def format_markdown_export(bundle: dict[str, Any]) -> dict[str, Any]:
    title = bundle["title"]
    url = bundle["url"]
    tags = bundle.get("tags", [])
    highlights = bundle.get("highlights", [])
    notes = bundle.get("notes", [])
    lines = [
        "---",
        f"title: {json.dumps(title)}",
        f"source: {json.dumps(url)}",
        f"tags: {json.dumps(tags)}",
        "---",
        "",
        f"# {title}",
        "",
    ]
    for hl in highlights:
        lines.append(f"> {hl['quoted_text']}")
        if hl.get("note"):
            lines.append(f"\nNote: {hl['note']}")
        lines.append("")
    for n in notes:
        lines.append(f"- {n['body']}")
    return {"format": "markdown", "content": "\n".join(lines).strip() + "\n"}


def format_obsidian_export(bundle: dict[str, Any]) -> dict[str, Any]:
    title = bundle["title"]
    url = bundle["url"]
    authors = bundle.get("authors", [])
    tags = bundle.get("tags", [])
    highlights = bundle.get("highlights", [])
    notes = bundle.get("notes", [])

    author_links = ", ".join(f"[[{a}]]" for a in authors) or "Unknown"
    tag_line = " ".join(f"#{re.sub(r'[^a-zA-Z0-9_-]', '', t)}" for t in tags if t)
    lines = [
        "---",
        f"title: {json.dumps(title)}",
        f"url: {json.dumps(url)}",
        f"authors: {json.dumps(authors)}",
        f"tags: {json.dumps(tags)}",
        "---",
        "",
        f"# {title}",
        f"Authors: {author_links}",
    ]
    if tag_line:
        lines.append(tag_line)
    lines.append("")
    for hl in highlights:
        lines.append("> [!quote]")
        lines.append(f"> {hl['quoted_text']}")
        if hl.get("note"):
            lines.append(f"> — *{hl['note']}*")
        lines.append("")
    for n in notes:
        lines.append(f"- {n['body']}")
    return {"format": "obsidian", "content": "\n".join(lines).strip() + "\n"}


def format_readwise_export(bundle: dict[str, Any]) -> dict[str, Any]:
    authors = ", ".join(bundle.get("authors", [])) or None
    payload_highlights = []
    for idx, hl in enumerate(bundle.get("highlights", []), start=1):
        payload_highlights.append(
            {
                "text": hl["quoted_text"],
                "title": bundle["title"],
                "author": authors,
                "source_url": bundle["url"],
                "source_type": "readerpod",
                "note": hl.get("note") or None,
                "location": idx,
                "location_type": "order",
                "locator_id": hl.get("locator_id"),
            }
        )
    return {"format": "readwise", "highlights": payload_highlights}


def format_quote_card_export(
    bundle: dict[str, Any], theme: str = "paper", aspect_ratio: str = "4:5"
) -> dict[str, Any]:
    highlights = bundle.get("highlights", [])
    primary_quote = highlights[0]["quoted_text"] if highlights else bundle["title"]
    locator_id = highlights[0].get("locator_id") if highlights else None
    authors = bundle.get("authors", [])
    return {
        "format": "quote_card",
        "quote": primary_quote,
        "title": bundle["title"],
        "author": authors[0] if authors else bundle.get("source_domain", ""),
        "source_domain": bundle.get("source_domain", ""),
        "citation_url": bundle["url"],
        "locator_id": locator_id,
        "theme": theme,
        "aspect_ratio": aspect_ratio,
    }


EXPORT_FORMATTERS: dict[str, Callable[..., dict[str, Any]]] = {
    "markdown": format_markdown_export,
    "obsidian": format_obsidian_export,
    "readwise": format_readwise_export,
    "quote_card": format_quote_card_export,
}


def format_export_payload(provider: str, bundle: dict[str, Any], **kwargs: Any) -> dict[str, Any]:
    formatter = EXPORT_FORMATTERS.get(provider)
    if formatter is None:
        raise ValueError(f"Unsupported export formatter: {provider}")
    return formatter(bundle, **kwargs)


# Preserve historical saved choices for erasure; only retained connectors execute.
ACTIVE_EXPORT_PROVIDERS = frozenset({"readwise", "obsidian"})


def _require_export_provider(provider: str) -> None:
    if provider not in ACTIVE_EXPORT_PROVIDERS:
        raise ValueError("Export integration unavailable.")


def configure_export_integration(
    *,
    user: UserProfile,
    provider: str,
    oauth_code: str | None = None,
    api_token: str | None = None,
    auto_sync_enabled: bool | None = None,
    config: dict[str, Any] | None = None,
) -> ExportIntegration:
    _require_export_provider(provider)
    cred_source = oauth_code or api_token
    defaults: dict[str, Any] = {
        "status": ExportIntegration.Status.ACTIVE,
        "last_error_code": None,
    }
    if auto_sync_enabled is not None:
        defaults["auto_sync_enabled"] = auto_sync_enabled
    if config is not None:
        defaults["config_json"] = config
    if cred_source:
        defaults["encrypted_credentials"] = hashlib.sha256(cred_source.encode("utf-8")).digest()

    integration, _ = ExportIntegration.objects.update_or_create(
        user=user,
        provider=provider,
        defaults=defaults,
    )
    return integration


def disconnect_export_integration(*, user: UserProfile, provider: str) -> None:
    _require_export_provider(provider)
    integration = ExportIntegration.objects.filter(user=user, provider=provider).first()
    if integration is not None:
        integration.encrypted_credentials = None
        integration.auto_sync_enabled = False
        integration.status = ExportIntegration.Status.REVOKED
        integration.save(update_fields=["encrypted_credentials", "auto_sync_enabled", "status"])


def trigger_export_sync(
    *, user: UserProfile, provider: str, library_item_ids: list[UUID] | None = None
) -> dict[str, Any]:
    _require_export_provider(provider)
    integration = ExportIntegration.objects.filter(
        user=user, provider=provider, status=ExportIntegration.Status.ACTIVE
    ).first()
    if integration is None:
        raise ValueError(f"Export integration '{provider}' is not active.")

    qs = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(user=user)
    )
    if library_item_ids:
        qs = qs.filter(id__in=library_item_ids)

    items = list(qs)
    job_id = uuid4()
    now = timezone.now()
    delivery_logs: list[ExportDeliveryLog] = []
    for item in items:
        bundle = {
            "title": item.article.title,
            "url": item.article.canonical_url,
            "source_domain": item.article.source_domain,
            "authors": list(item.article.authors or []),
            "tags": list(item.tags or []),
            "highlights": [],
            "notes": [{"body": item.note}] if item.note else [],
        }
        formatted = format_export_payload(provider, bundle)
        content_hash = hashlib.sha256(
            json.dumps(formatted, sort_keys=True, ensure_ascii=False).encode("utf-8")
        ).hexdigest()
        delivery_logs.append(
            ExportDeliveryLog(
                integration=integration,
                entity_type="library_item",
                entity_id=item.id,
                content_hash=content_hash,
                external_id=f"{provider}:{item.id}",
                status="synced",
                synced_at=now,
            )
        )

    if delivery_logs:
        ExportDeliveryLog.objects.bulk_create(
            delivery_logs,
            batch_size=500,
            update_conflicts=True,
            unique_fields=["integration", "entity_type", "entity_id"],
            update_fields=["content_hash", "external_id", "status", "synced_at"],
        )

    integration.last_synced_at = now
    integration.save(update_fields=["last_synced_at", "updated_at"])
    return {"job_id": job_id, "status": "queued"}


# ---------------------------------------------------------------------------
# 5. Pro-Gated AI Dual-Host Podcast
# ---------------------------------------------------------------------------


class ProEntitlementRequiredError(PermissionError):
    """Raised when a non-Pro user attempts to generate an AI Dual-Host Podcast."""


class AiPodcastQuotaExceededError(RuntimeError):
    """Raised when a Pro user exceeds the monthly AI Dual-Host Podcast quota."""


def create_ai_podcast_episode(
    *,
    user: UserProfile,
    article_id: UUID,
    target_language: str,
    idempotency_key: str,
) -> AiPodcastEpisode:
    if not has_pro_membership(user):
        raise ProEntitlementRequiredError("Pro entitlement is required for AI Dual-Host Podcasts.")

    existing = AiPodcastEpisode.objects.filter(user=user, idempotency_key=idempotency_key).first()
    if existing is not None:
        return existing

    month_start = timezone.now().replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    monthly_count = AiPodcastEpisode.objects.filter(
        user=user, created_at__gte=month_start
    ).count()
    if monthly_count >= AI_PODCAST_MONTHLY_LIMIT:
        raise AiPodcastQuotaExceededError("Monthly AI Dual-Host Podcast quota exceeded.")

    article = CanonicalArticle.objects.filter(id=article_id).first()
    if article is None:
        raise ValueError("Article not found.")

    ep_id = uuid4()
    return AiPodcastEpisode.objects.create(
        id=ep_id,
        user=user,
        article=article,
        target_language=target_language,
        status=AiPodcastEpisode.Status.QUEUED,
        disclosure_label=AI_PODCAST_DISCLOSURE_LABEL,
        r2_audio_key=f"private/{user.id}/ai-podcasts/{ep_id}.m4a",
        r2_script_key=f"private/{user.id}/ai-podcasts/{ep_id}-script.json",
        idempotency_key=idempotency_key,
    )


def serialize_ai_podcast(ep: AiPodcastEpisode) -> dict[str, Any]:
    signed_audio = (
        document_binary_store.build_signed_url(ep.r2_audio_key)
        if ep.status == AiPodcastEpisode.Status.READY and ep.r2_audio_key
        else None
    )
    signed_script = (
        document_binary_store.build_signed_url(ep.r2_script_key)
        if ep.status == AiPodcastEpisode.Status.READY and ep.r2_script_key
        else None
    )
    return {
        "id": ep.id,
        "article_id": ep.article_id,
        "target_language": ep.target_language,
        "status": ep.status,
        "disclosure_label": ep.disclosure_label,
        "signed_audio_url": signed_audio,
        "signed_script_url": signed_script,
        "duration_seconds": ep.duration_seconds,
        "created_at": ep.created_at,
    }
