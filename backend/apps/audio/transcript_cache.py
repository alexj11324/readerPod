"""One conditional receipt per owner + episode edition, shared between JSON and SSE.

Successful authorization and object-store writes are intentionally not treated
as one transaction. Only a committed conditional replacement can change a
claim. An abandoned reservation is recoverable; an ambiguous dispatch is not.
"""

import hashlib
import time
from contextlib import closing
from dataclasses import dataclass
from typing import Annotated, Literal
from uuid import uuid4

from botocore.exceptions import ClientError
from django.conf import settings
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter, ValidationError, model_validator

from apps.audio.model_registry import PINNED_MODELS, SpeechModelSelection
from apps.audio.tts_providers import FishSTTError
from apps.library.storage import content_store


class Segment(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    start_ms: int = Field(ge=0)
    end_ms: int = Field(ge=0)
    text: str = Field(pattern=r"\S")
    speaker: str | None = None

    @model_validator(mode="after")
    def valid_range(self):
        if self.end_ms < self.start_ms:
            raise ValueError("Invalid speech interval.")
        return self


class _TranscriptBody(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, allow_inf_nan=False)

    text: str = Field(pattern=r"\S")
    language: str | None = Field(default=None, max_length=16)
    duration_seconds: float | None = Field(default=None, ge=0)
    segments: list[Segment]


class FishTranscript(_TranscriptBody):
    # Preserve the exact legacy shape. No revision added to a Fish receipt.
    provider: Literal["vercel_ai_gateway"]
    model: Literal["fish-audio/transcribe-2-pro"]
    routed_via: Literal["cloudflare_ai_gateway"]


class RunpodTranscript(_TranscriptBody):
    provider: Literal["runpod"]
    routed_via: Literal["runpod_serverless"]
    model: str
    model_key: str
    model_revision: str

    @model_validator(mode="after")
    def pinned_origin(self):
        # A read needs a known provenance, NOT fresh dispatch authorization.
        # Deployment health/expiry must not invalidate a previously completed recording.
        pin = PINNED_MODELS.get(self.model_key)
        if (
            pin is None
            or pin.provider != self.provider
            or pin.operation != "stt"
            or pin.model_id != self.model
            or pin.revision != self.model_revision
        ):
            raise ValueError("Unknown transcription origin.")
        return self


Transcript = Annotated[FishTranscript | RunpodTranscript, Field(discriminator="provider")]
_TRANSCRIPT = TypeAdapter(Transcript)


def accepted_result(raw: dict, selection: SpeechModelSelection | None) -> Transcript:
    try:
        result = _TRANSCRIPT.validate_python(raw)
    except ValidationError:
        # A result under an unknown identity cannot prove whether the selected
        # remote execution completed. Do not free that dispatch for a blind retry.
        if selection is not None:
            raise unavailable() from None
        raise FishSTTError(502, "invalid_transcript", "Invalid transcription response.") from None
    if selection is None:
        if not isinstance(result, FishTranscript):
            raise unavailable()
    elif (
        not isinstance(result, RunpodTranscript)
        or selection.operation != "stt"
        or (result.model_key, result.model_revision, result.model)
        != (selection.key, selection.revision, selection.model_id)
    ):
        raise unavailable()
    return result


def unavailable() -> FishSTTError:
    return FishSTTError(503, "transcript_unavailable", "Cannot verify the transcript.")


def conflict(code: str) -> FishSTTError:
    return FishSTTError(409, code, "Refresh this episode.")


class State(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    work: str = Field(pattern=r"^[a-f0-9]{64}$")
    generation: str = Field(pattern=r"^[a-f0-9]{32}$")
    phase: Literal["reserved", "sent", "failed", "ready"]
    changed: int = Field(gt=0)
    result: Transcript | None = None

    @model_validator(mode="after")
    def has_result(self):
        if (self.phase == "ready") != bool(self.result):
            raise ValueError("Missing or premature result.")
        return self


@dataclass(frozen=True)
class Snapshot:
    etag: str | None = None
    state: State | None = None

    @property
    def status(self) -> Literal["ready", "processing", "unavailable", "none"]:
        if not self.state or self.state.phase == "failed":
            return "none"
        if self.state.phase == "ready":
            return "ready"
        age = time.time() - self.state.changed
        if self.state.phase == "sent":
            # A client timeout does not cancel a submitted provider job.
            return "unavailable" if age >= 900 else "processing"
        return "none" if age >= 90 else "processing"


class ConditionalReceipt:
    """One R2 CAS object; no non-atomic emulation on the deployed code path."""

    def __init__(self, owner, work: str):
        self.work = hashlib.sha256(f"{owner}/{work}".encode()).hexdigest()
        self.key = f"private/{owner}/stt/v4/{self.work}.json"

    def _client(self):
        if not content_store.is_r2_enabled() or not settings.CLOUDFLARE_R2_BUCKET:
            raise unavailable()
        return content_store._client()

    def read(self) -> Snapshot:
        try:
            response = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=self.key)
            with closing(response["Body"]) as body:
                tag = response["ETag"]
                state = State.model_validate_json(body.read())
            if state.work != self.work or not isinstance(tag, str) or not tag:
                raise unavailable()
            return Snapshot(tag, state)
        except ClientError as exc:
            if exc.response.get("Error", {}).get("Code") == "NoSuchKey":
                return Snapshot()
            raise unavailable() from None
        except Exception:
            raise unavailable() from None

    def _write(self, before: Snapshot, next_state: State) -> Snapshot:
        expected = {"IfMatch": before.etag} if before.etag else {"IfNoneMatch": "*"}
        try:
            response = self._client().put_object(
                Bucket=settings.CLOUDFLARE_R2_BUCKET,
                Key=self.key,
                Body=next_state.model_dump_json().encode(),
                ContentType="application/json",
                CacheControl="private, no-store",
                **expected,
            )
            tag = response["ETag"]
            if not isinstance(tag, str) or not tag:
                raise unavailable()
            return Snapshot(tag, next_state)
        except ClientError as exc:
            if exc.response.get("ResponseMetadata", {}).get("HTTPStatusCode") in {409, 412}:
                raise conflict("transcript_processing") from None
            raise unavailable() from None
        except Exception:
            # The write may have committed. Never guess its outcome or delete a newer claim.
            raise unavailable() from None

    def reserve(self, before: Snapshot) -> Snapshot:
        if before.status != "none":
            raise conflict("transcript_processing")
        return self._write(
            before,
            State(
                work=self.work,
                generation=uuid4().hex,
                phase="reserved",
                changed=int(time.time()),
            ),
        )

    def advance(self, claim: Snapshot, phase: str, result: Transcript | None = None) -> Snapshot:
        prior = claim.state
        if (
            not prior
            or not claim.etag
            or prior.work != self.work
            or (prior.phase, phase)
            not in {
                ("reserved", "sent"),
                ("reserved", "failed"),
                ("sent", "ready"),
                ("sent", "failed"),
            }
            or (phase == "sent" and claim.status != "processing")
        ):
            raise conflict("transcript_changed")
        try:
            following = State(
                work=self.work,
                generation=prior.generation,
                phase=phase,
                changed=int(time.time()),
                result=result,
            )
        except ValidationError:
            raise FishSTTError(
                502, "invalid_transcript", "Invalid transcription response."
            ) from None
        return self._write(claim, following)
