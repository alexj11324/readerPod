import hmac
import os
from functools import lru_cache
from typing import Any

import jwt
from django.conf import settings
from django.db.models import Exists, OuterRef, Q
from ninja.security import HttpBearer

from apps.accounts.membership import attach_verified_membership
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


_RETIRED_PAT_PREFIXES = ("rp_live_", "rp_pat_")


def _is_retired_pat_token(token: str) -> bool:
    return token.strip().lower().startswith(_RETIRED_PAT_PREFIXES)


def _has_retired_pat_authorization(request: Any, token: str | None = None) -> bool:
    if token is not None and _is_retired_pat_token(token):
        return True
    auth_header = _extract_header(request, "Authorization", "HTTP_AUTHORIZATION")
    if not auth_header:
        return False
    parts = auth_header.split(None, 1)
    if len(parts) == 2 and parts[0].lower() == "bearer" and _is_retired_pat_token(parts[1]):
        return True
    return _is_retired_pat_token(auth_header)


def active_product_profile(subject: str) -> UserProfile | None:
    """One existing-owner lookup; never provision a profile or read product data."""
    from apps.sync.models import ErasureRequest

    held = ErasureRequest.objects.filter(Q(user_id=OuterRef("pk")) | Q(clerk_user_id=subject))
    return UserProfile.objects.filter(clerk_user_id=subject).filter(~Exists(held)).first()


class DirectClerkSessionBearerAuth(HttpBearer):
    """Require a direct interactive Clerk session JWT for an active owner; reject bridged worker headers."""

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        if _has_retired_pat_authorization(request, token):
            return None
        if (
            _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
            or _extract_header(request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID")
        ):
            return None
        identity = _clerk_identity(token, enrollment=True)
        if identity is None:
            return None
        return active_product_profile(identity[0])


class ClerkBearerAuth(HttpBearer):
    """Authenticate an active existing owner via a Clerk session or an internal Edge-verified subject (never retired PATs)."""

    def _verified_worker_subject(self, request: Any) -> str | None:
        expected_secret = _get_worker_shared_secret()
        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        if not expected_secret or not provided_secret or not hmac.compare_digest(provided_secret, expected_secret):
            return None
        subject = _extract_header(request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID")
        return subject if 1 <= len(subject) <= 128 else None

    def _worker_profile(self, request: Any, subject: str) -> UserProfile | None:
        user = active_product_profile(subject)
        if user is not None:
            attach_verified_membership(user, _extract_header(
                request, "X-ReaderPod-Membership", "HTTP_X_READERPOD_MEMBERSHIP"
            ))
        return user

    def __call__(self, request: Any) -> UserProfile | None:
        if _has_retired_pat_authorization(request):
            return None
        subject = self._verified_worker_subject(request)
        if subject is not None:
            # Never substitute a second identity when this verified owner is held.
            return self._worker_profile(request, subject)
        return super().__call__(request)

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        if _has_retired_pat_authorization(request, token):
            return None
        subject = self._verified_worker_subject(request)
        if subject is not None:
            return self._worker_profile(request, subject)
        identity = _clerk_identity(token, enrollment=True)
        if identity is None:
            return None
        return active_product_profile(identity[0])


# The explicit import replay already depends on this name. Both ordinary
# routes and replay now use exactly the same read-only owner admission.
ExistingClerkBearerAuth = ClerkBearerAuth
