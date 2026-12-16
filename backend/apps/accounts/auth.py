import hmac
import os
from functools import lru_cache
from typing import Any

import jwt
from django.conf import settings
from ninja.security import HttpBearer

from apps.accounts.erasure_boundary import profile_for_verified_subject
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


def verified_clerk_identity(token: str) -> tuple[str, str] | None:
    """One Clerk identity verifier for ordinary auth and explicit enrollment."""
    jwks_url = settings.CLERK_JWKS_URL
    if not jwks_url:
        return None
    try:
        signing_key = _get_jwks_client(jwks_url).get_signing_key_from_jwt(token)
        decode_kwargs: dict[str, Any] = {"algorithms": ["RS256"]}
        if settings.CLERK_ISSUER:
            decode_kwargs["issuer"] = settings.CLERK_ISSUER
        if settings.CLERK_AUDIENCE:
            decode_kwargs["audience"] = settings.CLERK_AUDIENCE
        else:
            decode_kwargs["options"] = {"verify_aud": False}

        payload = jwt.decode(token, signing_key.key, **decode_kwargs)
        clerk_user_id = payload.get("sub")
        if not clerk_user_id:
            return None

        email = payload.get("email") or ""
        if not isinstance(clerk_user_id, str) or not 1 <= len(clerk_user_id) <= 128:
            return None
        return clerk_user_id, email if isinstance(email, str) else ""
    except Exception:
        return None


class ClerkSessionIdentityAuth(HttpBearer):
    """Verify only the issuer identity; never allocate a local owner in auth."""

    def authenticate(self, request: Any, token: str) -> tuple[str, str] | None:
        return verified_clerk_identity(token)


class ClerkBearerAuth(HttpBearer):
    """Verifies Edge-forwarded API users (X-Worker-Secret) or Clerk RS256 JWTs via JWKS (ADR 0003)."""

    def __init__(self, *, provision_profile: bool = False) -> None:
        super().__init__()
        self._provision_profile = provision_profile

    def _resolve_profile(self, subject: str, *, email: str = "") -> UserProfile | None:
        return profile_for_verified_subject(subject, email=email, provision_profile=self._provision_profile)

    def _verified_worker_subject(self, request: Any) -> str | None:
        # The explicit initializer requires a Clerk user session; a forwarded
        # internal owner identity must not be able to create an account.
        if self._provision_profile:
            return None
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
            return self._resolve_profile(worker_subject)
        return super().__call__(request)

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        worker_subject = self._verified_worker_subject(request)
        if worker_subject is not None:
            # A verified but fenced Worker subject must never fall back to
            # a different bearer credential on the same request.
            return self._resolve_profile(worker_subject)

        verified = verified_clerk_identity(token)
        if not verified:
            return None
        subject, email = verified
        return self._resolve_profile(subject, email=email)



class ExistingClerkBearerAuth(ClerkBearerAuth):
    """Use the same verified owner fence without creating a profile."""

    def __init__(self) -> None:
        super().__init__(provision_profile=False)


existing_product_auth = ExistingClerkBearerAuth()
