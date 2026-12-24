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

    def reply(status, payload, *, newly_created=False):
        result = api.create_response(request, payload, status=status)
        result["Cache-Control"] = "private, no-store"
        result["Vary"] = "Authorization"
        if status == 200:
            result["X-ReaderPod-Native-Setup"] = "readerpod-native-setup-v1"
            if newly_created:
                result["X-ReaderPod-Account-Created"] = "true"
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
    newly_created = False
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
            _, newly_created = UserProfile.objects.get_or_create(clerk_user_id=subject, defaults={
                "email": email, "onboarding_pending": request.headers.get("X-ReaderPod-Onboarding") == "account-v1",
            })
    return reply(200, {"policy": "readerpod-account-v1", "ready": True}, newly_created=newly_created)


class OnboardingStatus(Schema):
    required: bool


@api.get("/users/me/onboarding", response=OnboardingStatus, operation_id="getAccountOnboarding")
@api.post("/users/me/onboarding", response=OnboardingStatus, operation_id="completeAccountOnboarding")
def account_onboarding(request, response: HttpResponse):
    """Read or finish first-run setup only for the authenticated owner."""
    owner = request.auth
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    if request.method == "POST" and owner.onboarding_pending:
        owner.onboarding_pending = False
        owner.save(update_fields=["onboarding_pending"])
    return {"required": owner.onboarding_pending}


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
    elif db_error:
        # A successful ping says nothing about the migration plan if its inspection failed.
        degraded_reasons.append("migration_check_failed")
    elif pending_migrations:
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
def list_official_tts_voices(
    request,
    lang: str | None = None,
    language: str | None = None,
):
    """Return official Fish Audio, Xiaomi MiMo, and Edge TTS voices + Cloudflare AI Gateway status."""
    from apps.audio.tts_providers import (
        FishAudioSTTService,
        UnifiedTTSService,
        default_voice_id_for_language,
    )

    requested_lang = (lang or language or "").strip() or None
    service = UnifiedTTSService()
    stt = FishAudioSTTService()
    voices = service.list_voices(language=requested_lang)
    return {
        "language": requested_lang or "all",
        "total": len(voices),
        "default_voice_id": default_voice_id_for_language(requested_lang) if voices else None,
        "providers": service.provider_status(),
        "stt": {
            "provider": "vercel_ai_gateway",
            "model": stt.VERCEL_MODEL_ID,
            "routed_via": "cloudflare_ai_gateway",
            "configured": stt.is_configured,
        },
        "voices": voices,
    }


@api.get("/reader-audio/audio/voices/{voice_id}/preview", tags=["reader-audio"])
def get_official_voice_preview(
    request,
    voice_id: str,
    lang: str | None = None,
    language: str | None = None,
):
    """Serve static/cached voice preview audio from R2 without repeat TTS charges."""
    from django.http import HttpResponse

    from apps.audio.service import audio_store
    from apps.audio.tts_providers import (
        UnifiedTTSService,
        VoiceCatalogError,
        normalize_voice_language,
        preview_sample_text_for_language,
        resolve_voice_for_preview,
    )
    from apps.core.provider_governance import PaidFallbackNotApprovedError

    requested_lang = (lang or language or "").strip() or None
    if requested_lang and normalize_voice_language(requested_lang) == "yue":
        return api.create_response(
            request,
            {
                "code": "VOICE_UNSUPPORTED",
                "voice_id": voice_id,
                "message": "Cantonese previews are not supported.",
            },
            status=404,
        )

    try:
        spec = resolve_voice_for_preview(voice_id)
    except VoiceCatalogError as exc:
        resp = api.create_response(
            request,
            {
                "code": exc.code,
                "voice_id": voice_id,
                "fallback_voice_id": exc.fallback_voice_id,
                "message": exc.message,
            },
            status=exc.status_code,
        )
        resp["Cache-Control"] = "no-store"
        return resp

    spec_lang = normalize_voice_language(
        spec.language_codes[0] if spec.language_codes else spec.language_tag
    )
    preview_lang = normalize_voice_language(requested_lang) or spec_lang or "en"
    preview_key = f"public-audio/voice-previews/v1/{spec.provider}/{spec.id}/{preview_lang}.mp3"

    cached_bytes = audio_store.get_bytes(preview_key)
    if cached_bytes:
        response = HttpResponse(cached_bytes, content_type="audio/mpeg")
        response["Cache-Control"] = "private, no-store"
        response["X-Content-Type-Options"] = "nosniff"
        response["X-ReaderPod-Cache"] = "HIT"
        response["X-ReaderPod-Voice-Id"] = spec.id
        response["X-ReaderPod-TTS-Provider"] = spec.provider
        return response

    service = UnifiedTTSService()
    sample_text = preview_sample_text_for_language(preview_lang)
    try:
        if spec.provider == "fish_audio":
            audio_bytes = b"".join(
                service.stream_fish_audio(
                    sample_text,
                    reference_id=spec.provider_voice_id,
                    language=preview_lang,
                )
            )
        elif spec.provider == "xiaomi_mimo":
            audio_bytes = b"".join(
                service.stream_mimo_tts(sample_text, voice_id=spec.provider_voice_id)
            )
        else:
            audio_bytes = b"".join(
                service.stream_edge_tts(sample_text, voice_id=spec.provider_voice_id)
            )
        if not audio_bytes:
            raise RuntimeError("Upstream TTS returned an empty preview audio stream.")
    except PaidFallbackNotApprovedError as exc:
        resp = api.create_response(
            request,
            {"code": "TTS_PROVIDER_NOT_APPROVED", "voice_id": spec.id, "message": str(exc)},
            status=403,
        )
        resp["Cache-Control"] = "no-store"
        return resp
    except Exception as exc:
        resp = api.create_response(
            request,
            {
                "code": "TTS_PREVIEW_ERROR",
                "voice_id": spec.id,
                "message": f"{spec.provider} preview failed: {exc}",
            },
            status=502,
        )
        resp["Cache-Control"] = "no-store"
        return resp

    audio_store.put_bytes(preview_key, audio_bytes, content_type="audio/mpeg")
    response = HttpResponse(audio_bytes, content_type="audio/mpeg")
    response["Cache-Control"] = "private, no-store"
    response["X-Content-Type-Options"] = "nosniff"
    response["X-ReaderPod-Cache"] = "MISS"
    response["X-ReaderPod-Voice-Id"] = spec.id
    response["X-ReaderPod-TTS-Provider"] = spec.provider
    return response


class SynthesizeSpeechRequest(Schema):
    text: str = Field(min_length=1, max_length=4000)
    provider: Literal["fish_audio", "xiaomi_mimo", "edge_tts"] = "edge_tts"
    voice_id: str = "en-US-AriaNeural"
    language: str | None = None


@api.post("/reader-audio/audio/synthesize", tags=["reader-audio"])
def synthesize_speech_clip(request, payload: SynthesizeSpeechRequest):
    """Stream synthesized speech chunks via Fish Audio, Xiaomi MiMo (CF AI Gateway), or Edge TTS."""
    import httpx

    from apps.audio.tts_providers import (
        UnifiedTTSService,
        VoiceCatalogError,
        resolve_voice_for_synthesis,
    )
    from apps.core.provider_governance import (
        BudgetAdmissionError,
        ConcurrencyLimitExceededError,
        PaidFallbackNotApprovedError,
    )

    try:
        _canonical_id, resolved_voice_id, resolved_lang = resolve_voice_for_synthesis(
            provider=payload.provider,
            voice_id=payload.voice_id,
            language=payload.language,
        )
    except VoiceCatalogError as exc:
        resp = api.create_response(
            request,
            {
                "code": exc.code,
                "provider": payload.provider,
                "voice_id": payload.voice_id,
                "fallback_voice_id": exc.fallback_voice_id,
                "message": exc.message,
            },
            status=exc.status_code,
        )
        resp["Cache-Control"] = "no-store"
        return resp

    service = UnifiedTTSService()
    chunk_iter = None
    try:
        if payload.provider == "fish_audio":
            chunk_iter = iter(
                service.stream_fish_audio(
                    payload.text,
                    reference_id=resolved_voice_id,
                    language=payload.language or resolved_lang,
                )
            )
        elif payload.provider == "xiaomi_mimo":
            chunk_iter = iter(service.stream_mimo_tts(payload.text, voice_id=resolved_voice_id))
        else:
            chunk_iter = iter(service.stream_edge_tts(payload.text, voice_id=resolved_voice_id))

        # Eagerly pull the first audio chunk before committing to HTTP 200 so upstream failures
        # return a structured JSON error instead of an empty 200 stream.
        first_chunk = next(chunk_iter, None)
        if not first_chunk:
            raise RuntimeError("Upstream TTS returned an empty audio stream.")

        active_iter = chunk_iter
        chunk_iter = None  # Ownership transferred to StreamingHttpResponse

        def _body():
            try:
                yield first_chunk
                yield from active_iter
            finally:
                close_fn = getattr(active_iter, "close", None)
                if callable(close_fn):
                    close_fn()

        response = StreamingHttpResponse(_body(), content_type="audio/mpeg")
        response["X-Accel-Buffering"] = "no"
        return response
    except (BudgetAdmissionError, PaidFallbackNotApprovedError) as exc:
        status_code = getattr(exc, "http_status", 403)
        return api.create_response(
            request,
            {
                "code": "TTS_BILLING_NOT_APPROVED",
                "reason": getattr(getattr(exc, "reason", None), "value", "billing_not_approved"),
                "message": str(exc),
            },
            status=status_code,
        )
    except ConcurrencyLimitExceededError as exc:
        resp = api.create_response(
            request,
            {"code": "TTS_CONCURRENCY_LIMITED", "message": str(exc)},
            status=429,
        )
        resp["Retry-After"] = "2"
        return resp
    except httpx.HTTPStatusError as exc:
        if exc.response is not None and exc.response.status_code == 429:
            raw_ra = exc.response.headers.get("Retry-After", "2")
            retry_after = raw_ra.strip() if isinstance(raw_ra, str) and raw_ra.strip() else "2"
            resp = api.create_response(
                request,
                {
                    "code": "TTS_RATE_LIMITED",
                    "message": f"{payload.provider} rate limited; retry shortly.",
                },
                status=429,
            )
            resp["Retry-After"] = retry_after
            return resp
        return api.create_response(
            request,
            {"code": "TTS_SYNTHESIS_ERROR", "message": f"{payload.provider} synthesis failed: {exc}"},
            status=502,
        )
    except Exception as exc:
        return api.create_response(
            request,
            {"code": "TTS_SYNTHESIS_ERROR", "message": f"{payload.provider} synthesis failed: {exc}"},
            status=502,
        )
    finally:
        if chunk_iter is not None:
            close_fn = getattr(chunk_iter, "close", None)
            if callable(close_fn):
                close_fn()
