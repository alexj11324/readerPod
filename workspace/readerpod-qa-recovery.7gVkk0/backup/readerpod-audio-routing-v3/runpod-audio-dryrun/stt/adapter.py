"""Offline ReaderPod↔Cohere wire contract. No socket, endpoint, or native API changes."""

from __future__ import annotations

import csv
import hashlib
import json
import math
import re
import subprocess
import wave
from dataclasses import asdict, dataclass
from decimal import Decimal
from pathlib import Path

import httpx
from apps.audio.tts_providers import FishAudioSTTService
from apps.core.provider_governance import build_scoped_cache_key
from apps.extraction.transcripts import TranscriptTrack

from common.media import Lease, media_key

PLAN = json.loads(Path(__file__).with_name("profiles.json").read_text())
MODEL = PLAN["model"]
RPC = PLAN["transport"]
RATE = RPC["sample_rate"]
PARAMS = {
    "transport": "ffmpeg_pcm16_mono_16k_v1",
    "page_seconds": RPC["page_seconds"],
    "timestamps": "word",
    "verbatim": False,
    "image": PLAN["image"]["amd64"],
}


def checked_key(envelope: dict) -> str:
    key = media_key(envelope)
    if (
        envelope["operation"] != "stt"
        or envelope["model_id"] != MODEL["id"]
        or envelope["model_revision"] != MODEL["revision"]
        or envelope["language"] not in [*MODEL["languages"], "auto"]
        or envelope["params"] != PARAMS
        or type(envelope["params"]["verbatim"]) is not bool
    ):
        raise ValueError("Unsupported transcription contract")
    return key


def private_slot(envelope: dict) -> str:
    # Server-only. The opaque cache identity and this path never reach a GPU.
    return build_scoped_cache_key(
        namespace="stt/v3",
        content_id=checked_key(envelope),
        content_version=envelope["content_version"],
        language=envelope["language"],
        model_or_voice=MODEL["id"],
        visibility_zone="private",
        owner_user_id=envelope["owner_id"],
    )


def verify_lease(current: Lease, callback: Lease, state: str, envelope: dict, allowed: bool):
    # In production, resolve allowed and the current edition from the
    # authenticated ReaderPod principal inside the same job/owner lock.
    if not allowed or checked_key(envelope) != current.key or not current.accepts(callback, state):
        raise PermissionError("No live grant for this attempt")


@dataclass(frozen=True)
class Page:
    index: int
    offset: int  # absolute PCM samples, never accumulated float seconds
    frames: int
    source: Path

    @property
    def duration(self) -> float:
        return self.frames / RATE

    def wav(self, dest: Path) -> Path:
        # A segment's intermediate FLAC header can report the entire episode
        # duration or no duration. Verify the actual PCM count before dispatch.
        _ffmpeg(
            "-protocol_whitelist",
            "file",
            "-i",
            str(self.source),
            "-map",
            "0:a:0",
            "-ar",
            str(RATE),
            "-ac",
            "1",
            "-map_metadata",
            "-1",
            "-fflags",
            "+bitexact",
            "-flags:a",
            "+bitexact",
            "-c:a",
            "pcm_s16le",
            "-f",
            "wav",
            str(dest),
        )
        with wave.open(str(dest), "rb") as stream:
            if (
                stream.getnchannels() != 1
                or stream.getsampwidth() != 2
                or stream.getframerate() != RATE
                or stream.getnframes() != self.frames
                or dest.stat().st_size >= RPC["max_body_bytes"]
            ):
                raise ValueError("Incomplete or oversize page")
        return dest


def _ffmpeg(*args: str) -> None:
    # Local, isolated test media only. No shell, remote sources or playlists.
    subprocess.run(
        ["ffmpeg", "-nostdin", "-n", "-hide_banner", "-loglevel", "error", "-threads", "1", *args],
        check=True,
        timeout=90,
    )


def pages(source: Path, directory: Path, envelope: dict) -> list[Page]:
    """FFmpeg's segment muxer for the 30 MB transport ceiling, not ASR/VAD."""
    checked_key(envelope)
    with source.open("rb") as raw:
        if hashlib.file_digest(raw, "sha256").hexdigest() != envelope["source_sha256"]:
            raise ValueError("Source changed; request fresh authorization")
    directory.mkdir(mode=0o700)
    listing = directory / "offsets.csv"
    _ffmpeg(
        "-protocol_whitelist",
        "file",
        "-i",
        str(source),
        "-map",
        "0:a:0",
        "-map_metadata",
        "-1",
        "-ar",
        str(RATE),
        "-ac",
        "1",
        "-sample_fmt",
        "s16",
        "-af",
        f"aresample={RATE},asettb=1/{RATE},asetpts=N",
        "-c:a",
        "flac",
        "-compression_level",
        "1",
        "-fflags",
        "+bitexact",
        "-flags:a",
        "+bitexact",
        "-f",
        "segment",
        "-segment_format",
        "flac",
        "-segment_time",
        str(RPC["page_seconds"]),
        "-segment_list",
        str(listing),
        "-segment_list_type",
        "csv",
        "-reset_timestamps",
        "1",
        str(directory / "part-%05d.flac"),
    )
    result: list[Page] = []
    cursor = 0
    with listing.open(newline="") as stream:
        for index, (name, start, end) in enumerate(csv.reader(stream)):
            begin, finish = (round(Decimal(value) * RATE) for value in (start, end))
            if (
                name != f"part-{index:05d}.flac"
                or begin != cursor
                or not 0 < finish - begin <= RATE * (RPC["page_seconds"] + 1)
            ):
                raise ValueError("Discontinuous or malformed transport manifest")
            result.append(Page(index, begin, finish - begin, directory / name))
            cursor = finish
    if not result:
        raise ValueError("Empty episode")
    return result


def multipart(envelope: dict, wav: Path, endpoint_id: str, gateway_token: str) -> httpx.Request:
    """Build only; caller must source the endpoint ID and key from trusted server config."""
    checked_key(envelope)
    if not re.fullmatch("[a-z0-9]{6,63}", endpoint_id) or not re.fullmatch(
        r"[!-~]{8,512}", gateway_token
    ):
        raise ValueError("Invalid endpoint or gateway authorization")
    data = {
        "model": RPC["model"],
        "response_format": RPC["response_format"],
        "timestamp_granularities[]": RPC["timestamp_granularities[]"],
    }
    if envelope["language"] != "auto":
        data["language"] = envelope["language"]
    if not 44 < wav.stat().st_size < RPC["max_body_bytes"] - 4096:
        raise ValueError("Transport byte limit")
    request = httpx.Request(
        "POST",
        f"https://{endpoint_id}.api.runpod.ai{RPC['request_path']}",
        headers={"Authorization": f"Bearer {gateway_token}"},
        data=data,
        files={"file": ("audio.wav", wav.read_bytes(), "audio/wav")},
    )
    if int(request.headers["Content-Length"]) > RPC["max_body_bytes"]:
        raise ValueError("Multipart limit exceeded")
    return request


def parse_page(page: Page, response: dict, language: str) -> dict:
    """Preserve provider alignment; no interpolation, ASR, or fabricated speaker labels."""
    if not isinstance(response, dict) or not isinstance(response.get("text"), str):
        raise TypeError("Unrecognized upstream response")
    if len(json.dumps(response, ensure_ascii=False).encode()) > RPC["max_reply_bytes"]:
        raise ValueError("Oversize upstream reply")
    words = response.get("words")
    detected = response.get("language", language)
    if detected not in MODEL["languages"] or (language != "auto" and detected != language):
        raise ValueError("Unverified response language")
    if not isinstance(words, list) or bool(response["text"].strip()) != bool(words):
        raise ValueError("Missing requested word timestamps")
    previous = -1.0
    mapped = []
    for word in words:
        if (
            not isinstance(word, dict)
            or not isinstance(word.get("word"), str)
            or not word["word"].strip()
        ):
            raise ValueError("Missing aligned token")
        start, end = word.get("start"), word.get("end")
        if (
            any(type(x) not in (int, float) or not math.isfinite(x) for x in (start, end))
            or not 0 <= start <= end <= page.duration
            or start < previous
        ):
            raise ValueError("Invalid provider timing")
        previous = start
        mapped.append({"start": start, "end": end, "text": word["word"]})
    # Existing ReaderPod punctuation/CJK display grouping only. No Fish
    # instance, credentials, billing, download or inference are involved.
    segments = [asdict(s) for s in FishAudioSTTService._coalesce_word_segments(mapped)]
    if words and not segments:
        raise ValueError("Transcript cannot be represented by the existing reader")
    offset_ms = round(Decimal(page.offset) * 1000 / RATE)
    for row in segments:
        row["start_ms"] += offset_ms
        row["end_ms"] += offset_ms
    return {"text": response["text"], "segments": segments, "language": detected}


def as_track(envelope: dict, results: list[dict]) -> TranscriptTrack:
    checked_key(envelope)
    languages = {part["language"] for part in results if part["text"].strip()}
    if envelope["language"] == "auto" and languages == {"en", "zh"}:
        # Standard BCP-47 multiple-language marker, not a translation or a
        # language guess. Preserve actual text/timing; never relaunch a page.
        lang = "mul"
    elif (len(languages) == 1 and languages <= set(MODEL["languages"])
            and (envelope["language"] == "auto" or envelope["language"] in languages)):
        lang = languages.pop()
    else:
        raise ValueError("No verified source-language projection")
    return TranscriptTrack(
        audio_language=lang,
        transcript_language=lang,
        source_kind="stt",
        is_translated_track=False,
        audio_version_hash=envelope["source_sha256"],
        provider_name="runpod-cohere-dryrun",
        segments=[row for part in results for row in part["segments"]],
    )


def native_result(resolved, results: list[dict], frames: int) -> dict:
    """After the existing resolver's quality checks. Private evidence stays server side."""
    if not resolved or resolved.source_kind != "stt" or resolved.is_translated_track:
        raise ValueError("Not an accepted transcription")
    return {
        "provider": resolved.provider_name,
        "model": MODEL["id"],
        "duration_seconds": frames / RATE,
        "language": resolved.transcript_language,
        "text": "\n".join(row["text"] for row in results if row["text"]),
        "segments": [
            {"start_ms": s.start_ms, "end_ms": s.end_ms, "text": s.text, "speaker": s.speaker}
            for s in resolved.segments
        ],
    }


def cost(profile: str, worker_windows_seconds: list[float], ready_audio_seconds: int) -> Decimal:
    """Compute-only scenario from *billed worker intervals*, not summed request latency."""
    if not worker_windows_seconds or not ready_audio_seconds > 0:
        raise ValueError("No measured interval or completed audio")
    if any(
        type(n) not in (int, float) or not math.isfinite(n) or n <= 0
        for n in worker_windows_seconds
    ):
        raise ValueError("Invalid measured interval")
    total_billed = sum(math.ceil(t) for t in worker_windows_seconds)
    return Decimal(PLAN["profiles"][profile]["hourly_usd"]) * total_billed / ready_audio_seconds
