"""Pillar 5 Django performance telemetry middleware (`Server-Timing` + SQL SLO breach logger).

Uses `django.db.connection.execute_wrapper` so query count and SQL wall time are
accurately measured in BOTH `DEBUG=True` and `DEBUG=False` (production) without
retaining query SQL text in memory.

Ready to wire into `readerpod.settings.MIDDLEWARE` right after Wave 2 merges.
"""

from __future__ import annotations

import json
import logging
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

from django.conf import settings
from django.db import connection
from django.http import HttpRequest, HttpResponse

logger = logging.getLogger("readerpod.perf")


@dataclass(frozen=True)
class RouteSloThresholds:
    max_sql_count: int
    max_sql_ms: float
    max_total_ms: float


DEFAULT_SLO_THRESHOLDS = RouteSloThresholds(
    max_sql_count=15,
    max_sql_ms=200.0,
    max_total_ms=500.0,
)

# Longest-prefix-match overrides for hot API surfaces.
ROUTE_SLO_OVERRIDES: tuple[tuple[str, RouteSloThresholds], ...] = (
    ("/v1/library/items", RouteSloThresholds(max_sql_count=10, max_sql_ms=150.0, max_total_ms=400.0)),
    ("/v1/discover", RouteSloThresholds(max_sql_count=20, max_sql_ms=250.0, max_total_ms=600.0)),
    ("/v1/sync", RouteSloThresholds(max_sql_count=18, max_sql_ms=250.0, max_total_ms=600.0)),
    ("/v1/health", RouteSloThresholds(max_sql_count=2, max_sql_ms=25.0, max_total_ms=100.0)),
)


class _SqlRequestMetrics:
    """Lightweight per-request SQL accumulator invoked via `connection.execute_wrapper`."""

    __slots__ = ("count", "total_ns")

    def __init__(self) -> None:
        self.count = 0
        self.total_ns = 0

    def __call__(
        self,
        execute: Callable[[str, Any, bool, dict[str, Any]], Any],
        sql: str,
        params: Any,
        many: bool,
        context: dict[str, Any],
    ) -> Any:
        started_ns = time.monotonic_ns()
        try:
            return execute(sql, params, many, context)
        finally:
            self.count += 1
            self.total_ns += time.monotonic_ns() - started_ns

    @property
    def total_ms(self) -> float:
        return round(self.total_ns / 1_000_000.0, 2)


def resolve_slo_thresholds(path: str) -> RouteSloThresholds:
    """Resolve active SLO thresholds for `path`, honoring optional Django settings overrides."""
    override_max_sql = getattr(settings, "PERF_SLO_MAX_SQL_COUNT", None)
    override_max_sql_ms = getattr(settings, "PERF_SLO_MAX_SQL_MS", None)
    override_max_total_ms = getattr(settings, "PERF_SLO_MAX_TOTAL_MS", None)

    base = DEFAULT_SLO_THRESHOLDS
    for prefix, thresholds in ROUTE_SLO_OVERRIDES:
        if path.startswith(prefix):
            base = thresholds
            break

    return RouteSloThresholds(
        max_sql_count=int(override_max_sql) if override_max_sql is not None else base.max_sql_count,
        max_sql_ms=float(override_max_sql_ms) if override_max_sql_ms is not None else base.max_sql_ms,
        max_total_ms=(
            float(override_max_total_ms) if override_max_total_ms is not None else base.max_total_ms
        ),
    )


def format_server_timing(*, total_ms: float, sql_ms: float, sql_count: int) -> str:
    """Build RFC 6797 / W3C `Server-Timing` header entries for request wall & DB time."""
    return (
        f"total;dur={total_ms:.2f}, "
        f'db;dur={sql_ms:.2f};desc="sql_count={sql_count}"'
    )


class PerformanceTelemetryMiddleware:
    """Attach `Server-Timing` header and emit structured `perf_slo_breach` warnings."""

    def __init__(self, get_response: Callable[[HttpRequest], HttpResponse]) -> None:
        self.get_response = get_response

    def __call__(self, request: HttpRequest) -> HttpResponse:
        metrics = _SqlRequestMetrics()
        started_ns = time.monotonic_ns()
        response: HttpResponse | None = None
        raised_exc: BaseException | None = None

        try:
            with connection.execute_wrapper(metrics):
                response = self.get_response(request)
        except BaseException as exc:
            raised_exc = exc
            raise
        finally:
            total_ms = round((time.monotonic_ns() - started_ns) / 1_000_000.0, 2)
            sql_ms = metrics.total_ms
            sql_count = metrics.count

            try:
                self._finalize(
                    request=request,
                    response=response,
                    total_ms=total_ms,
                    sql_ms=sql_ms,
                    sql_count=sql_count,
                    failed=raised_exc is not None,
                )
            except Exception:
                # Telemetry must NEVER mask or crash an application request/exception.
                logger.debug("perf_middleware_finalize_failed", exc_info=True)

        return response

    def _finalize(
        self,
        *,
        request: HttpRequest,
        response: HttpResponse | None,
        total_ms: float,
        sql_ms: float,
        sql_count: int,
        failed: bool,
    ) -> None:
        if response is not None:
            timing_value = format_server_timing(
                total_ms=total_ms,
                sql_ms=sql_ms,
                sql_count=sql_count,
            )
            existing = response.get("Server-Timing", "")
            response["Server-Timing"] = (
                f"{existing}, {timing_value}" if existing else timing_value
            )

        path = getattr(request, "path", "") or ""
        thresholds = resolve_slo_thresholds(path)
        breaches: list[str] = []
        if sql_count > thresholds.max_sql_count:
            breaches.append(f"sql_count:{sql_count}>{thresholds.max_sql_count}")
        if sql_ms > thresholds.max_sql_ms:
            breaches.append(f"sql_ms:{sql_ms:.2f}>{thresholds.max_sql_ms:.2f}")
        if total_ms > thresholds.max_total_ms:
            breaches.append(f"total_ms:{total_ms:.2f}>{thresholds.max_total_ms:.2f}")

        if breaches:
            payload = {
                "event": "perf_slo_breach",
                "request_id": getattr(request, "request_id", "") or "-",
                "method": getattr(request, "method", "") or "-",
                "path": path,
                "status": response.status_code if response is not None else 500,
                "failed": failed,
                "total_ms": total_ms,
                "sql_count": sql_count,
                "sql_ms": sql_ms,
                "breaches": breaches,
                "thresholds": {
                    "max_sql_count": thresholds.max_sql_count,
                    "max_sql_ms": thresholds.max_sql_ms,
                    "max_total_ms": thresholds.max_total_ms,
                },
            }
            logger.warning("%s", json.dumps(payload, sort_keys=True))
