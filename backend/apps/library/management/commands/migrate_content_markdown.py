"""Zero-network, zero-AI historical migration command: canonical `json_v1` -> `markdown_v1`.

Supports:
  --inventory-only      Read-only PG + R2 inventory and dependent locator audit
  --dry-run             In-memory conversion + markdown-it-py round-trip parity check (0 writes)
  --apply               Deterministic R2 write + SHA-256 read-back + atomic PG/ledger update
  --verify              Re-read migrated R2 Markdown + sidecar and verify 100% parity vs source
  --rollback --run-id   Atomically restore `content_format="json_v1"` without deleting assets

Strictly blocks all outbound HTTP (`httpx`, `urllib.request`) and AI Gateway calls at runtime.
"""

from __future__ import annotations

import json
import time
import urllib.request
from contextlib import AbstractContextManager
from typing import Any
from uuid import UUID, uuid4

import httpx
from django.core.management.base import BaseCommand, CommandError
from django.db import connection, transaction
from django.db.models import Count

from apps.core.ai_gateway import CloudflareAIGatewayClient
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_JSON_V1,
    CONTENT_FORMAT_MARKDOWN_V1,
    convert_v1_blocks_to_markdown,
    convert_v1_translation_to_markdown,
    parse_markdown_to_canonical_document,
    parse_translated_markdown_document,
    sha256_text,
    verify_round_trip_parity,
)
from apps.library.models import CanonicalArticle, ContentMigrationLedger, LibraryItem
from apps.library.storage import (
    build_r2_markdown_key,
    build_r2_sidecar_key,
    build_r2_translation_markdown_key,
    build_r2_translation_sidecar_key,
    compute_sha256_text,
    content_store,
)
from apps.translation.models import TranslationArtifact


class OutboundNetworkBlockedError(RuntimeError):
    """Raised if any code attempts outbound HTTP scraping or AI provider calls during migration."""


class OutboundNetworkGuard(AbstractContextManager["OutboundNetworkGuard"]):
    """Runtime guard blocking outbound HTTP (`httpx`, `urllib`) and AI Gateway calls."""

    def __init__(self) -> None:
        self._orig_httpx_send: Any = None
        self._orig_httpx_async_send: Any = None
        self._orig_urlopen: Any = None
        self._orig_opener_open: Any = None
        self._orig_ai_chat: Any = None
        self._orig_ai_chat_json: Any = None
        self._orig_ai_vertex: Any = None

    @staticmethod
    def _deny(*args: Any, **kwargs: Any) -> Any:
        raise OutboundNetworkBlockedError(
            "Historical content migration strictly forbids outbound HTTP or AI provider calls."
        )

    def __enter__(self) -> OutboundNetworkGuard:
        self._orig_httpx_send = httpx.Client.send
        self._orig_httpx_async_send = httpx.AsyncClient.send
        self._orig_urlopen = urllib.request.urlopen
        self._orig_opener_open = urllib.request.OpenerDirector.open
        self._orig_ai_chat = CloudflareAIGatewayClient.chat_completions
        self._orig_ai_chat_json = CloudflareAIGatewayClient.chat_json
        self._orig_ai_vertex = CloudflareAIGatewayClient.vertex_generate_json

        httpx.Client.send = self._deny  # type: ignore[method-assign]
        httpx.AsyncClient.send = self._deny  # type: ignore[method-assign]
        urllib.request.urlopen = self._deny  # type: ignore[assignment]
        urllib.request.OpenerDirector.open = self._deny  # type: ignore[method-assign]
        CloudflareAIGatewayClient.chat_completions = self._deny  # type: ignore[method-assign]
        CloudflareAIGatewayClient.chat_json = self._deny  # type: ignore[method-assign]
        CloudflareAIGatewayClient.vertex_generate_json = self._deny  # type: ignore[method-assign]
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._orig_httpx_send is not None:
            httpx.Client.send = self._orig_httpx_send  # type: ignore[method-assign]
        if self._orig_httpx_async_send is not None:
            httpx.AsyncClient.send = self._orig_httpx_async_send  # type: ignore[method-assign]
        if self._orig_urlopen is not None:
            urllib.request.urlopen = self._orig_urlopen
        if self._orig_opener_open is not None:
            urllib.request.OpenerDirector.open = self._orig_opener_open  # type: ignore[method-assign]
        if self._orig_ai_chat is not None:
            CloudflareAIGatewayClient.chat_completions = self._orig_ai_chat  # type: ignore[method-assign]
        if self._orig_ai_chat_json is not None:
            CloudflareAIGatewayClient.chat_json = self._orig_ai_chat_json  # type: ignore[method-assign]
        if self._orig_ai_vertex is not None:
            CloudflareAIGatewayClient.vertex_generate_json = self._orig_ai_vertex  # type: ignore[method-assign]


def _canonical_json_sha256(payload: Any) -> str:
    return sha256_text(json.dumps(payload, sort_keys=True, ensure_ascii=False))


def _load_v1_article_source(article: CanonicalArticle) -> tuple[list[dict[str, Any]] | None, str, str]:
    """Read untouched v1 source blocks from R2 `v{N}.json` or PG `content_json`."""
    raw: dict[str, Any] | None = None
    source_key = ""
    if article.r2_content_key:
        raw = content_store.get_json(article.r2_content_key)
        if raw is not None:
            source_key = article.r2_content_key
    if raw is None and article.content_json:
        raw = article.content_json
        source_key = article.r2_content_key or "pg:content_json"
    if raw is None:
        return None, "", ""
    raw_blocks = list(raw.get("blocks") or [])
    normalized: list[dict[str, Any]] = []
    for idx, blk in enumerate(raw_blocks):
        if not isinstance(blk, dict):
            continue
        item = dict(blk)
        if item.get("position") is None:
            item["position"] = idx
        normalized.append(item)
    return normalized, source_key, _canonical_json_sha256(raw)


def _load_v1_translation_source(
    artifact: TranslationArtifact,
) -> tuple[list[dict[str, Any]] | None, str, str]:
    """Read untouched v1 translated blocks from R2 `r2_translation_key` or DB segments."""
    raw: dict[str, Any] | None = None
    source_key = ""
    if artifact.r2_translation_key:
        raw = content_store.get_json(artifact.r2_translation_key)
        if raw is not None:
            source_key = artifact.r2_translation_key
    if raw is not None and raw.get("blocks"):
        blocks = list(raw["blocks"])
        return blocks, source_key, _canonical_json_sha256(raw)

    seg_blocks: list[dict[str, Any]] = []
    for seg in artifact.segments.all().order_by("segment_index"):
        seg_blocks.extend(seg.translated_blocks or [])
    if seg_blocks:
        return seg_blocks, artifact.r2_translation_key or "pg:translation_segment", _canonical_json_sha256(seg_blocks)
    return None, "", ""


def _build_inventory_report(article_id: UUID | None = None) -> dict[str, Any]:
    article_qs = CanonicalArticle.objects.all()
    translation_qs = TranslationArtifact.objects.all()
    if article_id is not None:
        article_qs = article_qs.filter(id=article_id)
        translation_qs = translation_qs.filter(article_id=article_id)

    article_breakdown = list(
        article_qs.values("visibility_zone", "source_type", "access_state", "content_format")
        .annotate(count=Count("id"))
        .order_by("visibility_zone", "source_type", "access_state", "content_format")
    )
    translation_breakdown = list(
        translation_qs.values("visibility_zone", "status", "target_lang", "prompt_version", "content_format")
        .annotate(count=Count("id"))
        .order_by("visibility_zone", "status", "target_lang", "prompt_version")
    )

    existing_tables = set(connection.introspection.table_names())
    dependent_locators: dict[str, int] = {
        "library_items_with_progress_locator": LibraryItem.objects.exclude(
            progress_locator_id__isnull=True
        )
        .exclude(progress_locator_id="")
        .count(),
    }

    optional_counts: list[tuple[str, str, str]] = [
        ("audio_highlights", "apps.audio.models", "Highlight"),
        ("audio_annotation_notes", "apps.audio.models", "AnnotationNote"),
        ("audio_segments", "apps.audio.models", "AudioSegment"),
        ("sync_highlights", "apps.sync.models", "Highlight"),
        ("sync_notes", "apps.sync.models", "Note"),
        ("listening_progress", "apps.sync.models", "ListeningProgress"),
        ("co_reader_messages", "apps.ai_companion.models", "CoReaderMessage"),
        ("extended_documents", "apps.extended.models", "ExtendedDocument"),
    ]
    for label, mod_path, cls_name in optional_counts:
        try:
            mod = __import__(mod_path, fromlist=[cls_name])
            model_cls = getattr(mod, cls_name)
            if model_cls._meta.db_table in existing_tables:
                dependent_locators[label] = model_cls.objects.count()
        except Exception:
            continue

    r2_prefixes = {
        "public-catalog/": len(content_store.list_prefix("public-catalog/")),
        "public-translations/": len(content_store.list_prefix("public-translations/")),
        "private/": len(content_store.list_prefix("private/")),
    }

    exceptions: list[dict[str, Any]] = []
    for article in (
        article_qs.exclude(content_format=CONTENT_FORMAT_MARKDOWN_V1)
        .exclude(r2_content_key__isnull=True)
        .exclude(r2_content_key="")
        .order_by("id")
    ):
        src_blocks, _, _ = _load_v1_article_source(article)
        if src_blocks is None:
            exceptions.append(
                {
                    "entity_kind": "article",
                    "entity_id": str(article.id),
                    "visibility_zone": article.visibility_zone,
                    "source_r2_key": article.r2_content_key or "",
                    "reason": "missing_v1_article_source",
                }
            )

    for artifact in (
        translation_qs.exclude(content_format=CONTENT_FORMAT_MARKDOWN_V1)
        .select_related("article")
        .order_by("id")
    ):
        tr_blocks, _, _ = _load_v1_translation_source(artifact)
        if tr_blocks is None:
            exceptions.append(
                {
                    "entity_kind": "translation",
                    "entity_id": str(artifact.id),
                    "article_id": str(artifact.article_id),
                    "visibility_zone": artifact.visibility_zone,
                    "target_lang": artifact.target_lang,
                    "prompt_version": artifact.prompt_version,
                    "status": artifact.status,
                    "source_r2_key": artifact.r2_translation_key or "",
                    "reason": (
                        "missing_v1_translation_source"
                        if (artifact.r2_translation_key or artifact.status == TranslationArtifact.Status.COMPLETED)
                        else "metadata_only_translation"
                    ),
                }
            )

    return {
        "mode": "inventory_only",
        "storage_backend": content_store.backend_mode,
        "r2_enabled": content_store.is_r2_enabled,
        "articles_total": article_qs.count(),
        "articles_with_r2_content_key": article_qs.exclude(r2_content_key__isnull=True)
        .exclude(r2_content_key="")
        .count(),
        "articles_with_content_json": article_qs.exclude(content_json__isnull=True).count(),
        "articles_with_markdown": article_qs.filter(
            content_format=CONTENT_FORMAT_MARKDOWN_V1
        ).count(),
        "article_breakdown": article_breakdown,
        "translations_total": translation_qs.count(),
        "translations_with_markdown": translation_qs.filter(
            content_format=CONTENT_FORMAT_MARKDOWN_V1
        ).count(),
        "translation_breakdown": translation_breakdown,
        "dependent_locators": dependent_locators,
        "r2_object_counts": r2_prefixes,
        "exceptions": exceptions,
    }


def _verify_translation_round_trip(
    source_tr_blocks: list[dict[str, Any]],
    converted_doc: dict[str, Any],
) -> dict[str, Any]:
    reparsed = parse_translated_markdown_document(
        converted_doc["markdown_body"], sidecar=converted_doc["sidecar"]
    )
    reparsed_blocks = reparsed["blocks"]
    sidecar_has_plain_text = any(
        "plain_text" in sb
        for sb in (converted_doc.get("sidecar") or {}).get("blocks") or []
        if isinstance(sb, dict)
    )
    mismatches: list[dict[str, Any]] = []
    if len(source_tr_blocks) != len(reparsed_blocks):
        mismatches.append(
            {
                "kind": "block_count_mismatch",
                "before": len(source_tr_blocks),
                "after": len(reparsed_blocks),
            }
        )
    else:
        for idx, (src, dst) in enumerate(zip(source_tr_blocks, reparsed_blocks, strict=True)):
            if str(src.get("locator_id") or "") != str(dst.get("locator_id") or ""):
                mismatches.append(
                    {
                        "kind": "locator_mismatch",
                        "position": idx,
                        "before": src.get("locator_id"),
                        "after": dst.get("locator_id"),
                    }
                )
            if src.get("translated_text") is None and dst.get("translated_text") is not None:
                mismatches.append({"kind": "null_text_mismatch", "position": idx})
            if bool(src.get("is_passthrough", False)) != bool(dst.get("is_passthrough", False)):
                mismatches.append({"kind": "passthrough_mismatch", "position": idx})
    if sidecar_has_plain_text:
        mismatches.append({"kind": "sidecar_contains_duplicate_plain_text"})
    return {
        "ok": len(mismatches) == 0,
        "locator_count_before": len(source_tr_blocks),
        "locator_count_after": len(reparsed_blocks),
        "content_sha256": reparsed["content_sha256"],
        "mismatches": mismatches,
    }


class Command(BaseCommand):
    help = (
        "Deterministic, zero-network, zero-AI historical migration from canonical json_v1 to "
        "markdown_v1 + minimal sidecar with round-trip verification and atomic rollback."
    )

    def add_arguments(self, parser: Any) -> None:
        mode = parser.add_mutually_exclusive_group(required=True)
        mode.add_argument(
            "--inventory-only",
            action="store_true",
            help="Read-only PG + R2 inventory and dependent locator audit.",
        )
        mode.add_argument(
            "--dry-run",
            action="store_true",
            help="Run in-memory conversion and round-trip parity verification without writes.",
        )
        mode.add_argument(
            "--apply",
            action="store_true",
            help="Write Markdown + sidecar to R2, verify SHA-256 read-back, and update PG/ledger.",
        )
        mode.add_argument(
            "--verify",
            action="store_true",
            help="Re-read migrated R2 Markdown + sidecar and verify 100% parity against source.",
        )
        mode.add_argument(
            "--rollback",
            action="store_true",
            help="Atomically revert PG content_format pointers to json_v1 for --run-id.",
        )

        parser.add_argument("--run-id", type=str, default=None, help="Migration run identifier.")
        parser.add_argument(
            "--article-id", type=str, default=None, help="Canary UUID for a single CanonicalArticle."
        )
        parser.add_argument(
            "--resume-after-id",
            type=str,
            default=None,
            help="Resume cursor pagination strictly after this entity UUID.",
        )
        parser.add_argument(
            "--batch-size", type=int, default=50, help="Cursor page batch size (default: 50)."
        )
        parser.add_argument(
            "--rate-limit-rps",
            type=float,
            default=0.0,
            help="Optional max items/sec rate limit (0 = unlimited).",
        )
        parser.add_argument(
            "--allow-local-r2",
            action="store_true",
            help=(
                "Explicitly allow --apply against non-SQLite databases without Cloudflare R2 S3 "
                "credentials (unsafe for production; writes to LOCAL_R2_DIR/memory only)."
            ),
        )

    def _pace(self, rate_limit_rps: float) -> None:
        if rate_limit_rps > 0:
            time.sleep(1.0 / rate_limit_rps)

    def _parse_uuid_arg(self, raw: str | None, flag: str) -> UUID | None:
        if not raw:
            return None
        try:
            return UUID(raw)
        except ValueError as exc:
            raise CommandError(f"Invalid UUID for {flag}: {raw}") from exc

    def handle(self, *args: Any, **options: Any) -> None:
        article_id = self._parse_uuid_arg(options.get("article_id"), "--article-id")
        resume_after_id = self._parse_uuid_arg(options.get("resume_after_id"), "--resume-after-id")
        batch_size = max(1, int(options.get("batch_size") or 50))
        rate_limit_rps = float(options.get("rate_limit_rps") or 0.0)
        run_id = options.get("run_id")

        with OutboundNetworkGuard():
            if options["inventory_only"]:
                report = _build_inventory_report(article_id=article_id)
                self.stdout.write(json.dumps(report, indent=2, default=str))
                return

            if options["rollback"]:
                if not run_id:
                    raise CommandError("--rollback requires --run-id <id>.")
                report = self._run_rollback(run_id=run_id)
                self.stdout.write(json.dumps(report, indent=2, default=str))
                return

            if options["verify"]:
                report = self._run_verify(
                    article_id=article_id,
                    resume_after_id=resume_after_id,
                    batch_size=batch_size,
                    rate_limit_rps=rate_limit_rps,
                )
                self.stdout.write(json.dumps(report, indent=2, default=str))
                if report["failed"] > 0:
                    raise CommandError(
                        f"Verification failed for {report['failed']} migrated entity(s)."
                    )
                return

            is_apply = bool(options["apply"])
            if (
                is_apply
                and connection.vendor != "sqlite"
                and not content_store.is_r2_enabled
                and not options.get("allow_local_r2")
            ):
                raise CommandError(
                    "Refusing --apply on non-SQLite database without Cloudflare R2 S3 credentials "
                    f"(storage_backend={content_store.backend_mode}). Configure "
                    "CLOUDFLARE_R2_ENDPOINT, CLOUDFLARE_R2_ACCESS_KEY_ID, and "
                    "CLOUDFLARE_R2_SECRET_ACCESS_KEY (or pass --allow-local-r2 strictly for "
                    "non-production testing)."
                )
            effective_run_id = run_id or f"mdmig-{uuid4().hex[:12]}"
            report = self._run_migrate(
                run_id=effective_run_id,
                apply=is_apply,
                article_id=article_id,
                resume_after_id=resume_after_id,
                batch_size=batch_size,
                rate_limit_rps=rate_limit_rps,
            )
            self.stdout.write(json.dumps(report, indent=2, default=str))

    def _iter_articles(
        self,
        *,
        article_id: UUID | None,
        resume_after_id: UUID | None,
        batch_size: int,
    ):
        qs = CanonicalArticle.objects.all().order_by("id")
        if article_id is not None:
            qs = qs.filter(id=article_id)
        last_id = resume_after_id
        while True:
            page_qs = qs.filter(id__gt=last_id) if last_id is not None else qs
            batch = list(page_qs[:batch_size])
            if not batch:
                break
            yield from batch
            last_id = batch[-1].id

    def _iter_translations(
        self,
        *,
        article_id: UUID | None,
        resume_after_id: UUID | None,
        batch_size: int,
    ):
        qs = TranslationArtifact.objects.select_related("article").all().order_by("id")
        if article_id is not None:
            qs = qs.filter(article_id=article_id)
        last_id = resume_after_id
        while True:
            page_qs = qs.filter(id__gt=last_id) if last_id is not None else qs
            batch = list(page_qs[:batch_size])
            if not batch:
                break
            yield from batch
            last_id = batch[-1].id

    def _is_native_article_markdown_valid(self, article: CanonicalArticle) -> bool:
        """Return True if an article already stored as `markdown_v1` has intact R2 artifacts & SHA-256."""
        if (
            article.content_format != CONTENT_FORMAT_MARKDOWN_V1
            or not article.r2_markdown_key
            or not article.r2_sidecar_key
        ):
            return False
        md_text = content_store.get_text(article.r2_markdown_key)
        sc_json = content_store.get_json(article.r2_sidecar_key)
        if md_text is None or not isinstance(sc_json, dict):
            return False
        if article.content_sha256 and compute_sha256_text(md_text) != article.content_sha256:
            return False
        return True

    def _is_native_translation_markdown_valid(self, artifact: TranslationArtifact) -> bool:
        """Return True if a translation already stored as `markdown_v1` has intact R2 artifacts & SHA-256."""
        if (
            artifact.content_format != CONTENT_FORMAT_MARKDOWN_V1
            or not artifact.r2_markdown_key
            or not artifact.r2_sidecar_key
        ):
            return False
        md_text = content_store.get_text(artifact.r2_markdown_key)
        sc_json = content_store.get_json(artifact.r2_sidecar_key)
        if md_text is None or not isinstance(sc_json, dict):
            return False
        if artifact.translation_sha256 and compute_sha256_text(md_text) != artifact.translation_sha256:
            return False
        return True

    def _is_article_already_verified(self, article: CanonicalArticle, source_sha: str) -> bool:
        if (
            article.content_format != CONTENT_FORMAT_MARKDOWN_V1
            or not article.r2_markdown_key
            or not article.r2_sidecar_key
        ):
            return False
        prior = (
            ContentMigrationLedger.objects.filter(
                entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
                entity_id=article.id,
                status=ContentMigrationLedger.Status.VERIFIED,
                source_sha256=source_sha,
            )
            .order_by("-updated_at")
            .first()
        )
        if prior is None:
            return False
        md_text = content_store.get_text(article.r2_markdown_key)
        sc_text = content_store.get_text(article.r2_sidecar_key)
        return (
            md_text is not None
            and sc_text is not None
            and compute_sha256_text(md_text) == prior.target_md_sha256
            and compute_sha256_text(sc_text) == prior.target_sidecar_sha256
        )

    def _is_translation_already_verified(
        self, artifact: TranslationArtifact, source_sha: str
    ) -> bool:
        if (
            artifact.content_format != CONTENT_FORMAT_MARKDOWN_V1
            or not artifact.r2_markdown_key
            or not artifact.r2_sidecar_key
        ):
            return False
        prior = (
            ContentMigrationLedger.objects.filter(
                entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
                entity_id=artifact.id,
                status=ContentMigrationLedger.Status.VERIFIED,
                source_sha256=source_sha,
            )
            .order_by("-updated_at")
            .first()
        )
        if prior is None:
            return False
        md_text = content_store.get_text(artifact.r2_markdown_key)
        sc_text = content_store.get_text(artifact.r2_sidecar_key)
        return (
            md_text is not None
            and sc_text is not None
            and compute_sha256_text(md_text) == prior.target_md_sha256
            and compute_sha256_text(sc_text) == prior.target_sidecar_sha256
        )

    def _run_migrate(
        self,
        *,
        run_id: str,
        apply: bool,
        article_id: UUID | None,
        resume_after_id: UUID | None,
        batch_size: int,
        rate_limit_rps: float,
    ) -> dict[str, Any]:
        counts = {
            "articles_migrated": 0,
            "articles_already_verified": 0,
            "articles_skipped_metadata_only": 0,
            "articles_failed": 0,
            "translations_migrated": 0,
            "translations_already_verified": 0,
            "translations_skipped_metadata_only": 0,
            "translations_failed": 0,
        }
        failures: list[dict[str, Any]] = []
        exceptions: list[dict[str, Any]] = []

        for article in self._iter_articles(
            article_id=article_id,
            resume_after_id=resume_after_id,
            batch_size=batch_size,
        ):
            self._pace(rate_limit_rps)
            if self._is_native_article_markdown_valid(article):
                counts["articles_already_verified"] += 1
                continue
            source_blocks, source_key, source_sha = _load_v1_article_source(article)
            if source_blocks is None:
                counts["articles_skipped_metadata_only"] += 1
                missing_pointer = bool(article.r2_content_key)
                skip_reason = "missing_v1_article_source" if missing_pointer else ""
                if missing_pointer:
                    exceptions.append(
                        {
                            "entity_kind": "article",
                            "entity_id": str(article.id),
                            "visibility_zone": article.visibility_zone,
                            "source_r2_key": article.r2_content_key or "",
                            "reason": skip_reason,
                        }
                    )
                if apply:
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
                        entity_id=article.id,
                        defaults={
                            "visibility_zone": article.visibility_zone,
                            "owner_user_id": article.owner_user_id,
                            "content_version": article.content_version,
                            "source_r2_key": article.r2_content_key or "",
                            "source_sha256": "",
                            "status": ContentMigrationLedger.Status.SKIPPED_METADATA_ONLY,
                            "locator_count_before": 0,
                            "locator_count_after": 0,
                            "locator_parity_ok": not bool(skip_reason),
                            "loss_report_json": (
                                {"reason": skip_reason} if skip_reason else {}
                            ),
                            "rollback_pointer_json": {
                                "content_format": article.content_format,
                                "r2_content_key": article.r2_content_key or "",
                            },
                            "error_code": skip_reason[:64],
                        },
                    )
                continue

            if self._is_article_already_verified(article, source_sha):
                counts["articles_already_verified"] += 1
                continue

            rollback_pointer = {
                "content_format": article.content_format,
                "r2_content_key": article.r2_content_key or "",
                "r2_markdown_key": article.r2_markdown_key or "",
                "r2_sidecar_key": article.r2_sidecar_key or "",
                "content_sha256": article.content_sha256 or "",
            }

            try:
                converted = convert_v1_blocks_to_markdown(source_blocks)
                parity = verify_round_trip_parity(source_blocks, converted)
                if not parity["ok"]:
                    counts["articles_failed"] += 1
                    failures.append(
                        {"entity_kind": "article", "entity_id": str(article.id), "parity": parity}
                    )
                    if apply:
                        ContentMigrationLedger.objects.update_or_create(
                            run_id=run_id,
                            entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
                            entity_id=article.id,
                            defaults={
                                "visibility_zone": article.visibility_zone,
                                "owner_user_id": article.owner_user_id,
                                "content_version": article.content_version,
                                "source_r2_key": source_key,
                                "source_sha256": source_sha,
                                "status": ContentMigrationLedger.Status.FAILED,
                                "locator_count_before": parity["locator_count_before"],
                                "locator_count_after": parity["locator_count_after"],
                                "locator_parity_ok": False,
                                "loss_report_json": {"mismatches": parity["mismatches"]},
                                "rollback_pointer_json": rollback_pointer,
                                "error_code": "round_trip_parity_failed",
                            },
                        )
                    continue

                if not apply:
                    counts["articles_migrated"] += 1
                    continue

                md_key = build_r2_markdown_key(
                    article_id=article.id,
                    content_version=article.content_version,
                    visibility_zone=article.visibility_zone,
                    owner_user_id=article.owner_user_id,
                )
                sidecar_key = build_r2_sidecar_key(
                    article_id=article.id,
                    content_version=article.content_version,
                    visibility_zone=article.visibility_zone,
                    owner_user_id=article.owner_user_id,
                )
                md_sha = content_store.put_text(
                    md_key,
                    converted["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                )
                sc_sha = content_store.put_json(sidecar_key, converted["sidecar"])

                # SHA-256 read-back verification before flipping PG read pointer
                rb_md = content_store.get_text(md_key)
                rb_sc = content_store.get_text(sidecar_key)
                if (
                    rb_md is None
                    or rb_sc is None
                    or compute_sha256_text(rb_md) != md_sha
                    or compute_sha256_text(rb_sc) != sc_sha
                ):
                    raise OSError("r2_readback_checksum_mismatch")

                with transaction.atomic():
                    article.content_format = CONTENT_FORMAT_MARKDOWN_V1
                    article.r2_markdown_key = md_key
                    article.r2_sidecar_key = sidecar_key
                    article.content_sha256 = md_sha
                    article.save(
                        update_fields=[
                            "content_format",
                            "r2_markdown_key",
                            "r2_sidecar_key",
                            "content_sha256",
                            "updated_at",
                        ]
                    )
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
                        entity_id=article.id,
                        defaults={
                            "visibility_zone": article.visibility_zone,
                            "owner_user_id": article.owner_user_id,
                            "content_version": article.content_version,
                            "source_r2_key": source_key,
                            "source_sha256": source_sha,
                            "target_md_key": md_key,
                            "target_sidecar_key": sidecar_key,
                            "target_md_sha256": md_sha,
                            "target_sidecar_sha256": sc_sha,
                            "status": ContentMigrationLedger.Status.VERIFIED,
                            "locator_count_before": parity["locator_count_before"],
                            "locator_count_after": parity["locator_count_after"],
                            "locator_parity_ok": True,
                            "loss_report_json": {},
                            "rollback_pointer_json": rollback_pointer,
                            "error_code": "",
                        },
                    )
                counts["articles_migrated"] += 1
            except OutboundNetworkBlockedError:
                raise
            except Exception as exc:
                counts["articles_failed"] += 1
                failures.append(
                    {"entity_kind": "article", "entity_id": str(article.id), "error": str(exc)}
                )
                if apply:
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
                        entity_id=article.id,
                        defaults={
                            "visibility_zone": article.visibility_zone,
                            "owner_user_id": article.owner_user_id,
                            "content_version": article.content_version,
                            "source_r2_key": source_key,
                            "source_sha256": source_sha,
                            "status": ContentMigrationLedger.Status.FAILED,
                            "locator_count_before": len(source_blocks),
                            "locator_count_after": 0,
                            "locator_parity_ok": False,
                            "loss_report_json": {"error": str(exc)},
                            "rollback_pointer_json": rollback_pointer,
                            "error_code": type(exc).__name__[:64],
                        },
                    )

        # Migrate TranslationArtifacts
        for artifact in self._iter_translations(
            article_id=article_id,
            resume_after_id=resume_after_id if article_id is None else None,
            batch_size=batch_size,
        ):
            self._pace(rate_limit_rps)
            if self._is_native_translation_markdown_valid(artifact):
                counts["translations_already_verified"] += 1
                continue
            tr_blocks, source_key, source_sha = _load_v1_translation_source(artifact)
            if tr_blocks is None:
                counts["translations_skipped_metadata_only"] += 1
                skip_reason = (
                    "missing_v1_translation_source"
                    if (
                        artifact.r2_translation_key
                        or artifact.status == TranslationArtifact.Status.COMPLETED
                    )
                    else "metadata_only_translation"
                )
                exceptions.append(
                    {
                        "entity_kind": "translation",
                        "entity_id": str(artifact.id),
                        "article_id": str(artifact.article_id),
                        "visibility_zone": artifact.visibility_zone,
                        "target_lang": artifact.target_lang,
                        "prompt_version": artifact.prompt_version,
                        "status": artifact.status,
                        "source_r2_key": artifact.r2_translation_key or "",
                        "reason": skip_reason,
                    }
                )
                if apply:
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
                        entity_id=artifact.id,
                        defaults={
                            "visibility_zone": artifact.visibility_zone,
                            "owner_user_id": artifact.owner_user_id,
                            "content_version": artifact.content_version,
                            "source_r2_key": artifact.r2_translation_key or "",
                            "source_sha256": "",
                            "status": ContentMigrationLedger.Status.SKIPPED_METADATA_ONLY,
                            "locator_count_before": 0,
                            "locator_count_after": 0,
                            "locator_parity_ok": skip_reason != "missing_v1_translation_source",
                            "loss_report_json": {
                                "reason": skip_reason,
                                "article_id": str(artifact.article_id),
                                "target_lang": artifact.target_lang,
                                "prompt_version": artifact.prompt_version,
                            },
                            "rollback_pointer_json": {
                                "content_format": artifact.content_format,
                                "r2_translation_key": artifact.r2_translation_key or "",
                            },
                            "error_code": skip_reason[:64],
                        },
                    )
                continue

            if self._is_translation_already_verified(artifact, source_sha):
                counts["translations_already_verified"] += 1
                continue

            rollback_pointer = {
                "content_format": artifact.content_format,
                "r2_translation_key": artifact.r2_translation_key or "",
                "r2_markdown_key": artifact.r2_markdown_key or "",
                "r2_sidecar_key": artifact.r2_sidecar_key or "",
                "translation_sha256": artifact.translation_sha256 or "",
            }

            try:
                src_article_blocks, _, _ = _load_v1_article_source(artifact.article)
                converted = convert_v1_translation_to_markdown(
                    tr_blocks, source_blocks=src_article_blocks
                )
                parity = _verify_translation_round_trip(tr_blocks, converted)
                if not parity["ok"]:
                    counts["translations_failed"] += 1
                    failures.append(
                        {
                            "entity_kind": "translation",
                            "entity_id": str(artifact.id),
                            "parity": parity,
                        }
                    )
                    if apply:
                        ContentMigrationLedger.objects.update_or_create(
                            run_id=run_id,
                            entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
                            entity_id=artifact.id,
                            defaults={
                                "visibility_zone": artifact.visibility_zone,
                                "owner_user_id": artifact.owner_user_id,
                                "content_version": artifact.content_version,
                                "source_r2_key": source_key,
                                "source_sha256": source_sha,
                                "status": ContentMigrationLedger.Status.FAILED,
                                "locator_count_before": parity["locator_count_before"],
                                "locator_count_after": parity["locator_count_after"],
                                "locator_parity_ok": False,
                                "loss_report_json": {"mismatches": parity["mismatches"]},
                                "rollback_pointer_json": rollback_pointer,
                                "error_code": "round_trip_parity_failed",
                            },
                        )
                    continue

                if not apply:
                    counts["translations_migrated"] += 1
                    continue

                md_key = build_r2_translation_markdown_key(
                    article_id=artifact.article_id,
                    content_version=artifact.content_version,
                    target_lang=artifact.target_lang,
                    prompt_version=artifact.prompt_version,
                    visibility_zone=artifact.visibility_zone,
                    owner_user_id=artifact.owner_user_id,
                )
                sidecar_key = build_r2_translation_sidecar_key(
                    article_id=artifact.article_id,
                    content_version=artifact.content_version,
                    target_lang=artifact.target_lang,
                    prompt_version=artifact.prompt_version,
                    visibility_zone=artifact.visibility_zone,
                    owner_user_id=artifact.owner_user_id,
                )
                md_sha = content_store.put_text(
                    md_key,
                    converted["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                )
                sc_sha = content_store.put_json(sidecar_key, converted["sidecar"])

                rb_md = content_store.get_text(md_key)
                rb_sc = content_store.get_text(sidecar_key)
                if (
                    rb_md is None
                    or rb_sc is None
                    or compute_sha256_text(rb_md) != md_sha
                    or compute_sha256_text(rb_sc) != sc_sha
                ):
                    raise OSError("r2_readback_checksum_mismatch")

                with transaction.atomic():
                    artifact.content_format = CONTENT_FORMAT_MARKDOWN_V1
                    artifact.r2_markdown_key = md_key
                    artifact.r2_sidecar_key = sidecar_key
                    artifact.translation_sha256 = md_sha
                    artifact.save(
                        update_fields=[
                            "content_format",
                            "r2_markdown_key",
                            "r2_sidecar_key",
                            "translation_sha256",
                            "updated_at",
                        ]
                    )
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
                        entity_id=artifact.id,
                        defaults={
                            "visibility_zone": artifact.visibility_zone,
                            "owner_user_id": artifact.owner_user_id,
                            "content_version": artifact.content_version,
                            "source_r2_key": source_key,
                            "source_sha256": source_sha,
                            "target_md_key": md_key,
                            "target_sidecar_key": sidecar_key,
                            "target_md_sha256": md_sha,
                            "target_sidecar_sha256": sc_sha,
                            "status": ContentMigrationLedger.Status.VERIFIED,
                            "locator_count_before": parity["locator_count_before"],
                            "locator_count_after": parity["locator_count_after"],
                            "locator_parity_ok": True,
                            "loss_report_json": {},
                            "rollback_pointer_json": rollback_pointer,
                            "error_code": "",
                        },
                    )
                counts["translations_migrated"] += 1
            except OutboundNetworkBlockedError:
                raise
            except Exception as exc:
                counts["translations_failed"] += 1
                failures.append(
                    {
                        "entity_kind": "translation",
                        "entity_id": str(artifact.id),
                        "error": str(exc),
                    }
                )
                if apply:
                    ContentMigrationLedger.objects.update_or_create(
                        run_id=run_id,
                        entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
                        entity_id=artifact.id,
                        defaults={
                            "visibility_zone": artifact.visibility_zone,
                            "owner_user_id": artifact.owner_user_id,
                            "content_version": artifact.content_version,
                            "source_r2_key": source_key,
                            "source_sha256": source_sha,
                            "status": ContentMigrationLedger.Status.FAILED,
                            "locator_count_before": len(tr_blocks),
                            "locator_count_after": 0,
                            "locator_parity_ok": False,
                            "loss_report_json": {"error": str(exc)},
                            "rollback_pointer_json": rollback_pointer,
                            "error_code": type(exc).__name__[:64],
                        },
                    )

        return {
            "mode": "apply" if apply else "dry_run",
            "storage_backend": content_store.backend_mode,
            "r2_enabled": content_store.is_r2_enabled,
            "run_id": run_id,
            **counts,
            "exceptions": exceptions,
            "failures": failures,
        }

    def _run_verify(
        self,
        *,
        article_id: UUID | None,
        resume_after_id: UUID | None,
        batch_size: int,
        rate_limit_rps: float,
    ) -> dict[str, Any]:
        verified = 0
        failed = 0
        failures: list[dict[str, Any]] = []

        for article in self._iter_articles(
            article_id=article_id,
            resume_after_id=resume_after_id,
            batch_size=batch_size,
        ):
            if article.content_format != CONTENT_FORMAT_MARKDOWN_V1:
                continue
            self._pace(rate_limit_rps)
            md_text = (
                content_store.get_text(article.r2_markdown_key) if article.r2_markdown_key else None
            )
            sidecar = (
                content_store.get_json(article.r2_sidecar_key) if article.r2_sidecar_key else None
            )
            if md_text is None or sidecar is None:
                failed += 1
                failures.append(
                    {
                        "entity_kind": "article",
                        "entity_id": str(article.id),
                        "error": "missing_r2_markdown_or_sidecar",
                    }
                )
                continue

            if article.content_sha256 and compute_sha256_text(md_text) != article.content_sha256:
                failed += 1
                failures.append(
                    {
                        "entity_kind": "article",
                        "entity_id": str(article.id),
                        "error": "content_sha256_mismatch",
                    }
                )
                continue

            doc = parse_markdown_to_canonical_document(md_text, sidecar=sidecar)
            source_blocks, _, _ = _load_v1_article_source(article)
            if source_blocks is not None:
                parity = verify_round_trip_parity(source_blocks, doc)
                if not parity["ok"]:
                    failed += 1
                    failures.append(
                        {
                            "entity_kind": "article",
                            "entity_id": str(article.id),
                            "parity": parity,
                        }
                    )
                    continue
            verified += 1

        for artifact in self._iter_translations(
            article_id=article_id,
            resume_after_id=resume_after_id if article_id is None else None,
            batch_size=batch_size,
        ):
            if artifact.content_format != CONTENT_FORMAT_MARKDOWN_V1:
                continue
            self._pace(rate_limit_rps)
            md_text = (
                content_store.get_text(artifact.r2_markdown_key)
                if artifact.r2_markdown_key
                else None
            )
            sidecar = (
                content_store.get_json(artifact.r2_sidecar_key)
                if artifact.r2_sidecar_key
                else None
            )
            if md_text is None or sidecar is None:
                failed += 1
                failures.append(
                    {
                        "entity_kind": "translation",
                        "entity_id": str(artifact.id),
                        "error": "missing_r2_markdown_or_sidecar",
                    }
                )
                continue
            if (
                artifact.translation_sha256
                and compute_sha256_text(md_text) != artifact.translation_sha256
            ):
                failed += 1
                failures.append(
                    {
                        "entity_kind": "translation",
                        "entity_id": str(artifact.id),
                        "error": "translation_sha256_mismatch",
                    }
                )
                continue
            tr_blocks, _, _ = _load_v1_translation_source(artifact)
            if tr_blocks is not None:
                parity = _verify_translation_round_trip(
                    tr_blocks, {"markdown_body": md_text, "sidecar": sidecar}
                )
                if not parity["ok"]:
                    failed += 1
                    failures.append(
                        {
                            "entity_kind": "translation",
                            "entity_id": str(artifact.id),
                            "parity": parity,
                        }
                    )
                    continue
            verified += 1

        return {
            "mode": "verify",
            "verified": verified,
            "failed": failed,
            "failures": failures,
        }

    def _run_rollback(self, *, run_id: str) -> dict[str, Any]:
        entries = list(
            ContentMigrationLedger.objects.filter(
                run_id=run_id,
                status__in=[
                    ContentMigrationLedger.Status.MIGRATED,
                    ContentMigrationLedger.Status.VERIFIED,
                ],
            ).order_by("created_at")
        )
        rolled_back_articles = 0
        rolled_back_translations = 0

        with transaction.atomic():
            for entry in entries:
                pointer = entry.rollback_pointer_json if isinstance(entry.rollback_pointer_json, dict) else {}
                if entry.entity_kind == ContentMigrationLedger.EntityKind.ARTICLE:
                    update_kwargs: dict[str, Any] = {"content_format": CONTENT_FORMAT_JSON_V1}
                    if "content_sha256" in pointer:
                        update_kwargs["content_sha256"] = pointer.get("content_sha256") or ""
                    updated = CanonicalArticle.objects.filter(id=entry.entity_id).update(
                        **update_kwargs
                    )
                    if updated:
                        rolled_back_articles += 1
                elif entry.entity_kind == ContentMigrationLedger.EntityKind.TRANSLATION:
                    update_kwargs = {"content_format": CONTENT_FORMAT_JSON_V1}
                    if "translation_sha256" in pointer:
                        update_kwargs["translation_sha256"] = pointer.get("translation_sha256") or ""
                    updated = TranslationArtifact.objects.filter(id=entry.entity_id).update(
                        **update_kwargs
                    )
                    if updated:
                        rolled_back_translations += 1

                entry.status = ContentMigrationLedger.Status.ROLLED_BACK
                entry.save(update_fields=["status", "updated_at"])

        return {
            "mode": "rollback",
            "run_id": run_id,
            "rolled_back_articles": rolled_back_articles,
            "rolled_back_translations": rolled_back_translations,
            "assets_deleted": 0,
        }
