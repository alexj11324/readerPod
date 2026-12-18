"""Privacy-safe request correlation middleware between Cloudflare Worker and Django."""

from __future__ import annotations

import hmac
import logging
import re
import time
from collections.abc import Callable

from django.http import HttpRequest, HttpResponse, JsonResponse

from apps.discovery.owner_paywall_snapshot import current_owner_paywall, owner_paywall_operation

SAFE_REQUEST_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
SLOW_REQUEST_THRESHOLD_MS = 1000

logger = logging.getLogger("readerpod.http")


def extract_safe_request_id(raw_value: str | None) -> str:
    """Accept only opaque, non-JWT, non-PII request IDs matching the Edge Worker contract."""
    value = (raw_value or "").strip()
    if value and SAFE_REQUEST_ID_RE.fullmatch(value) and not value.startswith("eyJ"):
        return value
    return ""


class RequestIdMiddleware:
    """Propagate validated X-Request-Id and emit correlated logs for slow or 5xx hops."""

    def __init__(self, get_response: Callable[[HttpRequest], HttpResponse]) -> None:
        self.get_response = get_response

    def __call__(self, request: HttpRequest) -> HttpResponse:
        request_id = extract_safe_request_id(request.META.get("HTTP_X_REQUEST_ID"))
        request.request_id = request_id  # type: ignore[attr-defined]
        started = time.monotonic_ns()
        with owner_paywall_operation():
            revision = request.headers.get("X-ReaderPod-Owner-Paywall-Revision", "")
            if revision and _worker_has_owner_policy_pin(request):
                snapshot = current_owner_paywall()
                # Don't persist a Worker decision under a different owner revision
                # if approval changed while this same operation was in progress.
                if snapshot is None or str(snapshot.revision) != revision:
                    return JsonResponse({"code": "owner_paywall_snapshot_changed"}, status=503,
                                        headers={"Cache-Control": "private, no-store", "Retry-After": "1"})
            response = self.get_response(request)
        elapsed_ms = (time.monotonic_ns() - started) // 1_000_000

        if request_id and "X-Request-Id" not in response:
            response["X-Request-Id"] = request_id

        if elapsed_ms >= SLOW_REQUEST_THRESHOLD_MS or response.status_code >= 500:
            logger.warning(
                "readerpod_django_http request_id=%s method=%s path=%s status=%d elapsed_ms=%d",
                request_id or "-",
                request.method,
                request.path,
                response.status_code,
                elapsed_ms,
            )
        return response



def _worker_has_owner_policy_pin(request: HttpRequest) -> bool:
    from apps.accounts.auth import _get_worker_shared_secret

    expected = _get_worker_shared_secret()
    supplied = request.headers.get("X-Worker-Secret", "")
    return bool(expected and supplied and hmac.compare_digest(expected, supplied))
