import hashlib
import logging
import re
import time
from functools import lru_cache
from pathlib import Path

from django.db import connection
from django.db.migrations.executor import MigrationExecutor
from django.http import JsonResponse

logger = logging.getLogger(__name__)


def _skip_observation(_stage: str) -> None:
    pass


def readiness_payload(nonce: str, source: str, db=connection, observe=_skip_observation):
    if not re.fullmatch(r"[0-9a-f]{32}", nonce) or not re.fullmatch(r"[0-9a-f]{40}", source):
        return None
    if db.vendor != "postgresql":
        return None
    observe("sql_begin")
    with db.cursor() as cursor:
        cursor.execute("SELECT 1")
        if cursor.fetchone() != (1,):
            return None
    observe("sql_ok")
    observe("migration_check_begin")
    executor = MigrationExecutor(db)
    executor.loader.check_consistent_history(db)
    targets = sorted(executor.loader.graph.leaf_nodes())
    if not targets or executor.migration_plan(targets):
        return None
    observe("migration_check_ok")
    leaf_bytes = "".join(f"{app}.{name}\n" for app, name in targets).encode()
    return {
        "nonce": nonce, "djangoSource": source,
        "migrationLeafDigest": "sha256:" + hashlib.sha256(leaf_bytes).hexdigest(),
        "pendingMigrations": 0, "dbVendor": "postgresql",
    }


@lru_cache(maxsize=1)
def mounted_artifact_id():
    try:
        value = Path("/app/.readerpod-artifact-id").read_text().strip()
    except OSError:
        return None
    return value if re.fullmatch(r"[0-9a-f]{64}", value) else None


def private_readiness(request):
    # The external adapter owns the stage-only transport secret. The mounted
    # Ninja route separately requires the standard Worker service credential.
    def respond(data, status):
        response = JsonResponse(data, status=status)
        response["Cache-Control"] = "private, no-store"
        return response

    started = time.monotonic_ns()
    request_id = getattr(request, "request_id", "") or "-"

    def observe(stage: str) -> None:
        logger.warning(
            "readerpod_release_proof request_id=%s stage=%s elapsed_ms=%d",
            request_id,
            stage,
            (time.monotonic_ns() - started) // 1_000_000,
        )

    # This handler is mounted only behind Ninja's Worker service auth.
    observe("django_route_enter")
    try:
        source = Path("/app/.readerpod-source-revision").read_text().strip()
        payload = readiness_payload(request.GET.get("nonce", ""), source, observe=observe)
    except Exception:
        observe("django_check_error")
        return respond({"code": "release_pair_unavailable"}, 503)
    if payload is None:
        observe("django_check_rejected")
        return respond({"code": "release_pair_unavailable"}, 503)
    artifact = mounted_artifact_id()
    if artifact:
        payload["djangoArtifact"] = artifact
    observe("django_http_ok")
    return respond(payload, 200)
