"""Optional held adapter to the existing ReaderPod TTSProvider and billing guard.

This does not register an SKU, mutate a track, resolve a guest account, authorize a
charge or dispatch on service failure. A live integration additionally requires the
existing durable owner/erasure, rights, consent and spend admission at publication.
"""

from __future__ import annotations

import hashlib
import json
import math
from collections.abc import Callable
from dataclasses import dataclass
from decimal import Decimal

from apps.audio.model_registry import SpeechModelSelection, require_configured_model
from apps.audio.service import TTSSynthesisResult, TTSVoiceInfo
from apps.core.provider_governance import assert_billing_allowed

from common.media import Lease

from .adapter import Speech, Unsupported, Wave
from .client import Cancelled, Render, Segment, encode_mp3, render
from .profile import MODELS

# Exact held policy handles only. No mapping to the price of a different provider.
PROVIDERS = {"ming": "runpod_ming3_05_named", "qwen": "runpod_qwen3_17_customvoice"}


def short_version(alias: str) -> str:
    """The current AudioTrack.provider_version is 32 characters, not a 40-char Git field."""
    pin = MODELS[alias]
    evidence = [
        pin["id"],
        pin["revision"],
        pin["engine"]["revision"],
        pin["sample_rate"],
        "named-whole-block-pcm16-mono-mp3-v2",
    ]
    return hashlib.sha256(
        json.dumps(evidence, separators=(",", ":")).encode()
    ).hexdigest()[:32]


def measured_cost_per_audio_hour(
    *,
    billed_gpu_seconds: list[float],
    verified_dollars_per_gpu_second: float,
    completed_seconds: float,
) -> Decimal:
    """One aggregated billed GPU window per worker, not a sum of overlapping request times."""
    values = [*billed_gpu_seconds, verified_dollars_per_gpu_second, completed_seconds]
    if not billed_gpu_seconds or any(
        type(v) not in (int, float) or not math.isfinite(v) or v <= 0 for v in values
    ):
        raise ValueError("Missing completed audio or verified positive usage/rate")
    seconds = sum(Decimal(str(v)) for v in billed_gpu_seconds)
    return (
        seconds
        * Decimal(str(verified_dollars_per_gpu_second))
        * 3600
        / Decimal(str(completed_seconds))
    )


def result_for(rendered: Render, alias: str, estimate: Decimal) -> TTSSynthesisResult:
    if (
        not estimate.is_finite()
        or estimate < 0
        or MODELS[alias]["sample_rate"] != rendered.wave.rate
    ):
        raise Unsupported("Invalid estimate or mismatched output")
    return TTSSynthesisResult(
        audio_bytes=encode_mp3(rendered.wave),
        audio_format="mp3",
        duration_ms=rendered.duration_ms,
        char_count=rendered.char_count,
        timestamp_cues=list(rendered.timestamp_cues),
        estimated_cost_usd=estimate,
        provider_name=PROVIDERS[alias],
        provider_version=short_version(alias),
        latency_ms=rendered.elapsed_ms,
    )


@dataclass(frozen=True, repr=False)
class NamedTTSProvider:
    segment: Segment
    selection: SpeechModelSelection
    lease: Lease
    estimate: Decimal
    recheck_grant: Callable[[Lease, SpeechModelSelection], bool]
    send_authorized_block: Callable[[SpeechModelSelection, Speech], Wave]

    supports_word_timestamps = False

    @property
    def provider_name(self):
        return PROVIDERS[self.segment.alias]

    @property
    def provider_version(self):
        return short_version(self.segment.alias)

    def list_voices(self, language=None):
        voices = MODELS[self.segment.alias]["voices"]
        return [
            TTSVoiceInfo(v["id"], v["name"], v["language"], self.provider_name, False)
            for v in voices
            if not language or language == v["language"]
        ]

    def _active(self, lease):
        segment = self.segment
        pin = MODELS[segment.alias]
        current = require_configured_model(
            pin["key"],
            revision=pin["revision"],
            operation="tts",
            language=segment.language,
            voice_id=segment.voice_id,
        )
        return (
            current == self.selection
            and lease == self.lease
            and lease.key == segment.key
            and self.recheck_grant(lease, current) is True
        )

    def synthesize_segment(self, *, blocks, language, voice_id, audio_format="aac"):
        if (
            tuple(blocks) != self.segment.blocks
            or language != self.segment.language
            or voice_id != self.segment.voice_id
            or audio_format != "mp3"
            or not self.estimate.is_finite()
            or self.estimate <= 0
        ):
            raise Unsupported("Unsupported or unquoted private segment")
        if not self._active(self.lease):
            raise Cancelled("No current grant")
        # A release must separately reserve a verified budget through the existing host.
        # Today no authorized SKU exists, so ordinary production use stops here or earlier.
        assert_billing_allowed(
            self.provider_name,
            require_commercial_verified=True,
            estimated_cost_usd=float(self.estimate),
        )
        audio = render(
            self.segment,
            self.lease,
            recheck=self._active,
            apply=lambda speech: self.send_authorized_block(self.selection, speech),
        )
        result = result_for(audio, self.segment.alias, self.estimate)
        if not self._active(self.lease):
            raise Cancelled("Grant no longer current")
        return result
