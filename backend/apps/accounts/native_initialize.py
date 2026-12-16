"""Confirm a verified actor's already-linked app account. Never recreate an erased account."""

import hmac
import json
from typing import Any

import jwt
from django.db import DatabaseError

from apps.accounts.auth import (
    ClerkBearerAuth,
    _get_worker_shared_secret,
    _source_pinned,
    _valid_clerk_session,
    existing_product_owner,
)

_DENIED = (401, {"code": "sign_in_required"})
_UNAVAILABLE = (503, {"code": "account_initialization_unavailable"})
_INVALID = (400, {"code": "invalid_account_initialization"})


def initialize_existing_owner(request: Any) -> tuple[int, dict[str, Any]]:
    from readerpod.release_readiness import mounted_artifact_id

    secret = _get_worker_shared_secret()
    declared = request.headers.get("X-ReaderPod-Api-User-Id", "")
    if (
        not secret or not declared
        or not hmac.compare_digest(request.headers.get("X-Worker-Secret", "").encode(), secret.encode())
    ):
        return _DENIED
    mounted = mounted_artifact_id()
    if (
        not mounted or mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact")
        or not _source_pinned()
    ):
        return _UNAVAILABLE
    kind, _, token = request.headers.get("Authorization", "").partition(" ")
    if kind.lower() != "bearer":
        return _DENIED
    try:
        payload = ClerkBearerAuth.verified_clerk_payload(token)
    except (jwt.exceptions.PyJWKClientConnectionError, jwt.exceptions.PyJWKSetError, OSError):
        return _UNAVAILABLE
    except (jwt.PyJWTError, TypeError, ValueError, OverflowError):
        return _DENIED
    if (
        not isinstance(payload, dict)
        or not _valid_clerk_session(payload, from_browser="Origin" in request.headers)
        or payload["sub"] != declared
    ):
        return _DENIED
    # Exactly the no-data POST, not an account ID, preference, query or profile write.
    if (
        request.GET or request.content_type != "application/json"
        or not request.headers.get("Content-Length", "").isdigit()
        or int(request.headers["Content-Length"]) > 64
    ):
        return _INVALID
    try:
        if json.loads(request.body) != {}:
            return _INVALID
    except (ValueError, TypeError):
        return _INVALID
    try:
        if existing_product_owner(declared) is None:
            # Missing profiles could be historical unscoped erasures. Never mint
            # a replacement based on a still-valid session or an unverified claim.
            return _UNAVAILABLE
    except DatabaseError:
        return _UNAVAILABLE
    return 200, {"policy": "readerpod-account-v1", "ready": True}
