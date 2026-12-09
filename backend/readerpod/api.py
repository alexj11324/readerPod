from typing import Literal

from django.http import StreamingHttpResponse
from ninja import NinjaAPI, Schema
from pydantic import Field

from apps.accounts.auth import ClerkBearerAuth
from apps.ai_companion.api import router as ai_companion_router
from apps.audio.api import router as audio_router
from apps.discovery.api import router as discovery_router
from apps.discovery.author_api import router as authors_router
from apps.discovery.publisher_api import router as publishers_router
from apps.extended.api import router as extended_router
from apps.ingestion.api import router as ingestion_router
from apps.library.api import router as library_router
from apps.sync.api import router as sync_router
from apps.translation.api import router as translation_router
from apps.translation.api import user_preferences_router as translation_prefs_router

clerk_auth = ClerkBearerAuth()

api = NinjaAPI(
    title="ReaderPod Unified API (Specs 001-007)",
    version="0.7.0",
    auth=clerk_auth,
)

api.add_router("/library", library_router, tags=["library"])
api.add_router("/feeds", ingestion_router, tags=["feeds"])
api.add_router("/discover", discovery_router, tags=["discovery"])
api.add_router("/authors", authors_router, tags=["authors"])
api.add_router("/publishers", publishers_router, tags=["publishers"])
api.add_router("/translations", translation_router, tags=["translation"])
api.add_router("/users", translation_prefs_router, tags=["translation"])
api.add_router("/reader-audio", audio_router, tags=["reader-audio"])
api.add_router("/co-reader", ai_companion_router, tags=["co-reader"])
api.add_router("/sync", sync_router, tags=["sync-portability"])
api.add_router("/extended", extended_router, tags=["extended"])


@api.get("/health", auth=None)
def health(request):
    return {"status": "ok", "service": "readerpod-backend", "version": "0.7.0"}


@api.get("/reader-audio/audio/voices", auth=None, tags=["reader-audio"])
def list_official_tts_voices(request):
    """Return official Fish Audio, Xiaomi MiMo, and Edge TTS voices + Cloudflare AI Gateway status."""
    from apps.audio.tts_providers import FishAudioSTTService, UnifiedTTSService

    service = UnifiedTTSService()
    stt = FishAudioSTTService()
    return {
        "providers": service.provider_status(),
        "stt": {
            "provider": "vercel_ai_gateway",
            "model": stt.VERCEL_MODEL_ID,
            "routed_via": "cloudflare_ai_gateway",
            "configured": stt.is_configured,
        },
        "voices": service.list_voices(),
    }


class SynthesizeSpeechRequest(Schema):
    text: str = Field(min_length=1, max_length=4000)
    provider: Literal["fish_audio", "xiaomi_mimo", "edge_tts"] = "edge_tts"
    voice_id: str = "en-US-AriaNeural"


@api.post("/reader-audio/audio/synthesize", auth=None, tags=["reader-audio"])
def synthesize_speech_clip(request, payload: SynthesizeSpeechRequest):
    """Stream synthesized speech chunks via Fish Audio, Xiaomi MiMo (CF AI Gateway), or Edge TTS."""
    from apps.audio.tts_providers import UnifiedTTSService

    service = UnifiedTTSService()
    try:
        if payload.provider == "fish_audio":
            chunk_iter = iter(service.stream_fish_audio(payload.text, reference_id=payload.voice_id))
        elif payload.provider == "xiaomi_mimo":
            chunk_iter = iter(service.stream_mimo_tts(payload.text, voice_id=payload.voice_id))
        else:
            chunk_iter = iter(service.stream_edge_tts(payload.text, voice_id=payload.voice_id))

        # Eagerly pull the first audio chunk before committing to HTTP 200 so upstream failures
        # return a clean HTTP 502 JSON error instead of an empty 200 stream.
        first_chunk = next(chunk_iter, None)
        if not first_chunk:
            raise RuntimeError("Upstream TTS returned an empty audio stream.")

        def _body():
            yield first_chunk
            yield from chunk_iter

        response = StreamingHttpResponse(_body(), content_type="audio/mpeg")
        response["X-Accel-Buffering"] = "no"
        return response
    except Exception as exc:
        return api.create_response(
            request,
            {"code": "TTS_SYNTHESIS_ERROR", "message": f"{payload.provider} synthesis failed: {exc}"},
            status=502,
        )
