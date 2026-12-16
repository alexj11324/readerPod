"""Capability of the responding process, not of the requesting Worker."""

from typing import Any

from django.http import HttpResponse
from ninja.errors import HttpError

from readerpod import release_readiness

EXPECTED = "X-ReaderPod-Expected-Django-Artifact"
MOUNTED = "X-ReaderPod-Django-Artifact"


def verified_mount(request: Any, *, paired_only: bool = True) -> str | None:
    """Call after service/owner authentication and before any side effect.

    A release-pinned caller never gets an answer from an unpinned container.
    Existing unpaired catalog replication remains usable in the bridge phase;
    its result must not be mistaken for a paired receipt.
    """
    expected = request.headers.get(EXPECTED)
    if expected is None and not paired_only:
        return None
    actual = release_readiness.mounted_artifact_id()
    if not actual or actual != expected:
        raise HttpError(503, "discover_rpc_unavailable")
    return actual


def confirmed(response: HttpResponse, mounted: str | None) -> HttpResponse:
    response["Cache-Control"] = "private, no-store"
    if mounted is not None:
        response[MOUNTED] = mounted
    return response
