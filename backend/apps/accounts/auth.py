import hmac
import os
from functools import lru_cache
from typing import Any

import jwt
from django.conf import settings
from ninja.security import HttpBearer

from apps.accounts.models import UserProfile


@lru_cache(maxsize=4)
def _get_jwks_client(jwks_url: str) -> jwt.PyJWKClient:
    return jwt.PyJWKClient(jwks_url, cache_keys=True)


def _get_worker_shared_secret() -> str:
    configured = getattr(settings, "WORKER_SHARED_SECRET", None)
    if configured is None:
        configured = (
            os.environ.get("WORKER_SHARED_SECRET")
            or os.environ.get("INTERNAL_WORKER_SECRET")
            or ""
        )
    return str(configured).strip()


def _extract_header(request: Any, header_name: str, meta_key: str) -> str:
    headers = getattr(request, "headers", None)
    if headers is not None:
        val = headers.get(header_name)
        if val:
            return str(val).strip()
    meta = getattr(request, "META", None)
    if isinstance(meta, dict):
        val = meta.get(meta_key)
        if val:
            return str(val).strip()
    return ""


def _clerk_identity(token: str, *, enrollment: bool = False) -> tuple[str, str] | None:
    jwks_url = settings.CLERK_JWKS_URL
    issuer = settings.CLERK_ISSUER
    if not jwks_url or (enrollment and not issuer):
        return None
    try:
        signing_key = _get_jwks_client(jwks_url).get_signing_key_from_jwt(token)
        options: dict[str, Any] = {"verify_aud": bool(settings.CLERK_AUDIENCE)}
        if enrollment:
            options["require"] = ["sub", "sid", "exp"]
        args: dict[str, Any] = {"algorithms": ["RS256"], "options": options}
        if issuer:
            args["issuer"] = issuer
        if settings.CLERK_AUDIENCE:
            args["audience"] = settings.CLERK_AUDIENCE
        payload = jwt.decode(token, signing_key.key, **args)
        subject = payload.get("sub")
        email = payload.get("email")
        if not isinstance(subject, str) or not 1 <= len(subject) <= 128:
            return None
        if enrollment:
            session = payload.get("sid")
            if (not isinstance(session, str) or not 1 <= len(session) <= 128 or session.strip() != session
                    or payload.get("sts") not in (None, "active") or payload.get("act") is not None):
                return None
        return subject, (email[:254] if isinstance(email, str) else "")
    except Exception:
        return None


class ClerkEnrollmentIdentityAuth(HttpBearer):
    """Verify a Clerk session for setup without creating or selecting a local profile."""

    def authenticate(self, request: Any, token: str) -> tuple[str, str] | None:
        if request.headers.get("X-Worker-Secret") or request.headers.get("X-ReaderPod-Api-User-Id"):
            return None
        return _clerk_identity(token, enrollment=True)


class ClerkBearerAuth(HttpBearer):
    """Verifies Edge-forwarded API users (X-Worker-Secret) or Clerk RS256 JWTs via JWKS (ADR 0003)."""

    def _resolve_profile(self, clerk_user_id: str, email: str) -> UserProfile | None:
        user, _ = UserProfile.objects.get_or_create(
            clerk_user_id=clerk_user_id,
            defaults={"email": email},
        )
        return user

    def _verified_worker_subject(self, request: Any) -> str | None:
        expected_secret = _get_worker_shared_secret()
        if not expected_secret:
            return None

        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        if not provided_secret or not hmac.compare_digest(provided_secret, expected_secret):
            return None

        api_user_id = _extract_header(
            request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID"
        )
        if not api_user_id or len(api_user_id) > 128:
            return None

        return api_user_id

    def __call__(self, request: Any) -> UserProfile | None:
        worker_subject = self._verified_worker_subject(request)
        if worker_subject is not None:
            return self._resolve_profile(worker_subject, "")
        return super().__call__(request)

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        worker_subject = self._verified_worker_subject(request)
        if worker_subject is not None:
            return self._resolve_profile(worker_subject, "")

        identity = _clerk_identity(token)
        if identity is None:
            return None
        try:
            return self._resolve_profile(*identity)
        except Exception:
            return None


class ExistingClerkBearerAuth(ClerkBearerAuth):
    """Use ordinary bearer verification without provisioning a missing profile."""

    def _resolve_profile(self, clerk_user_id: str, email: str) -> UserProfile | None:
        return UserProfile.objects.filter(clerk_user_id=clerk_user_id).first()
