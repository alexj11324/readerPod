#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Django Cloudflare Container Entrypoint
# - Defaults DJANGO_AUTO_MIGRATE=false to obey PlanetScale Change Gate / dedicated release migration jobs.
# - When DJANGO_AUTO_MIGRATE=true, acquires a PostgreSQL advisory lock and applies pending migrations once.
# - Otherwise runs a fast, non-blocking schema & R2 readiness check at boot and emits loud structured warnings
#   on drift so container logs and GET /v1/health/deep immediately surface misconfigurations.

PYTHON_BIN="/app/.venv/bin/python"
GUNICORN_BIN="/app/.venv/bin/gunicorn"

if [ "${DJANGO_AUTO_MIGRATE:-false}" = "true" ]; then
  echo "[entrypoint] DJANGO_AUTO_MIGRATE=true: running advisory-locked migrations..." >&2
  "${PYTHON_BIN}" /app/manage.py ensure_db_migrations --apply
else
  "${PYTHON_BIN}" - <<'PY' || true
import os
import sys
import django

os.environ.setdefault("DJANGO_SETTINGS_MODULE", "readerpod.settings")
django.setup()

from django.db import connection
from apps.library.management.commands.ensure_db_migrations import list_pending_migrations
from apps.library.storage import content_store

vendor = str(getattr(connection, "vendor", "unknown"))
try:
    pending = list_pending_migrations()
    if pending:
        print(
            f"ERROR [SCHEMA_DRIFT] {len(pending)} unapplied Django migration(s) on {vendor}: "
            + ", ".join(pending),
            file=sys.stderr,
        )
except Exception as exc:
    print(f"ERROR [DB_BOOT_CHECK] Failed to check migration parity: {type(exc).__name__}", file=sys.stderr)

if vendor != "sqlite" and not content_store.is_r2_enabled:
    print(
        f"ERROR [R2_UNCONFIGURED] PostgreSQL active without Cloudflare R2 S3 credentials "
        f"(storage_backend={content_store.backend_mode}). Set CLOUDFLARE_R2_ENDPOINT, "
        f"CLOUDFLARE_R2_ACCESS_KEY_ID, and CLOUDFLARE_R2_SECRET_ACCESS_KEY.",
        file=sys.stderr,
    )
PY
fi

exec "${GUNICORN_BIN}" readerpod.wsgi:application \
  --bind 0.0.0.0:8000 \
  --workers "${GUNICORN_WORKERS:-2}" \
  --threads "${GUNICORN_THREADS:-4}" \
  --timeout "${GUNICORN_TIMEOUT:-60}"
