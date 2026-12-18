"""Exact private worker witness for a user-directed Discover save only."""

import hashlib
import hmac
import re
import time

from django.http.request import RawPostDataException

from apps.accounts.auth import _get_worker_shared_secret, _source_pinned, _valid_clerk_session


def _verified_witness(request, shared: str, key: str) -> str | None:
    # Matching X-Worker-Secret alone would trust a header forwarded by an
    # older Worker. Bind the verified caller, operation key and *raw* body.
    match = re.fullmatch(
        r"(edge-discover-v1|edge-discover-read-v1)\.([0-9]{10})\.([a-f0-9]{64})",
        request.headers.get("X-ReaderPod-Import-Origin", ""),
    )
    authorization = request.headers.get("Authorization", "")
    if not match or not shared or not authorization:
        return None
    mode, stamp, signature = match.groups()
    if not -5 <= int(time.time()) - int(stamp) <= 60:
        return None
    try:
        body_sha = hashlib.sha256(request.body).hexdigest()
    except (RawPostDataException, OSError):
        return None
    wire = "\n".join(
        ["readerpod.import.witness.v1", mode, stamp, hashlib.sha256(authorization.encode()).hexdigest(), hashlib.sha256(key.encode()).hexdigest(), body_sha]
    )
    expected = hmac.new(shared.encode(), wire.encode(), hashlib.sha256).hexdigest()
    return mode if hmac.compare_digest(signature, expected) else None


def trusted_witness(request, user, key):
    session = getattr(request, "readerpod_verified_session", None)
    shared = _get_worker_shared_secret()
    marker = _verified_witness(request, shared, key)
    if marker is None:
        return None
    if (
        not shared
        or not hmac.compare_digest(
            shared.encode(), request.headers.get("X-Worker-Secret", "").encode()
        )
        or request.headers.get("X-ReaderPod-Api-User-Id")
        or not isinstance(session, dict)
        or not _source_pinned()
        or not _valid_clerk_session(session)
        or session["sub"] != user.clerk_user_id
        or key != key.strip()
    ):
        return None
    return marker


