import hashlib
import hmac
import os
from functools import lru_cache
from typing import Any

import jwt
from django.conf import settings
from django.db.models import Exists, OuterRef, Q
from ninja.security import HttpBearer

from apps.accounts.models import UserProfile


def hash_clerk_subject_id(clerk_user_id: str) -> str:
    """Deterministic non-PII subject digest used for anti-resurrection fencing and audit receipts."""
    return hashlib.sha256(f"clerk_subject:{clerk_user_id.strip()}".encode("utf-8")).hexdigest()


def is_clerk_subject_erased(clerk_user_id: str) -> bool:
    """True when a Clerk subject has an active/completed erasure fence or verified deletion receipt."""
    from apps.sync.models import ErasureAuditReceipt, ErasureRequest

    normalized = clerk_user_id.strip()
    if not normalized:
        return False
    if ErasureRequest.objects.filter(clerk_user_id=normalized).exists():
        return True
    return ErasureAuditReceipt.objects.filter(
        user_id_sha256=hash_clerk_subject_id(normalized),
        clerk_deleted=True,
    ).exists()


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


def active_product_profile(subject: str) -> UserProfile | None:
    """One existing-owner lookup; never provision a profile or read product data."""
    from apps.sync.models import ErasureAuditReceipt, ErasureRequest

    normalized = subject.strip()
    if not normalized:
        return None
    held = ErasureRequest.objects.filter(Q(user_id=OuterRef("pk")) | Q(clerk_user_id=normalized))
    erased_receipt = ErasureAuditReceipt.objects.filter(
        user_id_sha256=hash_clerk_subject_id(normalized),
        clerk_deleted=True,
    )
    return (
        UserProfile.objects.filter(clerk_user_id=normalized)
        .filter(~Exists(held))
        .filter(~Exists(erased_receipt))
        .first()
    )


class ClerkBearerAuth(HttpBearer):
    """Authenticate an active existing owner, via a Clerk session or the verified Edge identity."""

    def _verified_worker_subject(self, request: Any) -> str | None:
        expected_secret = _get_worker_shared_secret()
        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        if not expected_secret or not provided_secret or not hmac.compare_digest(provided_secret, expected_secret):
            return None
        subject = _extract_header(request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID")
        return subject if 1 <= len(subject) <= 128 else None

    def __call__(self, request: Any) -> UserProfile | None:
        subject = self._verified_worker_subject(request)
        if subject is not None:
            # Never substitute a second identity when this verified owner is held.
            return active_product_profile(subject)
        return super().__call__(request)

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        subject = self._verified_worker_subject(request)
        if subject is not None:
            return active_product_profile(subject)
        identity = _clerk_identity(token, enrollment=True)
        if identity is None:
            return None
        return active_product_profile(identity[0])


# The explicit import replay already depends on this name. Both ordinary
# routes and replay now use exactly the same read-only owner admission.
ExistingClerkBearerAuth = ClerkBearerAuth
