import logging
from typing import Literal

from django.db import transaction
from django.http import HttpResponse, StreamingHttpResponse
from ninja import NinjaAPI, Schema
from pydantic import Field

from apps.accounts.auth import ClerkBearerAuth, ClerkEnrollmentIdentityAuth
from apps.accounts.models import UserProfile
from apps.ai_companion.api import router as ai_companion_router
from apps.audio.api import router as audio_router
from apps.discovery.api import router as discovery_router
from apps.discovery.author_api import router as authors_router
from apps.discovery.author_api import worker_secret_auth
from apps.discovery.catalog_sync_api import router as discovery_catalog_sync_router
from apps.discovery.publisher_api import router as publishers_router
from apps.extended.api import router as extended_router
from apps.ingestion.api import router as ingestion_router
from apps.ingestion.internal_api import router as ingestion_internal_router
from apps.library.api import router as library_router
from apps.sync.api import router as sync_router
from apps.sync.models import ErasureRequest
from apps.translation.api import router as translation_router
from apps.translation.api import user_preferences_router as translation_prefs_router
from readerpod.release_readiness import mounted_artifact_id

clerk_auth = ClerkBearerAuth()

api = NinjaAPI(
    title="ReaderPod Unified API (Specs 001-007)",
    version="0.7.0",
    auth=clerk_auth,
)

@api.post("/users/session/initialize", auth=ClerkEnrollmentIdentityAuth(), include_in_schema=False)
def initialize_native_product_account(request):
    """A no-data, same-artifact receipt for a genuine first or returning Clerk session."""
    mounted = mounted_artifact_id()

    def reply(status, payload):
        result = api.create_response(request, payload, status=status)
        result["Cache-Control"] = "private, no-store"
        result["Vary"] = "Authorization"
        if status == 200:
            result["X-ReaderPod-Native-Setup"] = "readerpod-native-setup-v1"
            if mounted is not None:
                result["X-ReaderPod-Django-Artifact"] = mounted
        if status == 401:
            result["WWW-Authenticate"] = "Bearer"
        return result

    unavailable = {"code": "account_initialization_unavailable"}
    if mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact"):
        return reply(503, unavailable)
    if (request.GET or request.content_type != "application/json" or
            request.headers.get("Content-Length") != "2" or request.body != b"{}"):
        return reply(400, {"code": "invalid_account_initialization"})

    subject, email = request.auth
    with transaction.atomic():
        # Serialize with deletion of the existing profile when there is one.
        existing = UserProfile.objects.select_for_update().filter(clerk_user_id=subject).first()
        if ErasureRequest.objects.filter(clerk_user_id=subject).exists():
            return reply(401, {"code": "sign_in_required"})
        if existing is None:
            # The historical implementation blanked completed subjects and
            # asserted Clerk deletion without issuer evidence. Never guess
            # that a missing identity is new when those receipts are present.
            if ErasureRequest.objects.filter(clerk_user_id="", status=ErasureRequest.Status.COMPLETED).exists():
                return reply(503, unavailable)
            UserProfile.objects.get_or_create(clerk_user_id=subject, defaults={"email": email})
    return reply(200, {"policy": "readerpod-account-v1", "ready": True})


@api.get("/internal/accounts/product-session", auth=clerk_auth, include_in_schema=False)
def confirm_existing_product_account(request):
    """Private no-content acknowledgement before the paired Edge touches product data."""
    mounted = mounted_artifact_id()
    if mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact"):
        return HttpResponse(status=503, headers={"Cache-Control": "private, no-store"})
    reply = HttpResponse(status=204, headers={
        "Cache-Control": "private, no-store",
        "Vary": "Authorization",
        "X-ReaderPod-Product-Admission": "readerpod-existing-owner-v1",
    })
    if mounted is not None:
        reply["X-ReaderPod-Django-Artifact"] = mounted
    return reply


api.add_router("/library", library_router, tags=["library"])
api.add_router("/feeds", ingestion_router, tags=["feeds"])
api.add_router("/internal", ingestion_internal_router, tags=["internal-ingestion"])
api.add_router("/discover", discovery_router, tags=["discovery"])
api.add_router("/discover", discovery_catalog_sync_router, tags=["discovery-catalog-sync"])
api.add_router("/authors", authors_router, tags=["authors"])
api.add_router("/publishers", publishers_router, tags=["publishers"])
api.add_router("/translations", translation_router, tags=["translation"])
api.add_router("/users", translation_prefs_router, tags=["translation"])
api.add_router("/reader-audio", audio_router, tags=["reader-audio"])
api.add_router("/co-reader", ai_companion_router, tags=["co-reader"])
api.add_router("/sync", sync_router, tags=["sync-portability"])


@api.get("/internal/release-ready", auth=worker_secret_auth, include_in_schema=False)
def release_ready(request):
    logging.getLogger("readerpod.release_readiness").warning("readerpod_release_proof stage=django_auth_ok")

    from readerpod.release_readiness import private_readiness

    return private_readiness(request)
api.add_router("/extended", extended_router, tags=["extended"])


@api.get("/health", auth=None)
def health(request):
    return {"status": "ok", "service": "readerpod-backend", "version": "0.7.0"}


@api.get("/health/deep", auth=None)
def deep_health(request):
    """Deep readiness probe checking PostgreSQL liveness, Django migration parity, and R2 config."""
    from django.conf import settings as django_settings
    from django.db import connection
    from django.db.migrations.executor import MigrationExecutor

    from apps.library.storage import content_store

    db_ok = False
    db_vendor = str(getattr(connection, "vendor", "unknown"))
    db_error = ""
    pending_migrations: list[str] = []

    try:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.fetchone()
        db_ok = True
        executor = MigrationExecutor(connection)
        targets = executor.loader.graph.leaf_nodes()
        plan = executor.migration_plan(targets)
        pending_migrations = [f"{migration.app_label}.{migration.name}" for migration, _ in plan]
    except Exception as exc:
        db_error = type(exc).__name__

    r2_enabled = content_store.is_r2_enabled
    storage_backend = content_store.backend_mode
    degraded_reasons: list[str] = []
    if not db_ok:
        degraded_reasons.append(f"db_unreachable:{db_error or 'unknown'}")
    if db_ok and pending_migrations:
        degraded_reasons.append("pending_migrations")
    if db_vendor != "sqlite" and not r2_enabled:
        degraded_reasons.append("r2_credentials_missing")

    ready = len(degraded_reasons) == 0
    payload = {
        "status": "ok" if ready else "degraded",
        "service": "readerpod-backend",
        "version": "0.7.0",
        "db_ok": db_ok,
        "db_vendor": db_vendor,
        "pending_migrations_count": len(pending_migrations),
        "pending_migrations": pending_migrations,
        "r2_enabled": r2_enabled,
        "storage_backend": storage_backend,
        "r2_bucket": django_settings.CLOUDFLARE_R2_BUCKET,
        "degraded_reasons": degraded_reasons,
    }
    return api.create_response(request, payload, status=200 if ready else 503)


@api.get("/reader-audio/audio/voices", tags=["reader-audio"])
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


@api.post("/reader-audio/audio/synthesize", tags=["reader-audio"])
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
