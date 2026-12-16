"""Read existing first-party ownership; never create, migrate or alias a profile."""

import hashlib
from typing import Any

import jwt
from django.db import DatabaseError

from apps.accounts.auth import ClerkBearerAuth, _source_pinned, _valid_clerk_session
from apps.sync.models import ErasureRequest, UserEntitlement

_DENIED = (401, {"code": "unauthorized"})
_UNAVAILABLE = (503, {"code": "clerk_owner_unavailable"})


def _verified_subject(request: Any, auth: ClerkBearerAuth) -> tuple[int, str | None]:
    # Only a first-party bearer session. Ignore client-supplied identity hints;
    # delegation headers, query parameters and mixed auth are not accepted.
    if (
        request.GET
        or request.headers.get("X-ReaderPod-Api-User-Id")
        or request.headers.get("X-Worker-Secret")
    ):
        return 401, None
    kind, sep, token = request.headers.get("Authorization", "").partition(" ")
    if (
        kind.lower() != "bearer"
        or not sep
        or not token
        or len(token) > 16384
        or token.count(".") != 2
        or any(c.isspace() for c in token)
    ):
        return 401, None
    if not _source_pinned():
        return 503, None
    try:
        payload = auth.verified_clerk_payload(token)
    except (jwt.exceptions.PyJWKClientConnectionError, jwt.exceptions.PyJWKSetError, OSError):
        return 503, None
    except (jwt.PyJWTError, TypeError, ValueError, OverflowError):
        return 401, None
    if not isinstance(payload, dict) or not _valid_clerk_session(
        payload, from_browser="Origin" in request.headers
    ):
        return 401, None

    return 200, payload["sub"]


def lookup_current_owner(request: Any, auth: ClerkBearerAuth) -> tuple[int, dict[str, str]]:
    status, subject = _verified_subject(request, auth)
    if subject is None:
        return _DENIED if status == 401 else _UNAVAILABLE
    from readerpod.release_readiness import mounted_artifact_id

    mounted = mounted_artifact_id()
    if not mounted or mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact"):
        return _UNAVAILABLE
    # One snapshot of the existing direct subject, its one-to-one billing
    # binding and deletion fence. No allocation, email lookup or login handoff.
    try:
        binding = (
            UserEntitlement.objects.filter(user__clerk_user_id=subject)
            .exclude(user_id__in=ErasureRequest.objects.values("user_id"))
            .values_list("user_id", "revenuecat_app_user_id")
            .first()
        )
    except DatabaseError:
        return _UNAVAILABLE
    if binding is None:
        return _UNAVAILABLE
    user_id, billing = binding
    owner = (
        "rp_owner_" + hashlib.sha256(f"readerpod-native-owner-v1:{user_id}".encode()).hexdigest()
    )
    # Only a pre-existing legacy mapping or the already-bound purpose-separated
    # handle can satisfy the iOS DTO. This receipt grants no Pro entitlement.
    if billing not in (subject, owner):
        return _UNAVAILABLE
    return 200, {
        "policy": "readerpod-identity-v1",
        "owner_handle": owner,
        "billing_identity": billing,
    }
