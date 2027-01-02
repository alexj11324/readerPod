from __future__ import annotations

import json
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from types import SimpleNamespace

import httpx
import pytest
from django.http import StreamingHttpResponse
from django.test import RequestFactory

from apps.audio.api import TranscribeRequestSchema, transcribe_missing_transcript
from apps.audio.tts_providers import (
    MAX_STT_AUDIO_BYTES,
    FishAudioSTTService,
    FishSTTError,
    UnifiedTTSService,
)


def _configure_gateway_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")


def _set_billing_clock(monkeypatch: pytest.MonkeyPatch, when: datetime) -> None:
    """Set only provider governance's wall clock, leaving all retry/timeout clocks real."""
    from apps.core import provider_governance

    class BillingClock(datetime):
        @classmethod
        def now(cls, tz=None):
            return when.astimezone(tz) if tz is not None else when.replace(tzinfo=None)

    monkeypatch.setattr(provider_governance, "datetime", BillingClock)


@pytest.fixture
def historical_fish_promo(monkeypatch: pytest.MonkeyPatch) -> None:
    _set_billing_clock(monkeypatch, datetime(2027, 1, 1, 7, 59, 59, 999999, tzinfo=timezone.utc))


def test_unified_tts_routes_exclusively_via_cloudflare_ai_gateway(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)

    tts = UnifiedTTSService()
    assert tts.is_gateway_configured is True
    assert tts._gateway_url("custom-fish-audio", "v1/tts") == (
        "https://gateway.ai.cloudflare.com/v1/acc-test-123/readerpod-gw/custom-fish-audio/v1/tts"
    )
    assert tts._gateway_url("custom-xiaomi-mimo", "v1/audio/speech") == (
        "https://gateway.ai.cloudflare.com/v1/acc-test-123/readerpod-gw/custom-xiaomi-mimo/v1/audio/speech"
    )
    headers = tts._gateway_headers()
    assert headers["cf-aig-authorization"] == "Bearer gw-token-xyz"
    assert "Authorization" not in headers


@pytest.mark.usefixtures("historical_fish_promo")
def test_unified_tts_stream_fish_audio_and_mimo_yield_chunks(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)
    captured: list[dict] = []

    class StubStreamResp:
        status_code = 200

        def raise_for_status(self) -> None:
            return None

        def iter_bytes(self):
            yield b"chunk-1"
            yield b""
            yield b"chunk-2"

    @contextmanager
    def fake_stream(method: str, url: str, **kwargs):
        captured.append({"method": method, "url": url, **kwargs})
        yield StubStreamResp()

    monkeypatch.setattr(httpx, "stream", fake_stream)

    tts = UnifiedTTSService()
    fish_chunks = list(tts.stream_fish_audio("Hello world", reference_id="ref_123", language="en"))
    assert fish_chunks == [b"chunk-1", b"chunk-2"]
    assert captured[0]["headers"]["model"] == "s3-pro-free"
    assert captured[0]["json"]["condition_on_previous_chunks"] is True
    assert captured[0]["json"]["language"] == "en"

    from apps.core.provider_governance import PaidFallbackNotApprovedError

    with pytest.raises(PaidFallbackNotApprovedError):
        list(tts.stream_mimo_tts("Hello MiMo", voice_id="mimo_v26_aria", allow_paid_fallback=True))

    # Also test stream_edge_tts chunk streaming with stubbed edge_tts.Communicate
    import sys

    class StubCommunicate:
        def __init__(self, text: str, voice: str) -> None:
            self.text = text
            self.voice = voice

        async def stream(self):
            yield {"type": "audio", "data": b"edge-1"}
            yield {"type": "WordBoundary", "offset": 0}
            yield {"type": "audio", "data": b"edge-2"}

    monkeypatch.setitem(sys.modules, "edge_tts", SimpleNamespace(Communicate=StubCommunicate))
    assert list(tts.stream_edge_tts("Hello Edge", voice_id="en-US-AriaNeural")) == [b"edge-1", b"edge-2"]


def test_fish_audio_stt_uses_transcribe_2_pro_via_cloudflare_ai_gateway(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)

    stt = FishAudioSTTService()
    assert stt.is_configured is True
    assert stt.asr_endpoint() == (
        "https://gateway.ai.cloudflare.com/v1/acc-test-123/readerpod-gw/custom-fish-audio/v1/asr"
    )
    headers = stt.asr_headers()
    assert headers["model"] == "transcribe-2-pro"
    assert headers["cf-aig-authorization"] == "Bearer gw-token-xyz"
    assert "Authorization" not in headers


def test_fish_stt_direct_multipart_sends_official_options_and_sanitized_keyterms(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)
    captured: dict = {}

    class StubResp:
        status_code = 200

        def raise_for_status(self) -> None:
            return None

        def json(self) -> dict:
            return {
                "text": "你好，欢迎收听 ReaderPod。",
                "language": "Chinese",
                "language_code": "zh",
                "duration": 1.2,
                "speaker_turns": [
                    {"speaker": "speaker:0", "text": "你好，欢迎收听 ReaderPod。", "start": 0.24, "end": 1.15},
                    {"speaker": "speaker:1", "text": "很高兴来到节目！", "start": 1.2, "end": 2.4},
                ],
                "segments": [
                    {"text": "你", "start": 0.24, "end": 0.35},
                    {"text": "好", "start": 0.35, "end": 0.5},
                ],
            }

    def fake_post(url: str, *, headers: dict, files: dict, data: dict, timeout) -> StubResp:
        captured["url"] = url
        captured["headers"] = headers
        captured["files"] = files
        captured["data"] = data
        captured["timeout"] = timeout
        return StubResp()

    monkeypatch.setattr(httpx, "post", fake_post)

    stt = FishAudioSTTService()
    long_term = "A" * 70
    result = stt.transcribe_bytes(
        b"mp3-bytes",
        language="zh-Hans",
        verbatim=True,
        keyterms=["ReaderPod, [Beta]", "Folio {AI}", "ReaderPod Beta", long_term, "   "],
        allow_paid_fallback=True,
        use_direct_fish_fallback=True,
    )

    assert captured["headers"]["model"] == "transcribe-2-pro"
    assert captured["data"]["ignore_timestamps"] == "false"
    assert captured["data"]["diarize"] == "auto"
    assert captured["data"]["text_format"] == "written"
    assert captured["data"]["verbatim"] == "true"
    assert captured["data"]["tag_audio_events"] == "false"
    assert captured["data"]["language"] == "zh"
    assert captured["data"]["keyterms"] == ["ReaderPod Beta", "Folio AI", "A" * 50]
    assert isinstance(captured["timeout"], httpx.Timeout)
    assert captured["timeout"].read == 600.0

    # Prefers speaker_turns over word-level segments and maps speaker:0 -> Speaker 1
    assert result["language"] == "zh"
    assert result["segments"] == [
        {"start_ms": 240, "end_ms": 1150, "text": "你好，欢迎收听 ReaderPod。", "speaker": "Speaker 1"},
        {"start_ms": 1200, "end_ms": 2400, "text": "很高兴来到节目！", "speaker": "Speaker 2"},
    ]


def test_fish_stt_coalesces_word_level_segments_and_extracts_inline_speakers() -> None:
    words = [
        {"text": "<|speaker:0|>", "startSecond": 0.0, "endSecond": 0.05},
        {"text": "Welcome", "startSecond": 0.1, "endSecond": 0.3},
        {"text": "back", "startSecond": 0.31, "endSecond": 0.45},
        {"text": "to", "startSecond": 0.46, "endSecond": 0.55},
        {"text": "the", "startSecond": 0.56, "endSecond": 0.65},
        {"text": "show", "startSecond": 0.66, "endSecond": 0.9},
        {"text": "everyone.", "startSecond": 0.91, "endSecond": 1.2},
        # Pause > 1.2s forces turn split
        {"text": "Today", "startSecond": 2.8, "endSecond": 3.0},
        {"text": "we", "startSecond": 3.01, "endSecond": 3.1},
        {"text": "discuss", "startSecond": 3.11, "endSecond": 3.4},
        {"text": "streaming.", "startSecond": 3.41, "endSecond": 3.8},
        # Speaker change forces turn split
        {"text": "<|speaker:1|> Thanks", "startSecond": 3.9, "endSecond": 4.2},
        {"text": "for", "startSecond": 4.21, "endSecond": 4.35},
        {"text": "having", "startSecond": 4.36, "endSecond": 4.6},
        {"text": "me!", "startSecond": 4.61, "endSecond": 4.9},
    ]
    stt = FishAudioSTTService()
    result = stt._format_result(
        {"text": "Welcome back", "language": "English", "durationInSeconds": 5.0, "segments": words},
        provider="vercel_ai_gateway",
        model=stt.VERCEL_MODEL_ID,
    )
    assert result["language"] == "en"
    assert result["segments"] == [
        {"start_ms": 100, "end_ms": 1200, "text": "Welcome back to the show everyone.", "speaker": "Speaker 1"},
        {"start_ms": 2800, "end_ms": 3800, "text": "Today we discuss streaming.", "speaker": "Speaker 1"},
        {"start_ms": 3900, "end_ms": 4900, "text": "Thanks for having me!", "speaker": "Speaker 2"},
    ]


def test_fish_stt_language_normalization_and_auto_omission() -> None:
    assert FishAudioSTTService._normalize_language_hint("auto") is None
    assert FishAudioSTTService._normalize_language_hint("zh-Hans") == "zh"
    assert FishAudioSTTService._normalize_language_hint("English") == "en"
    assert FishAudioSTTService._normalize_response_language({"language": "Chinese"}) == "zh-Hans"
    assert FishAudioSTTService._normalize_response_language({"language": "English"}) == "en"
    assert (
        FishAudioSTTService._normalize_response_language({"language_code": "ja", "language": "Japanese"})
        == "ja"
    )
    assert len(FishAudioSTTService._sanitize_keyterms([f"term-{i}" for i in range(200)])) == 128


@pytest.mark.usefixtures("historical_fish_promo")
def test_fish_stt_retry_policy_retries_429_and_5xx_never_400_or_413(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)
    monkeypatch.setattr(time, "sleep", lambda _s: None)

    # 1. Retryable 429 -> 503 -> 200 succeeds
    attempts = 0

    class Resp:
        def __init__(self, status_code: int, body: dict):
            self.status_code = status_code
            self._body = body
            self.headers: dict[str, str] = {}
            self.text = json.dumps(body)

        def raise_for_status(self) -> None:
            return None

        def json(self) -> dict:
            return self._body

    def fake_post_retry(url: str, **kwargs):
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            return Resp(429, {"status": 429, "code": "rate_limited", "message": "Slow down"})
        if attempts == 2:
            return Resp(503, {"status": 503, "code": "upstream_error", "message": "Temporary error"})
        return Resp(200, {"text": "Recovered.", "language_code": "en", "segments": []})

    monkeypatch.setattr(httpx, "post", fake_post_retry)
    stt = FishAudioSTTService()
    recovered = stt.transcribe_bytes(b"mp3-bytes")
    assert attempts == 3
    assert recovered["text"] == "Recovered."

    # 2. Non-retryable 400 audio_too_long fails on first attempt with structured FishSTTError
    attempts = 0

    def fake_post_too_long(url: str, **kwargs):
        nonlocal attempts
        attempts += 1
        return Resp(
            400,
            {"status": 400, "code": "audio_too_long", "message": "Audio exceeds 60 minute limit"},
        )

    monkeypatch.setattr(httpx, "post", fake_post_too_long)
    with pytest.raises(FishSTTError) as exc_info:
        stt.transcribe_bytes(b"mp3-bytes", allow_paid_fallback=True)
    assert attempts == 1
    assert exc_info.value.status_code == 400
    assert exc_info.value.error_code == "audio_too_long"


def test_fish_stt_download_enforces_60mib_cap_on_header_and_chunks(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)
    stt = FishAudioSTTService()

    # 1. Oversized Content-Length aborts before reading chunks
    chunks_read = 0

    class OversizedHeaderResp:
        status_code = 200
        headers = {"content-length": str(MAX_STT_AUDIO_BYTES + 1), "content-type": "audio/mpeg"}

        def iter_bytes(self):
            nonlocal chunks_read
            chunks_read += 1
            yield b"never-reached"

    @contextmanager
    def fake_stream_header(method: str, url: str, **kwargs):
        yield OversizedHeaderResp()

    monkeypatch.setattr(httpx, "stream", fake_stream_header)
    with pytest.raises(FishSTTError) as exc_header:
        stt.download_audio_url("https://cdn.example.com/huge.mp3")
    assert exc_header.value.status_code == 413
    assert exc_header.value.error_code == "request_too_large"
    assert chunks_read == 0

    # 2. Chunked stream without Content-Length aborts once cap exceeded
    monkeypatch.setattr(FishAudioSTTService, "MAX_AUDIO_BYTES", 1024)

    class OversizedStreamResp:
        status_code = 200
        headers = {"content-type": "audio/mpeg"}

        def iter_bytes(self):
            yield b"x" * 600
            yield b"x" * 600

    @contextmanager
    def fake_stream_chunks(method: str, url: str, **kwargs):
        yield OversizedStreamResp()

    monkeypatch.setattr(httpx, "stream", fake_stream_chunks)
    with pytest.raises(FishSTTError) as exc_chunk:
        stt.download_audio_url("https://cdn.example.com/stream.mp3")
    assert exc_chunk.value.status_code == 413
    assert exc_chunk.value.error_code == "request_too_large"


def test_transcribe_endpoint_sse_streaming_and_json_errors(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _configure_gateway_env(monkeypatch)
    monkeypatch.setattr(FishAudioSTTService, "HEARTBEAT_INTERVAL_SECONDS", 0.03)

    monkeypatch.setattr(
        FishAudioSTTService,
        "download_audio_url",
        lambda self, audio_url: (b"fake-audio-12345", "audio/mpeg", "ep.mp3"),
    )

    def slow_transcribe(self, audio_bytes: bytes, **kwargs) -> dict:
        time.sleep(0.08)
        return {
            "provider": "vercel_ai_gateway",
            "model": "fish-audio/transcribe-2-pro",
            "routed_via": "cloudflare_ai_gateway",
            "text": "Hello world. Second turn.",
            "language": "en",
            "duration_seconds": 4.2,
            "segments": [
                {"start_ms": 0, "end_ms": 1800, "text": "Hello world.", "speaker": "Speaker 1"},
                {"start_ms": 2000, "end_ms": 4200, "text": "Second turn.", "speaker": "Speaker 2"},
            ],
        }

    monkeypatch.setattr(FishAudioSTTService, "transcribe_bytes", slow_transcribe)

    rf = RequestFactory()
    sse_req = rf.post(
        "/v1/reader-audio/audio/transcribe",
        HTTP_ACCEPT="text/event-stream",
    )
    payload = TranscribeRequestSchema(audio_url="https://cdn.example.com/ep.mp3", language="en")
    resp = transcribe_missing_transcript(sse_req, payload)

    assert isinstance(resp, StreamingHttpResponse)
    assert resp["Content-Type"].startswith("text/event-stream")
    assert resp["Cache-Control"] == "no-cache"
    assert resp["X-Accel-Buffering"] == "no"

    raw_stream = b"".join(
        chunk.encode("utf-8") if isinstance(chunk, str) else chunk
        for chunk in resp.streaming_content
    ).decode("utf-8")
    events = [
        json.loads(line[len("data: ") :])
        for line in raw_stream.splitlines()
        if line.startswith("data: ")
    ]
    event_types = [e["type"] for e in events]
    assert event_types[0] == "status"
    assert events[0]["stage"] == "downloading"
    assert event_types[1] == "status"
    assert events[1]["stage"] == "transcribing"
    assert events[1]["audio_bytes"] == len(b"fake-audio-12345")
    assert "heartbeat" in event_types
    segment_events = [e for e in events if e["type"] == "segment"]
    assert len(segment_events) == 2
    assert segment_events[0]["index"] == 0
    assert segment_events[0]["total"] == 2
    assert segment_events[1]["segment"]["speaker"] == "Speaker 2"
    assert events[-1]["type"] == "done"
    assert events[-1]["text"] == "Hello world. Second turn."

    # Structured FishSTTError in JSON mode returns exact status + code
    def fail_too_long(self, audio_bytes: bytes, **kwargs):
        raise FishSTTError(400, "audio_too_long", "Exceeds 60 minute limit")

    monkeypatch.setattr(FishAudioSTTService, "transcribe_bytes", fail_too_long)

    json_req = SimpleNamespace(headers={"Accept": "application/json"})
    status, body = transcribe_missing_transcript(json_req, payload)
    assert status == 400
    assert body["code"] == "audio_too_long"

    # Structured FishSTTError in SSE mode emits error frame cleanly
    err_sse_resp = transcribe_missing_transcript(sse_req, payload)
    err_stream = b"".join(
        chunk.encode("utf-8") if isinstance(chunk, str) else chunk
        for chunk in err_sse_resp.streaming_content
    ).decode("utf-8")
    err_events = [
        json.loads(line[len("data: ") :])
        for line in err_stream.splitlines()
        if line.startswith("data: ")
    ]
    assert err_events[-1]["type"] == "error"
    assert err_events[-1]["code"] == "audio_too_long"


@pytest.mark.usefixtures("historical_fish_promo")
def test_stream_fish_audio_retries_429_before_first_byte_releases_slot_during_sleep_and_never_retries_400(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from apps.core.provider_governance import FISH_SHARED_CONCURRENCY_POOL

    _configure_gateway_env(monkeypatch)
    sleep_calls: list[float] = []
    slot_active_during_sleep: list[int] = []

    def fake_sleep(delay: float) -> None:
        sleep_calls.append(delay)
        slot_active_during_sleep.append(FISH_SHARED_CONCURRENCY_POOL._active_total)

    monkeypatch.setattr(time, "sleep", fake_sleep)

    attempts = 0

    class StubResp:
        def __init__(self, status_code: int, headers: dict[str, str] | None = None, chunks: list[bytes] | None = None):
            self.status_code = status_code
            self.headers = headers or {}
            self._chunks = chunks or []

        def raise_for_status(self) -> None:
            if self.status_code >= 400:
                req = httpx.Request("POST", "https://gateway.ai.cloudflare.com/v1/acc/gw/custom-fish-audio/v1/tts")
                resp = httpx.Response(self.status_code, headers=self.headers, request=req)
                raise httpx.HTTPStatusError("upstream error", request=req, response=resp)

        def iter_bytes(self):
            yield from self._chunks

    @contextmanager
    def fake_stream(method: str, url: str, **kwargs):
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            yield StubResp(429, headers={"Retry-After": "1"})
        elif attempts == 2:
            yield StubResp(503)
        else:
            yield StubResp(200, chunks=[b"chunk-a", b"chunk-b"])

    monkeypatch.setattr(httpx, "stream", fake_stream)
    tts = UnifiedTTSService()
    out = list(tts.stream_fish_audio("Retry 429 test", reference_id="ref_1"))
    assert out == [b"chunk-a", b"chunk-b"]
    assert attempts == 3
    assert len(sleep_calls) == 2
    assert slot_active_during_sleep == [0, 0], "Must release Fish concurrency slot during retry backoff sleep"
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0

    # Non-retryable 400 must fail immediately on attempt 1 (zero retries)
    attempts = 0

    @contextmanager
    def fake_stream_400(method: str, url: str, **kwargs):
        nonlocal attempts
        attempts += 1
        yield StubResp(400)

    monkeypatch.setattr(httpx, "stream", fake_stream_400)
    with pytest.raises(httpx.HTTPStatusError):
        list(tts.stream_fish_audio("Bad input", reference_id="ref_bad"))
    assert attempts == 1
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0

    # synthesize_fish_audio (_post_with_bounded_backoff) also never retries non-retryable 400
    post_attempts = 0

    def fake_post_400(url: str, **kwargs):
        nonlocal post_attempts
        post_attempts += 1
        return StubResp(400)

    monkeypatch.setattr(httpx, "post", fake_post_400)
    with pytest.raises(httpx.HTTPStatusError):
        tts.synthesize_fish_audio("Bad post input", reference_id="ref_bad")
    assert post_attempts == 1
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0


@pytest.mark.usefixtures("historical_fish_promo")
def test_stream_fish_audio_and_edge_tts_cancel_cleanly_without_leaking_slots_or_threads(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import sys
    import threading

    from apps.core.provider_governance import FISH_SHARED_CONCURRENCY_POOL

    _configure_gateway_env(monkeypatch)
    stream_exited = False

    class InfiniteResp:
        status_code = 200
        headers: dict[str, str] = {}

        def raise_for_status(self) -> None:
            return None

        def iter_bytes(self):
            for i in range(100):
                yield f"chunk-{i}".encode()

    @contextmanager
    def fake_stream(method: str, url: str, **kwargs):
        nonlocal stream_exited
        try:
            yield InfiniteResp()
        finally:
            stream_exited = True

    monkeypatch.setattr(httpx, "stream", fake_stream)
    tts = UnifiedTTSService()
    gen = tts.stream_fish_audio("Long stream cancelled early", reference_id="ref_cancel")
    assert next(gen) == b"chunk-0"
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 1
    gen.close()
    assert stream_exited is True
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0

    # Edge TTS early close must stop producer thread cleanly even with >100 chunks (>queue maxsize=32)
    producer_exited = threading.Event()

    class HugeEdgeCommunicate:
        def __init__(self, text: str, voice: str) -> None:
            self.text = text
            self.voice = voice

        async def stream(self):
            try:
                for i in range(200):
                    yield {"type": "audio", "data": f"edge-{i}".encode()}
            finally:
                producer_exited.set()

    monkeypatch.setitem(sys.modules, "edge_tts", SimpleNamespace(Communicate=HugeEdgeCommunicate))
    edge_gen = tts.stream_edge_tts("Long edge paragraph", voice_id="en-US-AriaNeural")
    assert next(edge_gen) == b"edge-0"
    edge_gen.close()
    assert producer_exited.wait(timeout=1.5), "Edge TTS producer thread must exit promptly on cancel"


def test_synthesize_speech_clip_maps_billing_concurrency_and_429_cleanly(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from apps.core.provider_governance import ConcurrencyLimitExceededError
    from readerpod.api import SynthesizeSpeechRequest, synthesize_speech_clip

    _configure_gateway_env(monkeypatch)
    rf = RequestFactory()
    req = rf.post("/v1/reader-audio/audio/synthesize")

    # 1. Unapproved MiMo -> HTTP 403 TTS_BILLING_NOT_APPROVED (not 502)
    resp_403 = synthesize_speech_clip(
        req,
        SynthesizeSpeechRequest(text="Hello", provider="xiaomi_mimo", voice_id="Chloe"),
    )
    assert resp_403.status_code == 403
    assert json.loads(resp_403.content)["code"] == "TTS_BILLING_NOT_APPROVED"

    # 2. Shared concurrency pool exhausted -> HTTP 429 + Retry-After
    def raise_pool_exhausted(self, *args, **kwargs):
        raise ConcurrencyLimitExceededError("Pool exhausted")

    monkeypatch.setattr(UnifiedTTSService, "stream_fish_audio", raise_pool_exhausted)
    resp_pool = synthesize_speech_clip(
        req,
        SynthesizeSpeechRequest(text="Hello", provider="fish_audio", voice_id="fish_en_aria", language="en"),
    )
    assert resp_pool.status_code == 429
    assert resp_pool["Retry-After"] == "2"
    assert json.loads(resp_pool.content)["code"] == "TTS_CONCURRENCY_LIMITED"

    # 3. Upstream 429 -> HTTP 429 preserving Retry-After
    def raise_upstream_429(self, *args, **kwargs):
        http_req = httpx.Request("POST", "https://gateway.ai.cloudflare.com/v1/acc/gw/custom-fish-audio/v1/tts")
        http_resp = httpx.Response(429, headers={"Retry-After": "4"}, request=http_req)
        raise httpx.HTTPStatusError("rate limited", request=http_req, response=http_resp)

    monkeypatch.setattr(UnifiedTTSService, "stream_fish_audio", raise_upstream_429)
    resp_429 = synthesize_speech_clip(
        req,
        SynthesizeSpeechRequest(text="Hello", provider="fish_audio", voice_id="fish_en_aria"),
    )
    assert resp_429.status_code == 429
    assert resp_429["Retry-After"] == "4"
    assert json.loads(resp_429.content)["code"] == "TTS_RATE_LIMITED"



@pytest.mark.parametrize("prefix", [0, 1, 2, 8])
@pytest.mark.parametrize("temporary", [429, 502, 503, 504, "timeout"])
@pytest.mark.usefixtures("historical_fish_promo")
def test_stream_retries_before_audio_and_never_replays_audible_bytes(monkeypatch, prefix, temporary):
    from apps.core.provider_governance import FISH_SHARED_CONCURRENCY_POOL

    _configure_gateway_env(monkeypatch)
    attempts = []
    pauses = []

    def pause(delay):
        assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0
        pauses.append(delay)

    def chunks():
        yield b""
        for i in range(prefix):
            yield bytes([i])
        raise httpx.ReadTimeout("stream interrupted")

    @contextmanager
    def upstream(method, url, **kwargs):
        attempts.append(url)
        if len(attempts) == 1 and temporary != "timeout":
            yield httpx.Response(temporary, request=httpx.Request(method, url))
        elif len(attempts) == 3:
            yield httpx.Response(200, content=b"complete", request=httpx.Request(method, url))
        else:
            yield SimpleNamespace(status_code=200, raise_for_status=lambda: None, iter_bytes=chunks)

    monkeypatch.setattr(time, "sleep", pause)
    monkeypatch.setattr(httpx, "stream", upstream)
    stream = UnifiedTTSService().stream_fish_audio("Narrated passage", reference_id="ref")
    if prefix:
        for i in range(prefix):
            assert next(stream) == bytes([i])
        with pytest.raises(httpx.ReadTimeout):
            next(stream)
        assert len(attempts) == (1 if temporary == "timeout" else 2)
    else:
        assert b"".join(stream) == b"complete"
        assert len(attempts) == 3
    assert len(pauses) == len(attempts) - 1
    assert FISH_SHARED_CONCURRENCY_POOL._active_total == 0


@pytest.mark.parametrize("temporary", [429, 500, 502, 503, 504])
@pytest.mark.parametrize("final", [200, 400, 401, 402, 403, 404, 413, 415, 422, 503])
@pytest.mark.usefixtures("historical_fish_promo")
def test_transcription_stops_at_permanent_failure_or_retry_limit(monkeypatch, temporary, final):
    _configure_gateway_env(monkeypatch)
    attempts = []
    pauses = []

    def upstream(url, **kwargs):
        status = temporary if not attempts else final
        attempts.append(status)
        payload = {"text": "Transcript", "segments": []} if status == 200 else {
            "status": status, "message": "Denied", "code": "fixture_error",
        }
        return httpx.Response(
            status, json=payload, headers={"Retry-After": "120"}, request=httpx.Request("POST", url),
        )

    monkeypatch.setattr(time, "sleep", pauses.append)
    monkeypatch.setattr(httpx, "post", upstream)
    service = FishAudioSTTService()
    if final == 200:
        assert service.transcribe_bytes(b"audio")["text"] == "Transcript"
    else:
        with pytest.raises(FishSTTError) as exc:
            service.transcribe_bytes(b"audio")
        assert exc.value.status_code == final
    assert attempts == [temporary, final] + ([final] if final == 503 else [])
    assert pauses == [8.0] * (len(attempts) - 1)


@pytest.mark.parametrize(
    "when",
    [datetime(2027, 1, 1, 8, tzinfo=timezone.utc), datetime(2027, 1, 2, tzinfo=timezone.utc)],
)
def test_fish_tts_and_stt_expiry_rejects_before_transport(monkeypatch, when):
    from apps.core.provider_governance import BudgetAdmissionError, BudgetRejectionReason

    _configure_gateway_env(monkeypatch)
    _set_billing_clock(monkeypatch, when)
    outbound_calls = []

    def unexpected_transport(*args, **kwargs):
        outbound_calls.append(args)
        raise AssertionError("Expired promotion must not call the provider")

    monkeypatch.setattr(httpx, "stream", unexpected_transport)
    monkeypatch.setattr(httpx, "post", unexpected_transport)
    with pytest.raises(BudgetAdmissionError) as tts_error:
        list(UnifiedTTSService().stream_fish_audio("Sample", reference_id="ref", allow_paid_fallback=False))
    assert tts_error.value.reason is BudgetRejectionReason.PROMO_EXPIRED
    assert tts_error.value.http_status == 403
    with pytest.raises(BudgetAdmissionError) as stt_error:
        FishAudioSTTService().transcribe_bytes(b"sample", allow_paid_fallback=False)
    assert stt_error.value.reason is BudgetRejectionReason.PROMO_EXPIRED
    assert stt_error.value.http_status == 403
    assert outbound_calls == []
