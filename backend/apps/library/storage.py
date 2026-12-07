import json
import os
from pathlib import Path
from typing import Any
from uuid import UUID

import boto3
from botocore.exceptions import ClientError
from django.conf import settings


class TenantIsolationError(PermissionError):
    """Raised when a Zone C private asset is accessed without matching owner."""


def build_r2_content_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C Cloudflare R2 object keys."""
    if visibility_zone == "public":
        return f"public-catalog/{article_id}/v{content_version}.json"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private article requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/v{content_version}.json"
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


class ContentStore:
    """Cloudflare R2 JSON content store with an in-memory fallback for local/offline tests."""

    def __init__(self) -> None:
        self._memory: dict[str, str] = {}

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    def _client(self) -> Any:
        return boto3.client(
            "s3",
            endpoint_url=settings.CLOUDFLARE_R2_ENDPOINT,
            aws_access_key_id=settings.CLOUDFLARE_R2_ACCESS_KEY_ID,
            aws_secret_access_key=settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY,
            region_name="auto",
        )

    def _local_dir(self) -> Path | None:
        raw = os.environ.get("LOCAL_R2_DIR", "").strip()
        return Path(raw) if raw else None

    def _local_path(self, base: Path, key: str) -> Path:
        safe = base.resolve()
        target = (safe / key).resolve()
        if not str(target).startswith(str(safe)):
            raise ValueError(f"Invalid R2 key path: {key}")
        return target

    def put_json(self, key: str, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False)
        if self._r2_enabled():
            self._client().put_object(
                Bucket=settings.CLOUDFLARE_R2_BUCKET,
                Key=key,
                Body=body.encode("utf-8"),
                ContentType="application/json",
            )
            return
        local_dir = self._local_dir()
        if local_dir is not None:
            p = self._local_path(local_dir, key)
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(body, encoding="utf-8")
            return
        self._memory[key] = body

    def get_json(self, key: str) -> dict[str, Any] | None:
        if self._r2_enabled():
            try:
                resp = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                raw = resp["Body"].read().decode("utf-8")
                return json.loads(raw)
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
            return json.loads(p.read_text(encoding="utf-8"))
        raw = self._memory.get(key)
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

    def clear_memory(self) -> None:
        self._memory.clear()


content_store = ContentStore()
