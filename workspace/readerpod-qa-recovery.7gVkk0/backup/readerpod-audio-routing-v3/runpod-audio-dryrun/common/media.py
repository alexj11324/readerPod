"""Server-only cache identity. Never include principals, URLs, or IDs in the model body."""
from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from typing import Any
from uuid import UUID

DOMAIN = b"rp-media-v1\n"
FIELDS = frozenset({
    "operation", "owner_id", "article_id", "content_version", "source_sha256",
    "model_id", "model_revision", "language", "params",
})
TERMINAL = frozenset({"ready", "failed", "cancelled"})


def _uuid(value: str) -> None:
    if type(value) is not str or str(UUID(value)) != value or UUID(value).int == 0:
        raise ValueError("Expected canonical non-null UUID")


def _params(value: Any) -> None:
    # Each adapter must additionally allowlist its own parameter names and values.
    if isinstance(value, dict):
        for name, part in value.items():
            if type(name) is not str or not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", name):
                raise ValueError("Expected a canonical parameter name")
            _params(part)
    elif isinstance(value, list):
        for part in value:
            _params(part)
    elif type(value) not in (str, bool, int, type(None)):
        raise ValueError("Use JSON primitives with exact integer quantities")


def media_key(envelope: dict[str, Any]) -> str:
    """Compute after ReaderPod authorization, BCP47 and adapter-specific validation."""
    if set(envelope) != FIELDS or envelope["operation"] not in ("stt", "tts"):
        raise ValueError("Invalid media identity")
    _uuid(envelope["owner_id"])
    _uuid(envelope["article_id"])
    version = envelope["content_version"]
    if type(version) is not int or version < 1:
        raise ValueError("Invalid content version")
    for field, pattern in (
        ("source_sha256", r"[0-9a-f]{64}"),
        ("model_revision", r"[0-9a-f]{40}"),
        ("model_id", r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+"),
        ("language", r"(?:[A-Za-z]{2,3}(?:-[A-Za-z0-9]{1,8})*|auto)"),
    ):
        raw = envelope[field]
        if type(raw) is not str or not re.fullmatch(pattern, raw):
            raise ValueError("Invalid " + field)
    if envelope["operation"] == "tts" and envelope["language"] == "auto":
        raise ValueError("Resolve the voice language before TTS")
    if type(envelope["params"]) is not dict:
        raise ValueError("Expected canonical parameters")
    _params(envelope["params"])
    body = json.dumps(envelope, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
    return hashlib.sha256(DOMAIN + body.encode("utf-8")).hexdigest()


@dataclass(frozen=True)
class Lease:
    """Fence the current attempt under the existing job/owner database lock."""
    key: str
    job_id: str
    attempt: int

    def __post_init__(self) -> None:
        _uuid(self.job_id)
        if type(self.key) is not str or not re.fullmatch(r"[0-9a-f]{64}", self.key):
            raise ValueError("Invalid media key")
        if type(self.attempt) is not int or self.attempt <= 0:
            raise ValueError("Invalid attempt")

    def retry(self, status: str) -> Lease:
        if status != "failed":
            raise ValueError("Only failed attempts may retry")
        return Lease(self.key, self.job_id, self.attempt + 1)

    def accepts(self, callback: Lease, status: str) -> bool:
        return self == callback and status in ("queued", "running", "partial")
