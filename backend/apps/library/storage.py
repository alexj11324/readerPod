import base64
import hashlib
import json
import os
import re
import sys
import threading
from collections.abc import Iterable, Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from datetime import datetime
from itertools import batched, chain
from pathlib import Path
from typing import Any, NamedTuple
from uuid import UUID

from django.conf import settings
from django.db import transaction

from apps.extraction.markdown_content import (
    CONTENT_FORMAT_JSON_V1,
    CONTENT_FORMAT_MARKDOWN_V1,
    convert_v1_blocks_to_markdown,
    convert_v1_translation_to_markdown,
    parse_markdown_to_canonical_document,
    parse_translated_markdown_document,
)

_R2_ARTICLE_KEY_RE = re.compile(
    r"^(?:public-catalog|private/(?P<owner_id>[^/]+))/(?P<article_id>[^/]+)/v(?P<version>\d+)\.(?:md|sidecar\.json|json)$"
)

_R2_READ_EXECUTOR_LOCK = threading.Lock()
_R2_READ_EXECUTOR: ThreadPoolExecutor | None = None
_R2_READ_EXECUTOR_PID: int | None = None


def _get_r2_read_executor() -> ThreadPoolExecutor:
    """Return a fork-safe shared thread pool for parallel R2 markdown + sidecar fetches."""
    global _R2_READ_EXECUTOR, _R2_READ_EXECUTOR_PID
    pid = os.getpid()
    if _R2_READ_EXECUTOR is not None and _R2_READ_EXECUTOR_PID == pid:
        return _R2_READ_EXECUTOR
    with _R2_READ_EXECUTOR_LOCK:
        if _R2_READ_EXECUTOR is not None and _R2_READ_EXECUTOR_PID == pid:
            return _R2_READ_EXECUTOR
        _R2_READ_EXECUTOR = ThreadPoolExecutor(max_workers=16, thread_name_prefix="r2-read")
        _R2_READ_EXECUTOR_PID = pid
        return _R2_READ_EXECUTOR


class TenantIsolationError(PermissionError):
    """Raised when a Zone C private asset is accessed without matching owner."""


def is_failed_fetch(access_state: str | None, reason: str | None) -> bool:
    """A successful publisher preview can have prose. An HTTP denial cannot."""
    return access_state == "fetch_failed" or (
        access_state == "paywall_preview" and reason in {"paywall_401_403", "http_401", "http_403"}
    )


class ArticleMetadata(NamedTuple):
    title: str
    authors: list[Any]
    published_at: datetime | None
    word_count: int
    detected_language: str


def effective_article_metadata(article: Any, json_ids: set[UUID] | None = None) -> ArticleMetadata:
    """Only a failed document taints the byline and title. A failed request can retain feed metadata."""
    if is_failed_fetch(article.access_state, article.fallback_reason) and (
        article.r2_markdown_key or article.r2_content_key
        or (article.pk in json_ids if json_ids is not None else article.content_json is not None)
    ):
        return ArticleMetadata(article.canonical_url, [], None, 0, "und")
    return ArticleMetadata(
        article.title, article.authors, article.published_at, article.word_count, article.detected_language
    )


def is_storage_read_error(exc: Exception) -> bool:
    """Return True for storage/decode transport failures without eagerly importing botocore."""
    if isinstance(exc, (OSError, ValueError, TypeError)):
        return True
    botocore_exc = sys.modules.get("botocore.exceptions")
    if botocore_exc is not None:
        boto_types = tuple(
            cls
            for cls in (
                getattr(botocore_exc, "BotoCoreError", None),
                getattr(botocore_exc, "ClientError", None),
            )
            if isinstance(cls, type) and issubclass(cls, BaseException)
        )
        if boto_types and isinstance(exc, boto_types):
            return True
    return False


def compute_sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def compute_sha256_text(text: str) -> str:
    return compute_sha256_bytes(text.encode("utf-8"))


def parse_r2_article_key(key: str | None) -> dict[str, Any] | None:
    """Extract canonical `(article_id, content_version, owner_user_id)` from an R2 article object key."""
    if not key:
        return None
    match = _R2_ARTICLE_KEY_RE.match(key)
    if not match:
        return None
    return {
        "article_id": match.group("article_id"),
        "content_version": int(match.group("version")),
        "owner_user_id": match.group("owner_id"),
    }


def _coerce_content_version(raw: Any) -> int:
    if isinstance(raw, bool):
        raise ValueError("Invalid boolean content_version in stored article payload")
    return int(raw)


def _resolve_stored_identity(
    *,
    expected_article_id: str,
    expected_version: int,
    primary_meta: dict[str, Any] | None,
    secondary_meta: dict[str, Any] | None = None,
    explicit_article_id: str | None = None,
    explicit_version: int | None = None,
) -> tuple[str, int]:
    """Return actual `(article_id, content_version)` from stored object keys/metadata, surfacing mismatches."""
    stored_article_id = (
        (primary_meta["article_id"] if primary_meta is not None else None)
        or explicit_article_id
        or (secondary_meta["article_id"] if secondary_meta is not None else None)
        or expected_article_id
    )
    if stored_article_id == expected_article_id and explicit_article_id is not None:
        stored_article_id = explicit_article_id

    if primary_meta is not None:
        stored_version = primary_meta["content_version"]
    elif explicit_version is not None:
        stored_version = explicit_version
    elif secondary_meta is not None:
        stored_version = secondary_meta["content_version"]
    else:
        stored_version = expected_version
    if stored_version == expected_version and explicit_version is not None:
        stored_version = explicit_version

    return stored_article_id, stored_version


def build_r2_content_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C Cloudflare R2 v1 JSON object keys."""
    if visibility_zone == "public":
        return f"public-catalog/{article_id}/v{content_version}.json"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private article requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/v{content_version}.json"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def build_r2_markdown_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C canonical Markdown (`.md`) R2 object keys."""
    if visibility_zone == "public":
        return f"public-catalog/{article_id}/v{content_version}.md"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private article requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/v{content_version}.md"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def build_r2_sidecar_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C minimal Markdown sidecar (`.sidecar.json`) R2 object keys."""
    if visibility_zone == "public":
        return f"public-catalog/{article_id}/v{content_version}.sidecar.json"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private article requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/v{content_version}.sidecar.json"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def build_r2_translation_markdown_key(
    *,
    article_id: UUID | str,
    content_version: int,
    target_lang: str,
    prompt_version: str = "v1",
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C translated Markdown (`.md`) R2 object keys."""
    if visibility_zone == "public":
        return f"public-translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.md"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private translation requires owner_user_id")
        return f"private/{owner_user_id}/translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.md"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def build_r2_translation_sidecar_key(
    *,
    article_id: UUID | str,
    content_version: int,
    target_lang: str,
    prompt_version: str = "v1",
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C translated sidecar (`.sidecar.json`) R2 object keys."""
    if visibility_zone == "public":
        return (
            f"public-translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.sidecar.json"
        )
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private translation requires owner_user_id")
        return (
            f"private/{owner_user_id}/translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.sidecar.json"
        )
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def assert_can_read_article(
    *,
    visibility_zone: str,
    owner_user_id: UUID | str | None,
    requesting_user_id: UUID | str,
) -> None:
    """Enforce Constitution Principle IV: zero cross-tenant Zone C reads."""
    if visibility_zone == "public":
        return
    if not owner_user_id or str(owner_user_id) != str(requesting_user_id):
        raise TenantIsolationError("Unauthorized access to Zone C private article")


@contextmanager
def article_deletions_on_commit() -> Iterator[ExitStack]:
    """A failed purge must not prevent the remaining articles in this action from being attempted."""
    pending = ExitStack()
    yield pending
    transaction.on_commit(pending.close)


class ContentStore:
    """Cloudflare R2 text/Markdown/JSON content store with LOCAL_R2_DIR and in-memory fallbacks."""

    def __init__(self) -> None:
        self._memory: dict[str, str] = {}
        self._memory_content_types: dict[str, str] = {}
        self._client_lock = threading.Lock()
        self._cached_client: Any = None
        self._cached_client_key: tuple[str, str, str] | None = None

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    @property
    def is_r2_enabled(self) -> bool:
        """True when real Cloudflare R2 S3 credentials are configured (not local/memory fallback)."""
        return self._r2_enabled()

    @property
    def backend_mode(self) -> str:
        """Active storage backend mode: 'r2', 'local_dir', or 'memory'."""
        if self._r2_enabled():
            return "r2"
        if self._local_dir() is not None:
            return "local_dir"
        return "memory"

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
                    read_timeout=30,
                    max_pool_connections=32,
                ),
            )
            self._cached_client_key = key
            return self._cached_client

    def _local_dir(self) -> Path | None:
        raw = os.environ.get("LOCAL_R2_DIR", "").strip()
        return Path(raw) if raw else None

    def _local_path(self, base: Path, key: str) -> Path:
        safe = base.resolve()
        target = (safe / key).resolve()
        if not str(target).startswith(str(safe)):
            raise ValueError(f"Invalid R2 key path: {key}")
        return target

    def put_text(
        self,
        key: str,
        text: str,
        content_type: str = "text/markdown; charset=utf-8",
        *,
        verify_checksum: bool = False,
    ) -> str:
        encoded = text.encode("utf-8")
        raw_digest = hashlib.sha256(encoded).digest()
        digest = raw_digest.hex()
        if self._r2_enabled():
            put_kwargs: dict[str, Any] = {
                "Bucket": settings.CLOUDFLARE_R2_BUCKET,
                "Key": key,
                "Body": encoded,
                "ContentType": content_type,
            }
            if verify_checksum:
                put_kwargs["ChecksumSHA256"] = base64.b64encode(raw_digest).decode("ascii")
            self._client().put_object(**put_kwargs)
            return digest
        local_dir = self._local_dir()
        if local_dir is not None:
            p = self._local_path(local_dir, key)
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(text, encoding="utf-8")
            return digest
        self._memory[key] = text
        self._memory_content_types[key] = content_type
        return digest

    def get_text(self, key: str) -> str | None:
        if self._r2_enabled():
            from botocore.exceptions import ClientError

            try:
                resp = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                return resp["Body"].read().decode("utf-8")
            except ClientError as exc:
                code = exc.response.get("Error", {}).get("Code", "")
                if code in {"NoSuchKey", "404"}:
                    return None
                raise
        local_dir = self._local_dir()
        if local_dir is not None:
            p = self._local_path(local_dir, key)
            if not p.exists():
                return None
            return p.read_text(encoding="utf-8")
        return self._memory.get(key)

    def head_object(self, key: str) -> dict[str, Any] | None:
        if self._r2_enabled():
            from botocore.exceptions import ClientError

            try:
                resp = self._client().head_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                return {
                    "key": key,
                    "size": int(resp.get("ContentLength", 0)),
                    "content_type": resp.get("ContentType", ""),
                    "etag": str(resp.get("ETag", "")).strip('"'),
                }
            except ClientError as exc:
                code = exc.response.get("Error", {}).get("Code", "")
                if code in {"NoSuchKey", "404", "NotFound"}:
                    return None
                raise
        local_dir = self._local_dir()
        if local_dir is not None:
            p = self._local_path(local_dir, key)
            if not p.exists():
                return None
            raw = p.read_bytes()
            return {
                "key": key,
                "size": len(raw),
                "content_type": "text/markdown; charset=utf-8"
                if key.endswith(".md")
                else "application/json",
                "sha256": compute_sha256_bytes(raw),
            }
        raw_text = self._memory.get(key)
        if raw_text is None:
            return None
        raw_bytes = raw_text.encode("utf-8")
        return {
            "key": key,
            "size": len(raw_bytes),
            "content_type": self._memory_content_types.get(key, "application/octet-stream"),
            "sha256": compute_sha256_bytes(raw_bytes),
        }

    def list_prefix(self, prefix: str) -> list[str]:
        return sorted(self.iter_prefix(prefix))

    def iter_prefix(self, prefix: str) -> Iterator[str]:
        if self._r2_enabled():
            client = self._client()
            paginator = client.get_paginator("list_objects_v2")
            for page in paginator.paginate(Bucket=settings.CLOUDFLARE_R2_BUCKET, Prefix=prefix):
                for obj in page.get("Contents", []):
                    key = obj.get("Key")
                    if key:
                        yield str(key)
            return
        local_dir = self._local_dir()
        if local_dir is not None:
            safe = local_dir.resolve()
            folder = self._local_path(safe, prefix.rpartition("/")[0])
            for p in folder.rglob("*"):
                if p.is_file():
                    rel = p.relative_to(safe).as_posix()
                    if rel.startswith(prefix):
                        yield rel
            return
        # Callers can delete objects as they iterate.
        yield from [k for k in self._memory if k.startswith(prefix)]

    def delete_objects(self, keys: Iterable[str]) -> int:
        """Use bounded R2 multi-delete requests and surface per-object failures."""
        count = 0
        failure = None
        for batch in batched(keys, 1000):
            try:
                if self._r2_enabled():
                    response = self._client().delete_objects(
                        Bucket=settings.CLOUDFLARE_R2_BUCKET,
                        Delete={"Objects": [{"Key": key} for key in batch], "Quiet": True},
                    )
                    if response.get("Errors"):
                        raise OSError("R2 could not delete all private article objects.")
                else:
                    with ExitStack() as deletes:
                        for key in batch:
                            deletes.callback(self.delete_object, key)
            except Exception as exc:
                failure = failure or exc
            count += len(batch)
        if failure is not None:
            raise failure
        return count

    def delete_prefix(self, prefix: str) -> int:
        keys = self.list_prefix(prefix)
        if not keys:
            return 0
        return self.delete_objects(keys)

    def put_json(
        self,
        key: str,
        payload: dict[str, Any],
        *,
        verify_checksum: bool = False,
    ) -> str:
        body = json.dumps(payload, ensure_ascii=False)
        return self.put_text(
            key,
            body,
            content_type="application/json",
            verify_checksum=verify_checksum,
        )

    def get_json(self, key: str) -> dict[str, Any] | None:
        raw = self.get_text(key)
        if raw is None:
            return None
        return json.loads(raw)

    def delete_object(self, key: str) -> None:
        if self._r2_enabled():
            self._client().delete_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
            return
        local_dir = self._local_dir()
        if local_dir is not None:
            p = self._local_path(local_dir, key)
            if p.exists():
                p.unlink()
            return
        self._memory.pop(key, None)
        self._memory_content_types.pop(key, None)

    def clear_memory(self) -> None:
        self._memory.clear()
        self._memory_content_types.clear()


content_store = ContentStore()


def _normalize_v1_blocks(raw_blocks: list[Any]) -> list[dict[str, Any]]:
    normalized: list[dict[str, Any]] = []
    for idx, blk in enumerate(raw_blocks):
        if not isinstance(blk, dict):
            continue
        item = dict(blk)
        if item.get("position") is None:
            item["position"] = idx
        if item.get("rich_spans") is None:
            item["rich_spans"] = []
        normalized.append(item)
    return normalized


class ArticleContentRepository:
    """Unified Markdown-first + v1-fallback read/write facade shared by all Django apps."""

    def __init__(self, store: ContentStore | None = None) -> None:
        self.store = store or content_store

    @staticmethod
    def _prefer_markdown(override: bool | None) -> bool:
        if override is not None:
            return override
        return bool(getattr(settings, "CONTENT_READ_PREFER_MARKDOWN", True))

    @staticmethod
    def _write_markdown_enabled() -> bool:
        return bool(getattr(settings, "CONTENT_WRITE_MARKDOWN", True))

    def _fetch_markdown_and_sidecar(
        self, md_key: str, sidecar_key: str
    ) -> tuple[str | None, Any]:
        """Fetch Markdown body and optional sidecar concurrently on R2 (or directly for local/memory)."""
        if sidecar_key and getattr(self.store, "is_r2_enabled", False):
            executor = _get_r2_read_executor()
            md_fut = executor.submit(self.store.get_text, md_key)
            sc_fut = executor.submit(self.store.get_json, sidecar_key)
            try:
                md_text = md_fut.result()
            except Exception:
                if not sc_fut.cancel():
                    try:
                        sc_fut.result()
                    except Exception:  # noqa: BLE001
                        pass
                raise
            if md_text is None:
                if not sc_fut.cancel():
                    try:
                        sc_fut.result()
                    except Exception:  # noqa: BLE001
                        pass
                return None, None
            return md_text, sc_fut.result()

        md_text = self.store.get_text(md_key)
        if md_text is None:
            return None, None
        sidecar = self.store.get_json(sidecar_key) if sidecar_key else None
        return md_text, sidecar

    def read_article_content(
        self,
        article: Any,
        *,
        requesting_user_id: UUID | str | None = None,
        prefer_markdown: bool | None = None,
    ) -> dict[str, Any] | None:
        """Read canonical article content, preferring `markdown_v1` with instant `json_v1` rollback."""
        if requesting_user_id is not None:
            assert_can_read_article(
                visibility_zone=article.visibility_zone,
                owner_user_id=article.owner_user_id,
                requesting_user_id=requesting_user_id,
            )

        # Catalog recovery can restore metadata without replacing a previously failed document.
        state = getattr(article, "access_state", None)
        if state == "metadata_only" or is_failed_fetch(state, getattr(article, "fallback_reason", None)):
            return None

        use_md = self._prefer_markdown(prefer_markdown)
        md_key = getattr(article, "r2_markdown_key", "") or ""
        sidecar_key = getattr(article, "r2_sidecar_key", "") or ""
        article_format = getattr(article, "content_format", CONTENT_FORMAT_JSON_V1) or CONTENT_FORMAT_JSON_V1

        if use_md and article_format == CONTENT_FORMAT_MARKDOWN_V1 and md_key:
            md_text, sidecar = self._fetch_markdown_and_sidecar(md_key, sidecar_key)
            if md_text is not None:
                if sidecar is not None and not isinstance(sidecar, dict):
                    raise ValueError(f"Stored sidecar payload for {sidecar_key} must be a JSON object")
                doc = parse_markdown_to_canonical_document(md_text, sidecar=sidecar)
                sidecar_article_id = (
                    str(sidecar["article_id"])
                    if isinstance(sidecar, dict) and sidecar.get("article_id") is not None
                    else None
                )
                sidecar_version = (
                    _coerce_content_version(sidecar["content_version"])
                    if isinstance(sidecar, dict) and sidecar.get("content_version") is not None
                    else None
                )
                stored_article_id, stored_version = _resolve_stored_identity(
                    expected_article_id=str(article.id),
                    expected_version=int(article.content_version),
                    primary_meta=parse_r2_article_key(md_key),
                    secondary_meta=parse_r2_article_key(sidecar_key) if sidecar_key else None,
                    explicit_article_id=sidecar_article_id,
                    explicit_version=sidecar_version,
                )
                return {
                    "schema_version": 1,
                    "article_id": stored_article_id,
                    "content_version": stored_version,
                    "detected_language": str(article.detected_language or "en"),
                    "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                    "markdown_body": doc["markdown_body"],
                    "content_sha256": doc["content_sha256"],
                    "sidecar": doc["sidecar"],
                    "blocks": doc["blocks"],
                    "locator_aliases": dict((doc["sidecar"] or {}).get("locator_aliases") or {}),
                    "source": "r2_markdown",
                    "storage_key": md_key,
                    "sidecar_key": sidecar_key or None,
                }

        # Fallback: v1 R2 JSON -> PG `content_json`
        raw_payload: Any = None
        source = "r2_json"
        storage_key: str | None = None
        if article.r2_content_key:
            raw_payload = self.store.get_json(article.r2_content_key)
            if raw_payload is not None:
                storage_key = article.r2_content_key
        if raw_payload is None and article.content_json:
            raw_payload = article.content_json
            source = "pg_json"
            storage_key = None
        if raw_payload is None:
            return None
        if not isinstance(raw_payload, dict):
            raise ValueError("Stored article content payload must be a JSON object")

        raw_article_id = raw_payload.get("article_id")
        raw_version = raw_payload.get("content_version")
        stored_article_id, stored_version = _resolve_stored_identity(
            expected_article_id=str(article.id),
            expected_version=int(article.content_version),
            primary_meta=parse_r2_article_key(storage_key) if storage_key else None,
            explicit_article_id=str(raw_article_id) if raw_article_id is not None else None,
            explicit_version=_coerce_content_version(raw_version) if raw_version is not None else None,
        )

        return {
            "schema_version": 1,
            "article_id": stored_article_id,
            "content_version": stored_version,
            "detected_language": str(
                raw_payload.get("detected_language", article.detected_language or "en")
            ),
            "content_format": CONTENT_FORMAT_JSON_V1,
            "markdown_body": None,
            "content_sha256": getattr(article, "content_sha256", "") or None,
            "sidecar": None,
            "blocks": _normalize_v1_blocks(list(raw_payload.get("blocks") or [])),
            "locator_aliases": {},
            "source": source,
            "storage_key": storage_key,
        }

    def write_article_content(
        self,
        article: Any,
        *,
        blocks: list[dict[str, Any]] | None = None,
        markdown_body: str | None = None,
        sidecar: dict[str, Any] | None = None,
        parsed_doc: dict[str, Any] | None = None,
        detected_language: str | None = None,
        write_v1_fallback: bool = True,
        verify_readback: bool = True,
        save_article: bool = True,
    ) -> dict[str, Any]:
        """Persist article content atomically as Markdown + sidecar (plus optional v1 JSON fallback)."""
        lang = detected_language or article.detected_language or "en"
        if parsed_doc is not None:
            doc = parsed_doc
        elif markdown_body is not None:
            doc = parse_markdown_to_canonical_document(markdown_body, sidecar=sidecar)
        elif blocks is not None:
            doc = convert_v1_blocks_to_markdown(blocks)
        else:
            doc = parse_markdown_to_canonical_document("")

        v1_key = build_r2_content_key(
            article_id=article.id,
            content_version=article.content_version,
            visibility_zone=article.visibility_zone,
            owner_user_id=article.owner_user_id,
        )
        v1_payload: dict[str, Any] = {
            "schema_version": 1,
            "article_id": str(article.id),
            "content_version": int(article.content_version),
            "detected_language": lang,
            "blocks": doc["blocks"],
            "transcript": None,
        }
        if write_v1_fallback:
            self.store.put_json(v1_key, v1_payload)

        md_key = ""
        sidecar_key = ""
        write_markdown = self._write_markdown_enabled()
        if write_markdown:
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
            use_server_checksum = bool(
                verify_readback and getattr(self.store, "is_r2_enabled", False)
            )
            if use_server_checksum:
                self.store.put_text(
                    md_key,
                    doc["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                    verify_checksum=True,
                )
                self.store.put_json(
                    sidecar_key,
                    doc["sidecar"],
                    verify_checksum=True,
                )
            else:
                written_md_sha = self.store.put_text(
                    md_key,
                    doc["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                )
                written_sidecar_sha = self.store.put_json(sidecar_key, doc["sidecar"])
                if verify_readback:
                    readback_md = self.store.get_text(md_key)
                    if readback_md is None or compute_sha256_text(readback_md) != written_md_sha:
                        raise OSError(f"SHA-256 read-back mismatch for Markdown object {md_key}")
                    readback_sidecar_text = self.store.get_text(sidecar_key)
                    if (
                        readback_sidecar_text is None
                        or compute_sha256_text(readback_sidecar_text) != written_sidecar_sha
                    ):
                        raise OSError(
                            f"SHA-256 read-back mismatch for sidecar object {sidecar_key}"
                        )

        # Mutate in-memory article pointers only after all storage writes & readback checks succeed.
        if write_v1_fallback:
            article.r2_content_key = v1_key
            article.content_json = v1_payload
        if write_markdown:
            article.content_format = CONTENT_FORMAT_MARKDOWN_V1
            article.r2_markdown_key = md_key
            article.r2_sidecar_key = sidecar_key
            article.content_sha256 = doc["content_sha256"]
        else:
            article.content_format = CONTENT_FORMAT_JSON_V1

        if save_article:
            update_fields = [
                "r2_content_key",
                "content_json",
                "content_format",
                "r2_markdown_key",
                "r2_sidecar_key",
                "content_sha256",
                "updated_at",
            ]
            article.save(update_fields=update_fields)

        return {
            **doc,
            "r2_content_key": v1_key if write_v1_fallback else article.r2_content_key,
            "r2_markdown_key": md_key,
            "r2_sidecar_key": sidecar_key,
            "v1_payload": v1_payload,
        }

    def read_translation_content(
        self,
        artifact: Any,
        *,
        requesting_user_id: UUID | str | None = None,
        prefer_markdown: bool | None = None,
    ) -> dict[str, Any] | None:
        """Read translated artifact content, preferring `markdown_v1` with instant `json_v1` rollback."""
        if requesting_user_id is not None:
            assert_can_read_article(
                visibility_zone=artifact.visibility_zone,
                owner_user_id=artifact.owner_user_id,
                requesting_user_id=requesting_user_id,
            )

        use_md = self._prefer_markdown(prefer_markdown)
        md_key = getattr(artifact, "r2_markdown_key", "") or ""
        sidecar_key = getattr(artifact, "r2_sidecar_key", "") or ""
        artifact_format = (
            getattr(artifact, "content_format", CONTENT_FORMAT_JSON_V1) or CONTENT_FORMAT_JSON_V1
        )

        if use_md and artifact_format == CONTENT_FORMAT_MARKDOWN_V1 and md_key:
            md_text, sidecar = self._fetch_markdown_and_sidecar(md_key, sidecar_key)
            if md_text is not None:
                parsed = parse_translated_markdown_document(md_text, sidecar=sidecar)
                return {
                    **parsed,
                    "article_id": str(artifact.article_id),
                    "content_version": int(artifact.content_version),
                    "source_lang": artifact.source_lang,
                    "target_lang": artifact.target_lang,
                    "prompt_version": artifact.prompt_version,
                    "glossary": dict(artifact.glossary_json or {}),
                    "source": "r2_markdown",
                }

        if artifact.r2_translation_key:
            raw = self.store.get_json(artifact.r2_translation_key)
            if raw is not None:
                return {
                    "schema_version": 1,
                    "article_id": str(artifact.article_id),
                    "content_version": int(artifact.content_version),
                    "source_lang": raw.get("source_lang", artifact.source_lang),
                    "target_lang": raw.get("target_lang", artifact.target_lang),
                    "prompt_version": raw.get("prompt_version", artifact.prompt_version),
                    "glossary": dict(raw.get("glossary") or artifact.glossary_json or {}),
                    "content_format": CONTENT_FORMAT_JSON_V1,
                    "translated_markdown": None,
                    "content_sha256": getattr(artifact, "translation_sha256", "") or None,
                    "sidecar": None,
                    "blocks": list(raw.get("blocks") or []),
                    "source": "r2_json",
                }

        # DB segment fallback
        if hasattr(artifact, "segments"):
            seg_blocks: list[dict[str, Any]] = []
            for seg in artifact.segments.all().order_by("segment_index"):
                seg_blocks.extend(seg.translated_blocks or [])
            if seg_blocks:
                return {
                    "schema_version": 1,
                    "article_id": str(artifact.article_id),
                    "content_version": int(artifact.content_version),
                    "source_lang": artifact.source_lang,
                    "target_lang": artifact.target_lang,
                    "prompt_version": artifact.prompt_version,
                    "glossary": dict(artifact.glossary_json or {}),
                    "content_format": CONTENT_FORMAT_JSON_V1,
                    "translated_markdown": None,
                    "content_sha256": getattr(artifact, "translation_sha256", "") or None,
                    "sidecar": None,
                    "blocks": seg_blocks,
                    "source": "pg_segments",
                }
        return None

    def write_translation_content(
        self,
        artifact: Any,
        *,
        translated_blocks: list[dict[str, Any]],
        source_blocks: list[dict[str, Any]] | None = None,
        write_v1_fallback: bool = True,
        verify_readback: bool = False,
        save_artifact: bool = True,
    ) -> dict[str, Any]:
        """Persist translated content as Markdown + sidecar (plus optional v1 JSON fallback)."""
        doc = convert_v1_translation_to_markdown(translated_blocks, source_blocks=source_blocks)
        if write_v1_fallback and artifact.r2_translation_key:
            v1_payload = {
                "schema_version": 1,
                "article_id": str(artifact.article_id),
                "content_version": int(artifact.content_version),
                "source_lang": artifact.source_lang,
                "target_lang": artifact.target_lang,
                "prompt_version": artifact.prompt_version,
                "glossary": dict(artifact.glossary_json or {}),
                "blocks": translated_blocks,
            }
            self.store.put_json(artifact.r2_translation_key, v1_payload)

        md_key = ""
        sidecar_key = ""
        if self._write_markdown_enabled():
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
            use_server_checksum = bool(
                verify_readback and getattr(self.store, "is_r2_enabled", False)
            )
            if use_server_checksum:
                self.store.put_text(
                    md_key,
                    doc["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                    verify_checksum=True,
                )
                self.store.put_json(
                    sidecar_key,
                    doc["sidecar"],
                    verify_checksum=True,
                )
            else:
                written_md_sha = self.store.put_text(
                    md_key,
                    doc["markdown_body"],
                    content_type="text/markdown; charset=utf-8",
                )
                written_sidecar_sha = self.store.put_json(sidecar_key, doc["sidecar"])
                if verify_readback:
                    readback_md = self.store.get_text(md_key)
                    if readback_md is None or compute_sha256_text(readback_md) != written_md_sha:
                        raise OSError(
                            f"SHA-256 read-back mismatch for translation Markdown {md_key}"
                        )
                    readback_sc = self.store.get_text(sidecar_key)
                    if readback_sc is None or compute_sha256_text(readback_sc) != written_sidecar_sha:
                        raise OSError(
                            f"SHA-256 read-back mismatch for translation sidecar {sidecar_key}"
                        )

            artifact.content_format = CONTENT_FORMAT_MARKDOWN_V1
            artifact.r2_markdown_key = md_key
            artifact.r2_sidecar_key = sidecar_key
            artifact.translation_sha256 = doc["content_sha256"]
        else:
            artifact.content_format = CONTENT_FORMAT_JSON_V1

        if save_artifact:
            artifact.save(
                update_fields=[
                    "content_format",
                    "r2_markdown_key",
                    "r2_sidecar_key",
                    "translation_sha256",
                    "updated_at",
                ]
            )

        return {
            **doc,
            "r2_markdown_key": md_key,
            "r2_sidecar_key": sidecar_key,
        }

    def discard_unpublished_edition(self, article: Any) -> None:
        """Compensate an interrupted private write while the writer still owns the article lock."""
        self.store.delete_objects(
            build_key(
                article_id=article.pk, content_version=article.content_version,
                visibility_zone="private", owner_user_id=article.owner_user_id,
            )
            for build_key in (build_r2_content_key, build_r2_markdown_key, build_r2_sidecar_key)
        )

    @staticmethod
    def private_article_artifacts(article: Any) -> list[str]:
        """Capture only the owner's linked artifacts before their rows cascade."""
        article_id, owner_id = article.pk, article.owner_user_id
        if article.visibility_zone != "private" or not owner_id or not article_id:
            raise TenantIsolationError("Private article deletion requires an owner and article ID.")

        # Snapshot related keys before cascade. A stale pointer never authorizes deleting a sibling.
        related = set()
        transcripts = article.transcripts.filter(visibility_zone="private", owner_user_id=owner_id)
        for key in transcripts.values_list("r2_transcript_key", flat=True):
            if key.startswith(f"private/{owner_id}/{article_id}/transcript_v") and ".." not in key.split("/"):
                related.add(key)
        translations = article.translation_artifacts.filter(visibility_zone="private", owner_user_id=owner_id)
        for keys in translations.values_list("r2_translation_key", "r2_markdown_key", "r2_sidecar_key"):
            for key in keys:
                if key.startswith(f"private/{owner_id}/translations/{article_id}/v") and ".." not in key.split("/"):
                    related.add(key)
        return sorted(related)

    def delete_article_objects(self, article: Any, *, pending: ExitStack | None = None) -> int:
        return self.delete_private_objects(
            article.pk, article.owner_user_id, self.private_article_artifacts(article), pending=pending,
        )

    def delete_private_objects(
        self, article_id: UUID, owner_id: UUID, related: list[str], *, pending: ExitStack | None = None,
    ) -> int:
        """Repeat a committed private purge using only the server's original identifiers."""
        if not isinstance(owner_id, UUID) or not isinstance(article_id, UUID):
            raise TenantIsolationError("A private purge requires verified IDs.")
        allowed = (f"private/{owner_id}/{article_id}/transcript_v", f"private/{owner_id}/translations/{article_id}/v")
        if any(not key.startswith(allowed) or ".." in key.split("/") for key in related):
            raise TenantIsolationError("Private purge artifacts are outside the retired article.")
        # An interrupted write can leave objects newer than the last committed version.
        prefix = f"private/{owner_id}/{article_id}/v"
        deleted = 0

        def editions() -> Iterator[str]:
            for key in self.store.iter_prefix(prefix):
                if key.startswith(prefix) and _R2_ARTICLE_KEY_RE.fullmatch(key):
                    yield key

        def purge() -> None:
            nonlocal deleted
            deleted = self.store.delete_objects(chain(editions(), related))
            if next(editions(), None) is not None or any(self.store.head_object(key) is not None for key in related):
                raise OSError("Private article editions remain after deletion.")

        if pending is None:
            transaction.on_commit(purge)
        else:
            pending.callback(purge)
        return deleted


article_content_repo = ArticleContentRepository(content_store)
