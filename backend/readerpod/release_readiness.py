import hashlib
import re
from functools import lru_cache
from pathlib import Path

from django.db import connection
from django.db.migrations.executor import MigrationExecutor
from django.http import JsonResponse


def readiness_payload(nonce: str, source: str, db=connection):
    if not re.fullmatch(r"[0-9a-f]{32}", nonce) or not re.fullmatch(r"[0-9a-f]{40}", source):
        return None
    if db.vendor != "postgresql":
        return None
    with db.cursor() as cursor:
        cursor.execute("SELECT 1")
        if cursor.fetchone() != (1,):
            return None
    executor = MigrationExecutor(db)
    executor.loader.check_consistent_history(db)
    targets = sorted(executor.loader.graph.leaf_nodes())
    if not targets or executor.migration_plan(targets):
        return None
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

    try:
        source = Path("/app/.readerpod-source-revision").read_text().strip()
        payload = readiness_payload(request.GET.get("nonce", ""), source)
    except Exception:
        return respond({"code": "release_pair_unavailable"}, 503)
    if payload is None:
        return respond({"code": "release_pair_unavailable"}, 503)
    artifact = mounted_artifact_id()
    if artifact:
        payload["djangoArtifact"] = artifact
    return respond(payload, 200)
