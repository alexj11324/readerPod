"""Advisory, owner-only model discovery and the shared routing precondition.

Do not probe endpoints from a catalogue request (even a health check may start a GPU).
Only a reviewed, server-controlled deployment can publish a recent readiness snapshot.
A model choice is never a spend authorization or an owner/content consent grant.
"""

import re
import time
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from types import MappingProxyType
from typing import Literal

from apps.audio.speech_catalog import MODELS, Model


class AudioModelUnavailable(ValueError):
    """An explicit choice cannot be honored. Do not substitute a different service."""


@dataclass(frozen=True)
class DeploymentStatus:
    """In-process health evidence from the registered service, never a client payload."""

    model: Model
    account_id: str = field(repr=False)
    deployment_id: str = field(repr=False)
    image_digest: str
    approval_id: str = field(repr=False)
    gpu_type: str
    checked_at: int
    approved: bool
    healthy: bool
    named_preview: bool = False


@dataclass(frozen=True)
class RegisteredService:
    """Pinned server configuration. A readiness response may not redirect a job."""

    model: Model
    account_id: str = field(repr=False)
    deployment_id: str = field(repr=False)
    image_digest: str
    approval_id: str = field(repr=False)
    gpu_type: str
    read_status: Callable[[], DeploymentStatus | None] = field(repr=False)


@dataclass(frozen=True)
class SpeechModelSelection:
    key: str
    revision: str
    operation: str
    language: str
    voice_id: str | None
    model_id: str
    account_id: str = field(repr=False)
    deployment_id: str = field(repr=False)
    image_digest: str
    approval_id: str = field(repr=False)
    gpu_type: str


# Empty intentionally. A service deploy must wire its vetted read-only status cache
# and the dispatch adapter together. An environment variable or client flag is not proof.
TRUSTED_ROUTES: Mapping[str, RegisteredService] = MappingProxyType({})
PINNED_MODELS = MappingProxyType({row.key: row for row in MODELS})
SUPPORTED_GPUS = frozenset({"NVIDIA GeForce RTX 4090", "NVIDIA H100 80GB HBM3"})
MAX_STATUS_AGE = 60
Readiness = Literal["not_deployed", "unverified", "unavailable", "ready"]


def _availability(row: Model, service: RegisteredService | None) -> tuple[Readiness, bool]:
    if service is None:
        return "not_deployed", False
    if (
        not isinstance(service, RegisteredService)
        or service.model != row
        or any(
            not isinstance(value, str) or not value or value != value.strip()
            for value in (service.account_id, service.deployment_id, service.approval_id)
        )
        or not isinstance(service.image_digest, str)
        or not re.fullmatch(r"sha256:[0-9a-f]{64}", service.image_digest)
        or not isinstance(service.gpu_type, str)
        or service.gpu_type not in SUPPORTED_GPUS
    ):
        return "unverified", False
    try:
        status = service.read_status()
    except Exception:
        # Never include provider error strings, path names or identifiers in the API.
        return "unverified", False
    if (
        not isinstance(status, DeploymentStatus)
        or not isinstance(status.model, Model)
        or status.model != row
        or not isinstance(status.deployment_id, str)
        or status.account_id != service.account_id
        or status.deployment_id != service.deployment_id
        or status.image_digest != service.image_digest
        or status.approval_id != service.approval_id
        or not isinstance(status.gpu_type, str)
        or status.gpu_type != service.gpu_type
        or type(status.checked_at) is not int
        or not 0 <= int(time.time()) - status.checked_at < MAX_STATUS_AGE
        or type(status.approved) is not bool
        or type(status.healthy) is not bool
        or type(status.named_preview) is not bool
    ):
        return "unverified", False
    if not status.healthy or not status.approved:
        return "unavailable", False
    return "ready", row.operation == "tts" and status.named_preview


def speech_catalogue() -> dict:
    models = []
    for row in MODELS:
        readiness, preview = _availability(row, TRUSTED_ROUTES.get(row.key))
        models.append(
            {
                "key": row.key,
                "provider": row.provider,
                "modelID": row.model_id,
                "revision": row.revision,
                "displayName": row.display_name,
                "operation": row.operation,
                "languages": list(row.languages),
                "voices": [voice._asdict() for voice in row.voices],
                "readiness": readiness,
                "canPreview": preview,
                "canRoute": readiness == "ready",
                "releaseDefault": False,
            }
        )
    return {"schemaVersion": 1, "models": models}


def require_configured_model(
    key: str,
    *,
    revision: str,
    operation: str,
    language: str,
    voice_id: str | None = None,
    preview: bool = False,
) -> SpeechModelSelection:
    """Revalidate before a new authorized job. Never call for a legacy/default request."""
    row = PINNED_MODELS.get(key) if isinstance(key, str) else None
    if (
        row is None
        or row.revision != revision
        or row.operation != operation
        or language not in row.languages
        or type(preview) is not bool
        or (operation == "stt" and voice_id is not None)
        or (
            operation == "tts"
            and not any(v.id == voice_id and v.language == language for v in row.voices)
        )
    ):
        raise AudioModelUnavailable("unsupported_speech_selection")
    service = TRUSTED_ROUTES.get(row.key)
    readiness, can_preview = _availability(row, service)
    if service is None or readiness != "ready" or (preview and not can_preview):
        raise AudioModelUnavailable("speech_model_unavailable")
    return SpeechModelSelection(
        key, revision, operation, language, voice_id, row.model_id,
        service.account_id, service.deployment_id, service.image_digest,
        service.approval_id, service.gpu_type,
    )
