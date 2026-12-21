from __future__ import annotations

import json
import uuid

import pytest
from django.test import RequestFactory
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.audio.api import router as audio_router
from apps.audio.service import (
    DeterministicMockTTSProvider,
    audio_store,
    set_tts_provider,
)
from apps.audio.tts_providers import (
    CANTONESE_EDGE_VOICE_IDS,
    OFFICIAL_TTS_VOICES,
    RETIRED_VOICE_IDS,
    UnifiedTTSService,
    VoiceCatalogError,
    is_cantonese_voice,
    normalize_voice_language,
    resolve_voice_for_preview,
    resolve_voice_for_synthesis,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import content_store
from readerpod.api import (
    SynthesizeSpeechRequest,
    get_official_voice_preview,
    list_official_tts_voices,
    synthesize_speech_clip,
)


def _auth_header(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


@pytest.fixture(autouse=True)
def _reset_audio_state():
    audio_store.clear_memory()
    content_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())
    yield
    audio_store.clear_memory()
    content_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())


def test_official_catalog_excludes_cantonese_and_retired_aliases_and_covers_core_languages() -> None:
    svc = UnifiedTTSService()
    all_voices = svc.list_voices()
    assert len(all_voices) == len(OFFICIAL_TTS_VOICES)

    all_ids = {v["id"] for v in all_voices}
    all_provider_ids = {v["provider_voice_id"].lower() for v in all_voices}
    assert all_ids.isdisjoint(RETIRED_VOICE_IDS)
    assert all_provider_ids.isdisjoint(RETIRED_VOICE_IDS)
    assert all_provider_ids.isdisjoint(CANTONESE_EDGE_VOICE_IDS)

    # Cantonese opt-out returns empty across all Cantonese BCP-47 forms
    for yue_tag in ("yue", "yue-Hant", "yue-HK", "zh-yue", "zh-yue-HK", "cantonese"):
        assert normalize_voice_language(yue_tag) == "yue"
        assert svc.list_voices(language=yue_tag) == []

    # Mandarin & Taiwan Mandarin retained; Taiwan voices included for zh-Hans and zh-TW
    zh_voices = svc.list_voices(language="zh-Hans")
    zh_ids = {v["id"] for v in zh_voices}
    assert "fish_yutong" in zh_ids
    assert "fish_bohan" in zh_ids
    assert "mimo_zh_bingtang" in zh_ids
    assert "edge_zh_xiaoxiao" in zh_ids
    assert "edge_zh_tw_hsiaochen" in zh_ids
    assert [v["id"] for v in zh_voices if v["is_default"]] == ["edge_zh_xiaoxiao"]

    # Every core language has a verified default and static preview URL
    for lang, expected_default in [
        ("en", "edge_en_aria"),
        ("zh-TW", "edge_zh_xiaoxiao"),
        ("ja", "edge_ja_nanami"),
        ("ko", "edge_ko_sunhi"),
        ("es", "edge_es_elvira"),
        ("fr", "edge_fr_denise"),
    ]:
        voices = svc.list_voices(language=lang)
        assert len(voices) >= 2, f"expected >=2 voices for {lang}"
        assert [v["id"] for v in voices if v["is_default"]] == [expected_default]
        assert all(v["preview_url"] == f"/v1/reader-audio/audio/voices/{v['id']}/preview" for v in voices)

    assert is_cantonese_voice(voice_id="zh-HK-HiuMaanNeural") is True
    assert is_cantonese_voice(friendly_name="Microsoft Foo - Chinese (Cantonese Traditional)") is True
    assert is_cantonese_voice(locale="zh-TW", voice_id="zh-TW-HsiaoChenNeural") is False
    assert is_cantonese_voice(locale="en-HK", voice_id="en-HK-SamNeural") is False


def test_list_official_tts_voices_endpoint_supports_language_filter_and_defaults() -> None:
    rf = RequestFactory()
    en_payload = list_official_tts_voices(rf.get("/v1/reader-audio/audio/voices?lang=en"), lang="en")
    assert en_payload["language"] == "en"
    assert en_payload["total"] == len(en_payload["voices"])
    assert en_payload["default_voice_id"] == "edge_en_aria"
    assert any(v["id"] == "mimo_en_chloe" and v["provider_voice_id"] == "Chloe" for v in en_payload["voices"])

    yue_payload = list_official_tts_voices(rf.get("/v1/reader-audio/audio/voices?lang=yue"), lang="yue")
    assert yue_payload["total"] == 0
    assert yue_payload["default_voice_id"] is None
    assert yue_payload["voices"] == []


def test_official_voice_preview_caches_in_store_with_zero_repeat_tts_calls(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    rf = RequestFactory()
    calls: list[tuple[str, str]] = []

    def fake_edge_stream(self, text: str, voice_id: str):
        calls.append((text, voice_id))
        yield b"ID3"
        yield b"\x00\x01\x02preview-bytes"

    monkeypatch.setattr(UnifiedTTSService, "stream_edge_tts", fake_edge_stream)

    # 1st call: MISS -> calls Edge TTS once and stores preview in audio_store
    req1 = rf.get("/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview")
    resp1 = get_official_voice_preview(req1, voice_id="edge_zh_xiaoxiao")
    assert resp1.status_code == 200
    assert resp1["Content-Type"] == "audio/mpeg"
    assert resp1["Cache-Control"] == "private, no-store"
    assert resp1["X-ReaderPod-Cache"] == "MISS"
    assert resp1["X-ReaderPod-Voice-Id"] == "edge_zh_xiaoxiao"
    assert resp1.content == b"ID3\x00\x01\x02preview-bytes"
    assert len(calls) == 1
    assert calls[0] == ("你好，这是 ReaderPod 官方音色试听。", "zh-CN-XiaoxiaoNeural")

    # 2nd call by internal ID: HIT -> ZERO repeat TTS calls
    resp2 = get_official_voice_preview(req1, voice_id="edge_zh_xiaoxiao")
    assert resp2.status_code == 200
    assert resp2["X-ReaderPod-Cache"] == "HIT"
    assert resp2.content == b"ID3\x00\x01\x02preview-bytes"
    assert len(calls) == 1

    # 3rd call by Microsoft ShortName shares the same cached object -> HIT, 0 repeat calls
    resp3 = get_official_voice_preview(
        rf.get("/v1/reader-audio/audio/voices/zh-CN-XiaoxiaoNeural/preview"),
        voice_id="zh-CN-XiaoxiaoNeural",
    )
    assert resp3.status_code == 200
    assert resp3["X-ReaderPod-Cache"] == "HIT"
    assert len(calls) == 1


def test_every_listed_voice_plays_its_own_preview_and_synthesis_by_either_id(client, monkeypatch, settings):
    """#362. Follow the catalog's URLs and echo the chosen voice from each offline provider."""
    settings.CLOUDFLARE_R2_ENDPOINT = ""
    owner = UserProfile(clerk_user_id="catalog-owner")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: owner)
    client.defaults["HTTP_AUTHORIZATION"] = "Bearer catalog-owner"
    root = "/v1/reader-audio/audio"
    calls = []

    def audio(provider, selected):
        calls.append((provider, selected))
        return [b"ID3", provider.encode(), selected.encode()]

    monkeypatch.setattr(UnifiedTTSService, "stream_fish_audio",
                        lambda self, text, reference_id, language: audio("fish_audio", reference_id))
    monkeypatch.setattr(UnifiedTTSService, "stream_mimo_tts",
                        lambda self, text, voice_id: audio("xiaomi_mimo", voice_id))
    monkeypatch.setattr(UnifiedTTSService, "stream_edge_tts",
                        lambda self, text, voice_id: audio("edge_tts", voice_id))
    voices = client.get(f"{root}/voices").json()["voices"]
    assert {v["provider"] for v in voices} == {"fish_audio", "xiaomi_mimo", "edge_tts"}
    assert len(voices) == len({v["id"] for v in voices}) == len(OFFICIAL_TTS_VOICES)
    for voice in voices:
        calls.clear()
        provider, selected = voice["provider"], voice["provider_voice_id"]
        expected = b"ID3" + provider.encode() + selected.encode()
        for name, path in [(voice["id"], voice["preview_url"]), (selected, f"{root}/voices/{selected}/preview")]:
            preview = client.get(path)
            assert preview.status_code == 200 and preview.content == expected
            assert preview["X-ReaderPod-Voice-Id"] == voice["id"]
            speech = client.post(
                f"{root}/synthesize", {"provider": provider, "voice_id": name, "text": "Read this."},
                content_type="application/json",
            )
            assert speech.status_code == 200 and b"".join(speech.streaming_content) == expected
        assert calls == [(provider, selected)] * 3  # One preview, two independent speech requests.


@pytest.mark.parametrize("prefix", [0, 1, 4])
def test_incomplete_voice_preview_is_never_reused_under_an_alias(monkeypatch, settings, prefix):
    settings.CLOUDFLARE_R2_ENDPOINT = ""
    request = RequestFactory().get("/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview")
    attempts = []

    def stream(self, text, voice_id):
        attempts.append((text, voice_id))
        if len(attempts) == 1:
            for _ in range(prefix):
                yield b"partial"
            raise TimeoutError
        yield b"complete"

    monkeypatch.setattr(UnifiedTTSService, "stream_edge_tts", stream)
    failure = get_official_voice_preview(request, voice_id="edge_zh_xiaoxiao", lang="zh-TW")
    assert failure.status_code == 502 and failure["Cache-Control"] == "no-store"
    for name in ("zh-CN-XiaoxiaoNeural", "edge_zh_xiaoxiao"):
        preview = get_official_voice_preview(request, voice_id=name, language="zh-Hans")
        assert preview.status_code == 200 and preview.content == b"complete"
    assert len(attempts) == 2 and attempts[0] == attempts[1]


def test_preview_and_synthesis_fail_closed_on_cantonese_retired_and_unapproved_voices(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    rf = RequestFactory()
    synth_calls = 0

    def fail_if_called(*args, **kwargs):
        nonlocal synth_calls
        synth_calls += 1
        yield b"should-not-run"

    monkeypatch.setattr(UnifiedTTSService, "stream_edge_tts", fail_if_called)
    monkeypatch.setattr(UnifiedTTSService, "stream_fish_audio", fail_if_called)

    # Preview rejects Cantonese, retired aliases, and unknown voices with 404 + no-store
    for bad_id, lang, expected_code in [
        ("zh-HK-HiuMaanNeural", None, "VOICE_UNSUPPORTED"),
        ("yue-CN-XiaoMinNeural", None, "VOICE_UNSUPPORTED"),
        ("edge_zh_xiaoxiao", "yue", "VOICE_UNSUPPORTED"),
        ("mimo_v26_aria", None, "RETIRED_VOICE"),
        ("mimo_default", None, "RETIRED_VOICE"),
        ("community_celebrity_clone", None, "VOICE_NOT_FOUND"),
    ]:
        resp = get_official_voice_preview(
            rf.get(f"/v1/reader-audio/audio/voices/{bad_id}/preview"),
            voice_id=bad_id,
            lang=lang,
        )
        assert resp.status_code == 404
        assert json.loads(resp.content)["code"] == expected_code

    # Unapproved MiMo SKU fails closed with 403 and writes nothing to preview store
    mimo_resp = get_official_voice_preview(
        rf.get("/v1/reader-audio/audio/voices/mimo_en_chloe/preview"),
        voice_id="mimo_en_chloe",
    )
    assert mimo_resp.status_code == 403
    assert mimo_resp["Cache-Control"] == "no-store"
    assert json.loads(mimo_resp.content)["code"] == "TTS_PROVIDER_NOT_APPROVED"

    # Synthesis endpoint rejects Cantonese, retired, and unlisted Fish/MiMo voices with 400
    for payload, expected_code in [
        (SynthesizeSpeechRequest(text="你好", provider="edge_tts", voice_id="zh-HK-HiuMaanNeural"), "UNSUPPORTED_VOICE_LANGUAGE"),
        (SynthesizeSpeechRequest(text="你好", provider="edge_tts", voice_id="zh-CN-XiaoxiaoNeural", language="zh-yue"), "UNSUPPORTED_VOICE_LANGUAGE"),
        (SynthesizeSpeechRequest(text="Hello", provider="xiaomi_mimo", voice_id="mimo_v26_aria"), "RETIRED_VOICE"),
        (SynthesizeSpeechRequest(text="Hello", provider="fish_audio", voice_id="0000000000000000000000000000dead"), "UNKNOWN_VOICE"),
        (SynthesizeSpeechRequest(text="Hello", provider="edge_tts", voice_id="invalid_voice_name"), "UNKNOWN_VOICE"),
    ]:
        resp = synthesize_speech_clip(rf.post("/v1/reader-audio/audio/synthesize"), payload)
        assert resp.status_code == 400
        assert resp["Cache-Control"] == "no-store"
        assert json.loads(resp.content)["code"] == expected_code

    assert synth_calls == 0

    # Verify direct helper contract
    assert resolve_voice_for_synthesis(provider="edge_tts", voice_id="edge_zh_xiaoxiao") == (
        "edge_zh_xiaoxiao",
        "zh-CN-XiaoxiaoNeural",
        "zh",
    )
    assert resolve_voice_for_preview("fish_bohan").provider_voice_id == "f4e4280e229b4feba6017a2ffb66149e"
    with pytest.raises(VoiceCatalogError) as exc:
        resolve_voice_for_synthesis(provider="fish_audio", voice_id="not_official")
    assert exc.value.code == "UNKNOWN_VOICE"


@pytest.mark.django_db
def test_audio_router_voices_and_tracks_enforce_cantonese_and_retired_voice_rules(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    alice = UserProfile.objects.create(clerk_user_id="clerk_voice_alice", email="voice_alice@example.com")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: alice if token == "tok" else None)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"voice_catalog_test_{uuid.uuid4().hex[:8]}")
    test_api.add_router("", audio_router)
    client = TestClient(test_api)

    # Cantonese list returns empty; zh-TW maps cleanly to Mandarin voices with preview URLs
    assert client.get("/audio/voices?language=yue", headers=_auth_header("tok")).json()["voices"] == []
    assert client.get("/audio/voices?language=zh-yue", headers=_auth_header("tok")).json()["voices"] == []
    tw_voices = client.get("/audio/voices?language=zh-TW", headers=_auth_header("tok")).json()["voices"]
    assert len(tw_voices) >= 2
    assert all(v["preview_url"] for v in tw_voices)

    # Seed an article so track creation reaches voice resolution
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.com/voice-test",
        url_hash="v" * 64,
        source_domain="example.com",
        title="Voice Catalog Verification",
        detected_language="en",
        content_version=1,
        r2_content_key="articles/voice-test/v1/content.json",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    content_store.put_json(
        article.r2_content_key,
        {"blocks": [{"locator_id": "blk_v1_0000_a1b2c3d4", "block_type": "paragraph", "plain_text": "Hello world."}]},
    )
    item = LibraryItem.objects.create(user=alice, article=article)

    # Cantonese language, Cantonese voice, retired voice, and unknown voice all fail closed with 400
    for body in [
        {"library_item_id": str(item.id), "audio_mode": "original", "language": "yue"},
        {"library_item_id": str(item.id), "audio_mode": "original", "language": "zh-yue"},
        {"library_item_id": str(item.id), "audio_mode": "original", "language": "zh-Hans", "voice_id": "zh-HK-HiuMaanNeural"},
        {"library_item_id": str(item.id), "audio_mode": "original", "language": "en", "voice_id": "mimo_v26_aria"},
        {"library_item_id": str(item.id), "audio_mode": "original", "language": "en", "voice_id": "removed_voice_id"},
    ]:
        resp = client.post(
            "/audio/tracks",
            json=body,
            headers={**_auth_header("tok"), "Idempotency-Key": "voice-reject-0001"},
        )
        assert resp.status_code == 400, f"expected 400 for {body}, got {resp.status_code}"
        assert resp.json()["code"] == "invalid_request"
