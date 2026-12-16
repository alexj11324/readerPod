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


class ClerkBearerAuth(HttpBearer):
    """Verifies Edge-forwarded API users (X-Worker-Secret) or Clerk RS256 JWTs via JWKS (ADR 0003)."""

    def _resolve_profile(self, clerk_user_id: str, email: str) -> UserProfile | None:
        user, _ = UserProfile.objects.get_or_create(
            clerk_user_id=clerk_user_id,
            defaults={"email": email},
        )
        return user

    def _authenticate_worker_api_user(self, request: Any) -> UserProfile | None:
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

        return self._resolve_profile(api_user_id, "")

    def __call__(self, request: Any) -> UserProfile | None:
        worker_user = self._authenticate_worker_api_user(request)
        if worker_user is not None:
            return worker_user
        return super().__call__(request)

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        worker_user = self._authenticate_worker_api_user(request)
        if worker_user is not None:
            return worker_user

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

            return self._resolve_profile(clerk_user_id, payload.get("email") or "")
        except Exception:
            return None


class ExistingClerkBearerAuth(ClerkBearerAuth):
    """Use ordinary bearer verification without provisioning a missing profile."""

    def _resolve_profile(self, clerk_user_id: str, email: str) -> UserProfile | None:
        return UserProfile.objects.filter(clerk_user_id=clerk_user_id).first()


existing_product_auth = ExistingClerkBearerAuth()
