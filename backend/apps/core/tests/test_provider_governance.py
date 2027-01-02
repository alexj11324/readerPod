from datetime import datetime, timezone

import pytest

from apps.core.provider_governance import (
    PROVIDER_POLICIES,
    BillingTier,
    ConcurrencyLimitExceededError,
    PaidFallbackNotApprovedError,
    SharedConcurrencyPool,
    assert_billing_allowed,
    build_scoped_cache_key,
)


@pytest.fixture
def historical_fish_promo(monkeypatch: pytest.MonkeyPatch) -> None:
    """Exercise the historical free-route contract without freezing application or OS clocks."""
    from apps.core import provider_governance

    class BillingClock(datetime):
        @classmethod
        def now(cls, tz=None):
            when = datetime(2027, 1, 1, 7, 59, 59, 999999, tzinfo=timezone.utc)
            return when.astimezone(tz) if tz is not None else when.replace(tzinfo=None)

    monkeypatch.setattr(provider_governance, "datetime", BillingClock)


def test_promo_expiration_automatically_downgrades_to_paid_and_blocks_without_approval() -> None:
    # Before 2027-01-01 08:00 UTC -> time_limited_free allowed
    before_expiry = datetime(2026, 12, 15, 0, 0, 0, tzinfo=timezone.utc)
    policy = assert_billing_allowed("fish_audio:s3-pro-free", now=before_expiry)
    assert policy.effective_tier(now=before_expiry) == BillingTier.TIME_LIMITED_FREE

    # After 2027-01-01 08:00 UTC -> automatically downgrades to PAID and blocks unless approved
    after_expiry = datetime(2027, 1, 2, 0, 0, 0, tzinfo=timezone.utc)
    assert policy.effective_tier(now=after_expiry) == BillingTier.PAID
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("fish_audio:s3-pro-free", allow_paid_fallback=False, now=after_expiry)


def test_unknown_billing_and_unapproved_paid_models_fail_closed() -> None:
    # MiMo V2.6 is marked UNKNOWN until account-verified -> ALWAYS fail-closed
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("xiaomi_mimo:mimo-v2.6-tts", allow_paid_fallback=True)

    # Fish transcribe-2-pro direct is PAID -> blocked unless allow_paid_fallback=True within budget
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("fish_audio:transcribe-2-pro", allow_paid_fallback=False)

    # Approved within budget passes
    policy = assert_billing_allowed(
        "fish_audio:transcribe-2-pro",
        allow_paid_fallback=True,
        estimated_cost_usd=0.05,
        budget_cap_usd=0.10,
    )
    assert policy.model_id == "transcribe-2-pro"

    # Over budget fails closed
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed(
            "fish_audio:transcribe-2-pro",
            allow_paid_fallback=True,
            estimated_cost_usd=0.25,
            budget_cap_usd=0.10,
        )


def test_shared_concurrency_pool_reserves_interactive_tts_slots_against_background_stt() -> None:
    pool = SharedConcurrencyPool(max_slots=5, reserved_interactive_slots=2)
    assert pool.max_background_slots == 3

    # 3 background STT tasks saturate background quota, leaving 2 slots for interactive TTS
    with pool.acquire(interactive=False, timeout=0.05):
        with pool.acquire(interactive=False, timeout=0.05):
            with pool.acquire(interactive=False, timeout=0.05):
                # 4th background STT task is blocked
                with pytest.raises(ConcurrencyLimitExceededError):
                    with pool.acquire(interactive=False, timeout=0.05):
                        pass
                # Interactive TTS STILL succeeds immediately on reserved slots!
                with pool.acquire(interactive=True, timeout=0.05):
                    with pool.acquire(interactive=True, timeout=0.05):
                        assert True


def test_privacy_scoped_cache_keys_isolate_zone_c_users() -> None:
    pub_a = build_scoped_cache_key(
        namespace="tts",
        content_id="art-1",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="public",
        owner_user_id="user-1",
    )
    pub_b = build_scoped_cache_key(
        namespace="tts",
        content_id="art-1",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="public",
        owner_user_id="user-2",
    )
    assert pub_a == pub_b  # Zone A public may safely share cache

    priv_a = build_scoped_cache_key(
        namespace="tts",
        content_id="art-private",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="private",
        owner_user_id="user-1",
    )
    priv_b = build_scoped_cache_key(
        namespace="tts",
        content_id="art-private",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="private",
        owner_user_id="user-2",
    )
    assert priv_a != priv_b  # Zone C private NEVER leaks across users
    assert "zone_c:user:user-1" in priv_a
    assert "zone_c:user:user-2" in priv_b


def test_all_registered_policies_have_verified_metadata() -> None:
    for key, policy in PROVIDER_POLICIES.items():
        assert policy.verified_at in {"2026-12-07", "2026-12-09"}, f"{key} missing verified_at"
        assert policy.source_url.startswith("https://"), f"{key} missing source_url"


def test_transcript_resolver_does_not_trigger_stt_on_temporary_provider_failure() -> None:
    from apps.core.provider_governance import TranscriptAvailabilityState
    from apps.extraction.transcripts import TranscriptResolver, TranscriptTrack

    class FailingCaptionProvider:
        provider_name = "flaky_captions"

        def fetch_tracks(self, url: str, *, external_media_id=None, audio_language_hint=None):
            raise TimeoutError("transient upstream timeout")

    stt_called = False

    class CountingSTTProvider:
        provider_name = "counting_stt"

        def transcribe(self, audio_url: str, *, audio_language_hint=None) -> TranscriptTrack:
            nonlocal stt_called
            stt_called = True
            return TranscriptTrack(
                audio_language="en",
                transcript_language="en",
                source_kind="stt",
                segments=[{"start_ms": 0, "end_ms": 2000, "text": "Should not be invoked"}],
            )

    resolver = TranscriptResolver(
        existing_providers=[FailingCaptionProvider()],
        stt_provider=CountingSTTProvider(),
    )
    resolved, status = resolver.resolve_with_status(
        canonical_url="https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        external_media_id="dQw4w9WgXcQ",
        audio_url="https://cdn.example.com/audio.mp3",
        audio_lawfully_accessible=True,
    )
    assert resolved is None
    assert status == TranscriptAvailabilityState.PROVIDER_TEMPORARY_FAILURE
    assert stt_called is False


def test_translation_client_respects_fail_closed_billing_and_zone_cache_keys() -> None:
    from apps.translation.service import OpenAIGatewayTranslationClient, build_translation_cache_key

    client = OpenAIGatewayTranslationClient(allow_paid_fallback=False)
    assert client._can_call_gateway() is False

    key_u1 = build_translation_cache_key(
        article_id="art-42",
        content_version=2,
        target_lang="zh-Hans",
        visibility_zone="private",
        owner_user_id="user-a",
    )
    key_u2 = build_translation_cache_key(
        article_id="art-42",
        content_version=2,
        target_lang="zh-Hans",
        visibility_zone="private",
        owner_user_id="user-b",
    )
    assert key_u1 != key_u2


def test_extraction_service_blocks_firecrawl_when_paid_fallback_disabled() -> None:
    from apps.extraction.service import ContentExtractionService, FetchedDocument

    firecrawl_called = False

    class StubFirecrawl:
        provider_name = "firecrawl"
        is_configured = True

        def fetch(self, url: str, *, timeout_seconds: float = 25.0) -> FetchedDocument:
            nonlocal firecrawl_called
            firecrawl_called = True
            return FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="example.com",
                status_code=200,
                html="<article><p>Paid escalation</p></article>",
                provider_used="firecrawl",
            )

    service = ContentExtractionService(
        firecrawl_provider=StubFirecrawl(),
        allow_paid_fallback=False,
    )
    assert service._firecrawl_available() is False
    assert firecrawl_called is False


def test_vercel_ai_gateway_fish_stt_allowed_free_before_promo_expiry_and_routes_via_cf_aig(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from apps.audio.tts_providers import FishAudioSTTService, UnifiedTTSService

    before_expiry = datetime(2026, 12, 15, 0, 0, 0, tzinfo=timezone.utc)
    policy = assert_billing_allowed(
        "vercel_ai_gateway:fish-audio/transcribe-2-pro",
        allow_paid_fallback=False,
        now=before_expiry,
    )
    assert policy.provider == "vercel_ai_gateway"
    assert policy.model_id == "fish-audio/transcribe-2-pro"
    assert policy.effective_tier(now=before_expiry) == BillingTier.TIME_LIMITED_FREE

    after_expiry = datetime(2027, 1, 2, 0, 0, 0, tzinfo=timezone.utc)
    assert policy.effective_tier(now=after_expiry) == BillingTier.PAID
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed(
            "vercel_ai_gateway:fish-audio/transcribe-2-pro",
            allow_paid_fallback=False,
            now=after_expiry,
        )

    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")
    monkeypatch.delenv("CF_AIG_VERCEL_PROVIDER", raising=False)

    stt = FishAudioSTTService()
    assert stt.vercel_asr_endpoint() == (
        "https://gateway.ai.cloudflare.com/v1/acc-test-123/readerpod-gw/"
        "custom-vercel-ai-gateway/v4/ai/transcription-model"
    )
    headers = stt.vercel_asr_headers()
    assert headers["cf-aig-authorization"] == "Bearer gw-token-xyz"
    assert headers["ai-gateway-protocol-version"] == "0.0.1"
    assert headers["ai-model-id"] == "fish-audio/transcribe-2-pro"
    assert headers["Content-Type"] == "application/json"
    assert "Authorization" not in headers

    tts = UnifiedTTSService()
    assert tts.provider_status()["vercel_ai_gateway"] is True


@pytest.mark.usefixtures("historical_fish_promo")
def test_fish_stt_transcribe_bytes_parses_vercel_v4_transcription_segments(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import base64

    import httpx

    from apps.audio.tts_providers import FishAudioSTTService

    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")

    captured: dict = {}

    class StubResponse:
        status_code = 200

        def raise_for_status(self) -> None:
            return None

        def json(self) -> dict:
            return {
                "text": "<|speaker:0|> Hello, reader pod. Testing transcription.",
                "language": "en",
                "durationInSeconds": 3.279125,
                "segments": [
                    {"text": " Hello ", "startSecond": 0.08, "endSecond": 0.4},
                    {"text": "   ", "startSecond": 0.4, "endSecond": 0.5},
                    {"text": "reader pod.", "start": 0.5, "end": 1.25, "speaker": "spk_0"},
                ],
                "warnings": [],
            }

    def fake_post(url: str, *, headers: dict, json: dict, timeout: float) -> StubResponse:
        captured["url"] = url
        captured["headers"] = headers
        captured["json"] = json
        captured["timeout"] = timeout
        return StubResponse()

    monkeypatch.setattr(httpx, "post", fake_post)

    stt = FishAudioSTTService()
    raw_audio = b"fake-mp3-bytes"
    result = stt.transcribe_bytes(raw_audio, content_type="audio/mpeg", language="en")

    assert captured["url"].endswith("/custom-vercel-ai-gateway/v4/ai/transcription-model")
    assert captured["headers"]["ai-gateway-protocol-version"] == "0.0.1"
    assert captured["headers"]["ai-model-id"] == "fish-audio/transcribe-2-pro"
    assert captured["json"] == {
        "audio": base64.b64encode(raw_audio).decode("ascii"),
        "mediaType": "audio/mpeg",
        "providerOptions": {
            "fishAudio": {
                "ignore_timestamps": False,
                "diarize": "auto",
                "text_format": "written",
                "verbatim": False,
                "tag_audio_events": False,
                "language": "en",
            }
        },
    }
    assert result["provider"] == "vercel_ai_gateway"
    assert result["model"] == "fish-audio/transcribe-2-pro"
    assert result["routed_via"] == "cloudflare_ai_gateway"
    assert result["language"] == "en"
    assert result["text"] == "<|speaker:0|> Hello, reader pod. Testing transcription."
    assert result["duration_seconds"] == 3.279125
    assert result["segments"] == [
        {"start_ms": 80, "end_ms": 400, "text": "Hello", "speaker": None},
        {"start_ms": 500, "end_ms": 1250, "text": "reader pod.", "speaker": "spk_0"},
    ]


@pytest.mark.usefixtures("historical_fish_promo")
def test_fish_stt_falls_back_to_direct_fish_only_when_paid_fallback_enabled(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import httpx

    from apps.audio.tts_providers import FishAudioSTTService

    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")

    calls: list[str] = []

    class StubDirectResponse:
        status_code = 200

        def raise_for_status(self) -> None:
            return None

        def json(self) -> dict:
            return {
                "text": "Direct Fish fallback.",
                "duration": 2.0,
                "segments": [{"start": 0.0, "end": 2.0, "text": "Direct Fish fallback."}],
            }

    def fake_post(url: str, **kwargs):
        calls.append(url)
        if "custom-vercel-ai-gateway" in url:
            raise httpx.ConnectError("vercel upstream unreachable")
        return StubDirectResponse()

    monkeypatch.setattr(httpx, "post", fake_post)

    stt = FishAudioSTTService()
    with pytest.raises(httpx.ConnectError):
        stt.transcribe_bytes(b"fake-mp3-bytes", allow_paid_fallback=False)
    assert len(calls) == 1

    calls.clear()
    result = stt.transcribe_bytes(b"fake-mp3-bytes", allow_paid_fallback=True)
    assert len(calls) == 2
    assert calls[0].endswith("/custom-vercel-ai-gateway/v4/ai/transcription-model")
    assert calls[1].endswith("/custom-fish-audio/v1/asr")
    assert result["provider"] == "fish_audio"
    assert result["model"] == "transcribe-2-pro"


def test_vertex_gemini_38_flash_standard_and_batch_policies() -> None:
    from apps.core.provider_governance import CommercialStatus

    std_policy = PROVIDER_POLICIES["google_vertex_ai:gemini-3.8-flash"]
    assert std_policy.modality == "translation"
    assert std_policy.billing_tier == BillingTier.CREDIT_COVERED
    assert std_policy.commercial_status == CommercialStatus.VERIFIED_COMMERCIAL
    assert std_policy.verified_at == "2026-12-07"
    assert std_policy.source_url == "https://ai.google.dev/gemini-api/docs/pricing"

    batch_policy = PROVIDER_POLICIES["google_vertex_ai:gemini-3.8-flash-batch"]
    assert batch_policy.modality == "translation"
    assert batch_policy.billing_tier == BillingTier.CREDIT_COVERED
    assert batch_policy.commercial_status == CommercialStatus.VERIFIED_COMMERCIAL
    assert batch_policy.verified_at == "2026-12-07"
    assert batch_policy.source_url == "https://ai.google.dev/gemini-api/docs/pricing"
    assert "DISABLED for Discover" in batch_policy.quota_note

    # Discover V2 provider gate blocks translation/TTS/STT/embedding/ranking/paid search
    from apps.core.provider_governance import assert_discover_provider_allowed

    assert assert_discover_provider_allowed("typesafe:jev-1.14.0").model_id == "jev-1.14.0"
    assert assert_discover_provider_allowed("fxtwitter:public").model_id == "api.fxtwitter.com"
    assert assert_discover_provider_allowed("firecrawl:local").model_id == "firecrawl-local-container"
    # CF Browser Run is fail-closed unless explicitly opted in for bounded JS-heavy fallback
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_discover_provider_allowed("cloudflare:browser_run")
    assert (
        assert_discover_provider_allowed(
            "cloudflare:browser_run", allow_cf_browser_run=True
        ).model_id
        == "cf-browser-run"
    )
    for forbidden in (
        "google_vertex_ai:gemini-3.8-flash-batch",
        "google_vertex_ai:gemini-3.8-flash",
        "google_cloud:ranking-api",
        "google_vertex_ai:gemini-embedding-001",
        "firecrawl:cloud",
        "exa:search",
        "apify:twitter-scraper",
    ):
        with pytest.raises(PaidFallbackNotApprovedError):
            assert_discover_provider_allowed(forbidden)

    # Fail-closed when allow_paid_fallback=False
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("google_vertex_ai:gemini-3.8-flash", allow_paid_fallback=False)
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("google_vertex_ai:gemini-3.8-flash-batch", allow_paid_fallback=False)

    # Allowed when approved within budget
    assert (
        assert_billing_allowed(
            "google_vertex_ai:gemini-3.8-flash",
            allow_paid_fallback=True,
            estimated_cost_usd=0.01,
            budget_cap_usd=0.05,
        ).model_id
        == "gemini-3.8-flash"
    )
    assert (
        assert_billing_allowed(
            "google_vertex_ai:gemini-3.8-flash-batch",
            allow_paid_fallback=True,
            estimated_cost_usd=0.005,
            budget_cap_usd=0.05,
        ).model_id
        == "gemini-3.8-flash-batch"
    )


@pytest.mark.parametrize("project", [None, " "])
def test_ai_gateway_native_vertex_never_requests_an_implicit_project(
    monkeypatch: pytest.MonkeyPatch, project: str | None, settings,
) -> None:
    from unittest.mock import patch

    from apps.core.ai_gateway import CloudflareAIGatewayClient

    settings.VERTEX_PROJECT_ID = ""
    if project is None:
        monkeypatch.delenv("VERTEX_PROJECT_ID", raising=False)
    else:
        monkeypatch.setenv("VERTEX_PROJECT_ID", project)

    client = CloudflareAIGatewayClient(
        account_id="fixture-account", gateway_id="fixture-gateway", cf_aig_token="fixture-auth", allow_in_tests=True,
    )
    with patch("urllib.request.urlopen") as request:
        assert client.vertex_endpoint_url() == ""
        assert not client.is_vertex_configured()
        assert client.vertex_generate_json(prompt="Fixture prompt") is None
        request.assert_not_called()


def test_ai_gateway_vertex_generate_json_request_and_response_parsing(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import json
    from unittest.mock import patch

    from apps.core.ai_gateway import CloudflareAIGatewayClient
    from apps.translation.service import OpenAIGatewayTranslationClient

    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "acct_vertex")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "cf-vertex-token")
    monkeypatch.delenv("CF_AIG_BYOK_ALIAS", raising=False)
    monkeypatch.setenv("VERTEX_PROJECT_ID", "fixture-vertex-project")
    monkeypatch.delenv("VERTEX_LOCATION", raising=False)
    monkeypatch.delenv("VERTEX_GEMINI_MODEL", raising=False)
    monkeypatch.delenv("AI_GATEWAY_COMPAT_URL", raising=False)
    monkeypatch.delenv("CLOUDFLARE_AI_GATEWAY_COMPAT_URL", raising=False)

    captured: dict = {}

    class _FakeVertexResponse:
        def __init__(self, payload: dict) -> None:
            self._body = json.dumps(payload, ensure_ascii=False).encode("utf-8")

        def read(self) -> bytes:
            return self._body

        def __enter__(self):
            return self

        def __exit__(self, exc_type, exc, tb) -> None:
            return None

    def fake_urlopen(req, timeout=None):
        captured["url"] = req.full_url
        captured["headers"] = {k.lower(): v for k, v in req.header_items()}
        captured["body"] = json.loads(req.data.decode("utf-8"))
        return _FakeVertexResponse(
            {
                "candidates": [
                    {
                        "content": {
                            "role": "model",
                            "parts": [
                                {"text": "internal thought", "thought": True},
                                {
                                    "text": json.dumps(
                                        {
                                            "translated_title": "深度阅读系统",
                                            "translated_summary": "使用 Vertex AI 进行高质量翻译。",
                                        },
                                        ensure_ascii=False,
                                    )
                                },
                            ],
                        },
                        "finishReason": "STOP",
                    }
                ],
                "usageMetadata": {
                    "promptTokenCount": 84,
                    "candidatesTokenCount": 32,
                    "totalTokenCount": 116,
                },
                "modelVersion": "gemini-3.8-flash",
            }
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        gw = CloudflareAIGatewayClient()
        parsed_pair = gw.vertex_generate_json(
            prompt="Translate title and summary",
            system_instruction="Output valid JSON only.",
            temperature=0.2,
            max_tokens=512,
        )

    assert parsed_pair is not None
    parsed, meta = parsed_pair
    assert captured["url"] == (
        "https://gateway.ai.cloudflare.com/v1/acct_vertex/readerpod-gw/google-vertex-ai/v1/"
        "projects/fixture-vertex-project/locations/global/"
        "publishers/google/models/gemini-3.8-flash:generateContent"
    )
    assert captured["headers"]["cf-aig-authorization"] == "Bearer cf-vertex-token"
    assert captured["headers"]["cf-aig-byok-alias"] == "default"
    assert captured["body"]["systemInstruction"] == {"parts": [{"text": "Output valid JSON only."}]}
    assert captured["body"]["contents"] == [
        {"role": "user", "parts": [{"text": "Translate title and summary"}]}
    ]
    assert captured["body"]["generationConfig"] == {
        "responseMimeType": "application/json",
        "temperature": 0.2,
        "maxOutputTokens": 512,
    }
    assert parsed == {
        "translated_title": "深度阅读系统",
        "translated_summary": "使用 Vertex AI 进行高质量翻译。",
    }
    assert meta.model == "gemini-3.8-flash"
    assert meta.prompt_tokens == 84
    assert meta.completion_tokens == 32

    # OpenAIGatewayTranslationClient prefers Vertex AI gemini-3.8-flash when configured
    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        tr_client = OpenAIGatewayTranslationClient()
        card = tr_client.translate_card(
            title="Deep Reading Systems",
            summary="High-quality translation with Vertex AI.",
            source_lang="en",
            target_lang="zh-Hans",
        )
    assert card.translated_title == "深度阅读系统"
    assert card.translated_summary == "使用 Vertex AI 进行高质量翻译。"
    assert card.provider_model == "gemini-3.8-flash"
    assert card.input_tokens == 84
    assert card.output_tokens == 32
    vertex_metadata = json.loads(captured["headers"]["cf-aig-metadata"])
    assert vertex_metadata == {
        "action": "translation:card_metadata",
        "trigger": "user_tap_translate",
        "surface": "django_backend",
    }

    # Fallback to /compat/chat/completions when only AI_GATEWAY_COMPAT_URL is configured
    monkeypatch.delenv("CF_AI_GATEWAY_ACCOUNT_ID", raising=False)
    monkeypatch.delenv("CF_AI_GATEWAY_ID", raising=False)
    monkeypatch.setenv(
        "AI_GATEWAY_COMPAT_URL",
        "https://gateway.ai.cloudflare.com/v1/acct_compat/readerpod-gw/compat",
    )

    compat_captured: dict = {}

    def fake_compat_urlopen(req, timeout=None):
        compat_captured["url"] = req.full_url
        compat_captured["headers"] = {k.lower(): v for k, v in req.header_items()}
        return _FakeVertexResponse(
            {
                "model": "google-ai-studio/gemini-2.5-flash",
                "choices": [
                    {
                        "message": {
                            "role": "assistant",
                            "content": json.dumps(
                                {
                                    "translated_title": "兼容模式标题",
                                    "translated_summary": "兼容模式摘要",
                                },
                                ensure_ascii=False,
                            ),
                        }
                    }
                ],
                "usage": {"prompt_tokens": 20, "completion_tokens": 12},
            }
        )

    with patch("urllib.request.urlopen", side_effect=fake_compat_urlopen):
        tr_compat = OpenAIGatewayTranslationClient()
        compat_card = tr_compat.translate_card(
            title="Compat Title",
            summary="Compat Summary",
            source_lang="en",
            target_lang="zh-Hans",
        )
    assert compat_captured["url"] == (
        "https://gateway.ai.cloudflare.com/v1/acct_compat/readerpod-gw/compat/chat/completions"
    )
    assert compat_card.translated_title == "兼容模式标题"
    assert compat_card.provider_model == "google-ai-studio/gemini-2.5-flash"
    compat_metadata = json.loads(compat_captured["headers"]["cf-aig-metadata"])
    assert compat_metadata["action"] == "translation:card_metadata"
    assert compat_metadata["trigger"] == "user_tap_translate"
    assert compat_metadata["surface"] == "django_backend"
