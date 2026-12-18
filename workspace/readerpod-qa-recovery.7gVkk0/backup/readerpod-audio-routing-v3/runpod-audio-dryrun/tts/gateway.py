"""Private, fail-closed ASGI shape. Never import a GPU model at module import."""

import hashlib
import json
from collections.abc import Callable, Mapping
from threading import BoundedSemaphore

from starlette.applications import Starlette
from starlette.concurrency import run_in_threadpool
from starlette.requests import ClientDisconnect, Request
from starlette.responses import Response
from starlette.routing import Route

from .adapter import NamedRuntime, Speech, Unsupported

NO_STORE = {"Cache-Control": "private, no-store"}
LIMIT = 16384
# An application-supplied verifier must issue a fresh lease recheck, or None.
# Runpod gateway possession alone is not an owner/content-bound ReaderPod grant.
Recheck = Callable[[], bool]
Approve = Callable[[Mapping[str, str], str], Recheck | None]


def _unique(pairs):
    row = dict(pairs)
    if len(row) != len(pairs):
        raise Unsupported("Ambiguous fields")
    return row


def application(
    runtime: NamedRuntime | None = None,
    *,
    ready: Callable[[], bool] | None = None,
    approve: Approve | None = None,
) -> Starlette:
    def healthy():
        try:
            return (
                runtime is not None
                and approve is not None
                and ready is not None
                and ready() is True
            )
        except Exception:
            return False

    # Use platform routing/backpressure, not a custom batching scheduler.
    resident = BoundedSemaphore(value=1)

    async def health(request: Request):
        return Response(status_code=200 if healthy() else 503, headers=NO_STORE)

    async def speech(request: Request):
        if not healthy() or runtime is None or approve is None:
            return Response(status_code=503, headers=NO_STORE)
        if (
            request.url.query
            or request.headers.get("content-type", "").split(";")[0]
            != "application/json"
        ):
            return Response(status_code=400, headers=NO_STORE)
        try:
            body = bytearray()
            async for chunk in request.stream():
                if len(body) + len(chunk) > LIMIT:
                    return Response(status_code=413, headers=NO_STORE)
                body.extend(chunk)
            recheck = approve(request.headers, hashlib.sha256(body).hexdigest())
            if not recheck or recheck() is not True:
                return Response(status_code=403, headers=NO_STORE)
            try:
                wire = json.loads(body.decode("utf-8"), object_pairs_hook=_unique)
                item = Speech.parse(runtime.alias, wire)
                item.text.encode("utf-8")
            except (ValueError, RecursionError):
                return Response(status_code=422, headers=NO_STORE)
            if not resident.acquire(blocking=False):
                return Response(status_code=429, headers=NO_STORE)
            try:
                if await request.is_disconnected() or recheck() is not True:
                    return Response(status_code=409, headers=NO_STORE)
                result = await run_in_threadpool(runtime.speak, item)
                if (
                    await request.is_disconnected()
                    or not healthy()
                    or recheck() is not True
                ):
                    return Response(status_code=409, headers=NO_STORE)
                return Response(
                    result.pcm,
                    media_type="application/octet-stream",
                    headers=NO_STORE
                    | {
                        "X-Audio-Format": "pcm-s16le-mono",
                        "X-Audio-Sample-Rate": str(result.rate),
                        "X-Audio-Frames": str(result.frames),
                        "X-Audio-SHA256": hashlib.sha256(result.pcm).hexdigest(),
                    },
                )
            finally:
                resident.release()
        except ClientDisconnect:
            return Response(status_code=409, headers=NO_STORE)
        except Exception:
            # Never echo articles, identity, authorization headers or upstream stack traces.
            return Response(status_code=503, headers=NO_STORE)

    return Starlette(
        debug=False,
        routes=[
            Route("/health", health, methods=["GET"]),
            Route("/v1/audio/speech", speech, methods=["POST"]),
        ],
    )


# Configuration-free startup must be unavailable; only an independently approved
# service composition may inject a single pinned engine, admission and readiness.
app = application()
