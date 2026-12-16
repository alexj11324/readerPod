import hmac
import os
import re
import time
from functools import lru_cache
from typing import Any
from urllib.parse import urlsplit

import jwt
from django.conf import settings
from django.db.models import Exists, OuterRef, Q
from ninja.errors import AuthenticationError
from ninja.security import HttpBearer

from apps.accounts.models import UserProfile

_SUBJECT = re.compile(r"user_[0-9a-zA-Z]{1,96}")
_SESSION = re.compile(r"sess_[0-9a-zA-Z]{1,120}")


def _source_pinned(*, require_receipt: bool = True) -> bool:
    """Never reinterpret unscoped legacy IDs as subjects under a different issuer."""
    issuer = settings.CLERK_ISSUER
    original = settings.READERPOD_CLERK_SOURCE_ISSUER
    # Existing ordinary sessions can retain the explicitly configured issuer.
    # New owner-sensitive actions still require a reviewed source receipt.
    if not issuer or ((require_receipt or original) and issuer != original):
        return False
    try:
        parsed = urlsplit(issuer)
    except (TypeError, ValueError):
        return False
    return bool(
        parsed.hostname
        and issuer == f"https://{parsed.hostname}"
        and not any(c.isspace() for c in issuer)
        and settings.CLERK_JWKS_URL == f"{issuer}/.well-known/jwks.json"
    )


def _valid_clerk_session(payload: dict[str, Any], *, from_browser: bool = False) -> bool:
    if from_browser and "azp" not in payload:
        return False
    if payload.get("iss") != settings.CLERK_ISSUER:
        return False
    audience, expected_audience = payload.get("aud"), settings.CLERK_AUDIENCE
    if expected_audience:
        if audience != expected_audience and not (
            isinstance(audience, list) and expected_audience in audience
            and all(isinstance(value, str) for value in audience)
        ):
            return False
    elif "aud" in payload:
        # An audience-tagged token for a different app isn't an unscoped Clerk session.
        return False
    subject, session = payload.get("sub"), payload.get("sid")
    issued, starts, expires = (payload.get(key) for key in ("iat", "nbf", "exp"))
    now = int(time.time())
    return bool(
        isinstance(subject, str)
        and _SUBJECT.fullmatch(subject)
        and isinstance(session, str)
        and _SESSION.fullmatch(session)
        and payload.get("act") is None
        and payload.get("sts") in (None, "active")
        and all(type(date) is int and date < 2**53 for date in (issued, starts, expires))
        and 0 < issued <= now < expires
        and 0 < starts <= now
        and (
            "azp" not in payload
            or (
                isinstance(payload["azp"], str)
                and payload["azp"] in settings.CLERK_AUTHORIZED_PARTIES
            )
        )
    )


@lru_cache(maxsize=4)
def _get_jwks_client(jwks_url: str) -> jwt.PyJWKClient:
    return jwt.PyJWKClient(jwks_url, cache_keys=False, cache_jwk_set=True, lifespan=300, timeout=3)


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


def existing_product_owner(clerk_user_id: str) -> UserProfile | None:
    """The shared app account fence never allocates from a provider session."""
    from apps.sync.models import ErasureRequest

    withheld = ErasureRequest.objects.filter(
        Q(user_id=OuterRef("pk")) | Q(clerk_user_id=clerk_user_id),
    )
    return UserProfile.objects.filter(clerk_user_id=clerk_user_id).filter(~Exists(withheld)).first()


class ClerkBearerAuth(HttpBearer):
    """Verifies Edge-forwarded API users (X-Worker-Secret) or Clerk RS256 JWTs via JWKS (ADR 0003)."""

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

        return existing_product_owner(api_user_id)

    def __call__(self, request: Any) -> UserProfile | None:
        worker_user = self._authenticate_worker_api_user(request)
        if worker_user is not None:
            return worker_user
        return super().__call__(request)

    @staticmethod
    def verified_clerk_payload(token: str) -> dict[str, Any] | None:
        """Check an end-user session with the configured Clerk key set, never a PAT."""
        if (
            not token
            or len(token) > 16384
            or token.count(".") != 2
            or any(c.isspace() for c in token)
        ):
            return None
        if not _source_pinned(require_receipt=False):
            raise AuthenticationError(503, "Session verification is temporarily unavailable.")
        signing_key = _get_jwks_client(settings.CLERK_JWKS_URL).get_signing_key_from_jwt(token)
        decode_kwargs: dict[str, Any] = {
            "algorithms": ["RS256"],
            "issuer": settings.CLERK_ISSUER,
            "options": {"require": ["iss", "sub", "sid", "iat", "nbf", "exp"]},
        }
        if settings.CLERK_AUDIENCE:
            decode_kwargs["audience"] = settings.CLERK_AUDIENCE
        return jwt.decode(token, signing_key.key, **decode_kwargs)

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

            user = existing_product_owner(clerk_user_id)
            if user is None:
                return None
            # This narrower receipt is for sensitive same-account reader/save
            # flows, never synthesized from the private Worker-service bearer.
            if _source_pinned() and _valid_clerk_session(payload, from_browser="Origin" in request.headers):
                request.readerpod_verified_session = {
                    key: payload[key]
                    for key in ("iss", "sub", "sid", "iat", "nbf", "exp", "fva", "act", "sts", "azp", "aud")
                    if key in payload
                }
            return user
        except Exception:
            return None
