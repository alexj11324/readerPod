from functools import lru_cache
from typing import Any

import jwt
from django.conf import settings
from ninja.security import HttpBearer

from apps.accounts.models import UserProfile


@lru_cache(maxsize=4)
def _get_jwks_client(jwks_url: str) -> jwt.PyJWKClient:
    return jwt.PyJWKClient(jwks_url, cache_keys=True)


class ClerkBearerAuth(HttpBearer):
    """Verifies Clerk-issued Bearer JWTs via JWKS and resolves UserProfile (ADR 0003)."""

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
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
            user, _ = UserProfile.objects.get_or_create(
                clerk_user_id=clerk_user_id,
                defaults={"email": email},
            )
            return user
        except Exception:
            return None
