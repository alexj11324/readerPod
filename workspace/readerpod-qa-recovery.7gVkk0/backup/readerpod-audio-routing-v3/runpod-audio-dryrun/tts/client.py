"""An offline-testable segment bridge for ReaderPod. Does not initiate network or billing."""

from __future__ import annotations

import hashlib
import json
import subprocess
import time
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from typing import Protocol

from common.media import Lease, media_key

from .adapter import MAX_CHARS, MAX_SECONDS, Speech, Unsupported, Wave
from .profile import MODELS


class Cancelled(Exception):
    pass


class Block(Protocol):
    locator_id: str
    text: str


@dataclass(frozen=True)
class Segment:
    owner_id: str = field(repr=False)
    article_id: str = field(repr=False)
    content_version: int
    alias: str
    language: str
    voice_id: str
    blocks: tuple[Block, ...] = field(repr=False)
    translation_version: int | None = None

    def envelope(self) -> dict:
        if not self.blocks or sum(len(block.text) for block in self.blocks) > MAX_CHARS:
            raise Unsupported(
                "Use ReaderPod canonical block segmentation; never truncate"
            )
        if any(not b.locator_id for b in self.blocks) or len(
            {b.locator_id for b in self.blocks}
        ) != len(self.blocks):
            raise Unsupported("Missing or duplicated canonical locator")
        if self.translation_version is not None and (
            type(self.translation_version) is not int or self.translation_version < 1
        ):
            raise Unsupported("Invalid translation version")
        for block in self.blocks:
            Speech(self.alias, self.language, self.voice_id, block.text)
        model = MODELS[self.alias]
        source = json.dumps(
            [[b.locator_id, b.text] for b in self.blocks],
            ensure_ascii=False,
            separators=(",", ":"),
        ).encode()
        return {
            "operation": "tts",
            "owner_id": self.owner_id,
            "article_id": self.article_id,
            "content_version": self.content_version,
            "source_sha256": hashlib.sha256(source).hexdigest(),
            "model_id": model["id"],
            "model_revision": model["revision"],
            "language": self.language,
            "params": {
                "voice": self.voice_id,
                "engine_revision": model["engine"]["revision"],
                "task": "IP" if self.alias == "ming" else "CustomVoice",
                "translation_version": self.translation_version,
                "sample_rate": model["sample_rate"],
                "output_contract": "named-whole-block-pcm16-mono-mp3-v2",
            },
        }

    @property
    def key(self):
        return media_key(self.envelope())

    def private_object(
        self, scoped_key: Callable[..., str], *, retain: bool = False
    ) -> str | None:
        if retain is not True:
            return None
        scoped = scoped_key(
            namespace="tts",
            content_id=self.key,
            content_version=self.content_version,
            language=self.language,
            model_or_voice=self.voice_id,
            visibility_zone="private",
            owner_user_id=self.owner_id,
        )
        if not scoped.startswith(f"tts/zone_c:user:{self.owner_id}/"):
            raise Unsupported("Unscoped audio destination")
        digest = scoped.rsplit("/", 1)[-1]
        if len(digest) != 32 or any(c not in "0123456789abcdef" for c in digest):
            raise Unsupported("Noncanonical cache destination")
        return f"private/{self.owner_id}/tts/v2/{digest}.mp3"


def verified_wave(
    alias: str, status: int, headers: Mapping[str, str], payload: bytes
) -> Wave:
    rate = MODELS[alias]["sample_rate"]
    normalized = {k.lower(): v for k, v in headers.items()}
    if (
        status != 200
        or normalized.get("content-type") != "application/octet-stream"
        or normalized.get("x-audio-format") != "pcm-s16le-mono"
        or normalized.get("x-audio-sample-rate") != str(rate)
        or normalized.get("x-audio-frames") != str(len(payload) // 2)
        or normalized.get("x-audio-sha256") != hashlib.sha256(payload).hexdigest()
    ):
        raise Unsupported("Unverified or truncated reply")
    return Wave(payload, rate)


def encode_mp3(wave: Wave) -> bytes:
    result = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-f",
            "s16le",
            "-ar",
            str(wave.rate),
            "-ac",
            "1",
            "-i",
            "pipe:0",
            "-map_metadata",
            "-1",
            "-c:a",
            "libmp3lame",
            "-b:a",
            "96k",
            "-threads",
            "1",
            "-f",
            "mp3",
            "pipe:1",
        ],
        input=wave.pcm,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
        check=True,
    )
    if not result.stdout:
        raise Unsupported("Missing encoded frames")
    return result.stdout


@dataclass(frozen=True)
class Render:
    wave: Wave = field(repr=False)
    duration_ms: int
    char_count: int
    timestamp_cues: tuple[dict, ...] = field(repr=False)
    first_complete_block_ms: int
    elapsed_ms: int


def render(
    segment: Segment,
    lease: Lease,
    *,
    recheck: Callable[[Lease], bool],
    apply: Callable[[Speech], Wave],
    clock: Callable[[], float] = time.monotonic,
) -> Render:
    """No retries, fallback, storage or partial cache promotion.

    The host supplies a short-lived admission/owner/erasure + job attempt check
    before and after every original block. Persist only after final atomic recheck.
    """

    def check():
        if segment.key != lease.key or recheck(lease) is not True:
            raise Cancelled("Owner, service grant or active attempt unavailable")

    started = clock()
    first_ms = None
    frames = cursor = 0
    rate = MODELS[segment.alias]["sample_rate"]
    waves, cues = [], []
    check()
    for block in segment.blocks:
        check()
        result = apply(
            Speech(segment.alias, segment.language, segment.voice_id, block.text)
        )
        check()
        if result.rate != rate or result.frames + frames > MAX_SECONDS * rate:
            raise Unsupported("Unexpected sample rate or excessive segment")
        if first_ms is None:
            first_ms = int((clock() - started) * 1000)
        waves.append(result.pcm)
        frames += result.frames
        end = round(frames * 1000 / rate)
        cues.append({"locator_id": block.locator_id, "start_ms": cursor, "end_ms": end})
        cursor = end
    check()
    return Render(
        Wave(b"".join(waves), rate),
        cursor,
        sum(len(b.text) for b in segment.blocks),
        tuple(cues),
        first_ms,
        int((clock() - started) * 1000),
    )
