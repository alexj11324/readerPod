import pytest

from apps.audio.tts_providers import FishAudioSTTService, UnifiedTTSService


def test_unified_tts_routes_exclusively_via_cloudflare_ai_gateway(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")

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


def test_fish_audio_stt_uses_transcribe_2_pro_via_cloudflare_ai_gateway(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test-123")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "readerpod-gw")
    monkeypatch.setenv("CF_AIG_TOKEN", "gw-token-xyz")

    stt = FishAudioSTTService()
    assert stt.is_configured is True
    assert stt.asr_endpoint() == (
        "https://gateway.ai.cloudflare.com/v1/acc-test-123/readerpod-gw/custom-fish-audio/v1/asr"
    )
    headers = stt.asr_headers()
    assert headers["model"] == "transcribe-2-pro"
    assert headers["cf-aig-authorization"] == "Bearer gw-token-xyz"
    assert "Authorization" not in headers
