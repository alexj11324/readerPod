"""Thin named-preset calls to pinned upstream Python APIs; no inference scheduler."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from typing import Any

from .profile import MODELS, check_snapshot, snapshot

LANGUAGES = {
    "en-US": "English",
    "en-GB": "English",
    "zh-CN": "Chinese",
    "ja-JP": "Japanese",
    "ko-KR": "Korean",
}
MAX_CHARS = 1200  # ReaderPod's existing canonical block group budget; never truncate.
MAX_SECONDS = 300
FIELDS = frozenset(
    {"operation", "model_key", "model_revision", "language", "voice_id", "text"}
)


class Unsupported(ValueError):
    """Refuse the selected model or voice, not a reason to route elsewhere."""


@dataclass(frozen=True)
class Speech:
    alias: str
    language: str
    voice_id: str
    text: str = field(repr=False)

    def __post_init__(self):
        model = MODELS.get(self.alias)
        if (
            not model
            or self.language not in LANGUAGES
            or not any(
                v["id"] == self.voice_id and v["language"] == self.language
                for v in model["voices"]
            )
            or type(self.text) is not str
            or not self.text.strip()
            or "\0" in self.text
            or len(self.text) > MAX_CHARS
        ):
            raise Unsupported("Unsupported named speech request")

    @classmethod
    def parse(cls, alias: str, wire: dict) -> Speech:
        model = MODELS.get(alias)
        if (
            not model
            or type(wire) is not dict
            or set(wire) != FIELDS
            or any(type(value) is not str for value in wire.values())
            or wire["operation"] != "tts"
            or wire["model_key"] != model["key"]
            or wire["model_revision"] != model["revision"]
        ):
            raise Unsupported("Wrong named model or operation")
        return cls(alias, wire["language"], wire["voice_id"], wire["text"])

    def wire(self):
        pin = MODELS[self.alias]
        return {
            "operation": "tts",
            "model_key": pin["key"],
            "model_revision": pin["revision"],
            "language": self.language,
            "voice_id": self.voice_id,
            "text": self.text,
        }


@dataclass(frozen=True)
class Wave:
    pcm: bytes = field(repr=False)
    rate: int

    def __post_init__(self):
        if (
            self.rate not in {24000, 44100}
            or type(self.pcm) is not bytes
            or len(self.pcm) % 2
            or not self.rate // 50 <= len(self.pcm) <= self.rate * MAX_SECONDS * 2
        ):
            raise Unsupported("Invalid complete waveform")

    @property
    def frames(self):
        return len(self.pcm) // 2


def _pcm(samples: Any, rate: int) -> Wave:
    import numpy as np

    array = np.asarray(samples, dtype=np.float32)
    if (
        array.ndim != 1
        or not 0 < array.size <= rate * MAX_SECONDS
        or not np.isfinite(array).all()
        or not np.any(np.abs(array) > 1 / 32768)
    ):
        raise Unsupported("Incomplete, silent or invalid mono output")
    data = np.rint(np.clip(array, -1, 1) * 32767).astype("<i2").tobytes()
    return Wave(data, rate)


class NamedRuntime:
    def __init__(self, alias: str, engine: Any):
        self.alias = alias
        self.pin = MODELS[alias]
        self.engine = engine

    def speak(self, item: Speech) -> Wave:
        if item.alias != self.alias:
            raise Unsupported("This service has no such model")
        if self.alias == "ming":
            # Native IP is the official built-in preset task. No reference audio.
            result = self.engine.synthesize(
                task="IP",
                text=item.text,
                controls={"ip": item.voice_id},
                use_zero_spk_emb=True,
            )
            if (
                self.engine.sample_rate != self.pin["sample_rate"]
                or result.ndim != 2
                or result.shape[0] != 1
            ):
                raise Unsupported("Unexpected Ming output")
            return _pcm(
                result[0].detach().float().cpu().numpy(), self.pin["sample_rate"]
            )
        if self.alias == "qwen":
            results, rate = self.engine.generate_custom_voice(
                text=item.text,
                language=LANGUAGES[item.language],
                speaker=item.voice_id,
                non_streaming_mode=True,
            )
            if rate != self.pin["sample_rate"] or len(results) != 1:
                raise Unsupported("Unexpected CustomVoice output")
            return _pcm(results[0], rate)
        raise Unsupported("Unregistered model")


def load_cached_engine(alias: str) -> NamedRuntime:
    """For a future approved build, never called by the app, default service or dry-run.

    The container must have exactly one separately reviewed upstream environment.
    The loader never chooses a remote repository, starts an endpoint, or switches models.
    """
    pin = MODELS[alias]
    if (
        os.environ.get("READERPOD_MODEL_KEY") != pin["key"]
        or os.environ.get("READERPOD_MODEL_REVISION") != pin["revision"]
        or os.environ.get("HF_HUB_OFFLINE") != "1"
        or os.environ.get("TRANSFORMERS_OFFLINE") != "1"
    ):
        raise Unsupported("Expected pinned offline service environment")
    path = snapshot(alias)
    check_snapshot(alias, path)
    if alias == "ming":
        from ming_tts import MingTTS

        return NamedRuntime(
            alias,
            MingTTS(
                model_path=str(path),
                device="cuda:0",
                text_normalization=True,
                cache_prompts=False,
            ),
        )
    if alias == "qwen":
        import torch
        from qwen_tts import Qwen3TTSModel

        return NamedRuntime(
            alias,
            Qwen3TTSModel.from_pretrained(
                str(path),
                device_map="cuda:0",
                dtype=torch.bfloat16,
                local_files_only=True,
            ),
        )
    raise Unsupported("Unregistered model")
