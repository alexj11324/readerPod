#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Django Cloudflare Container Entrypoint
# - Defaults DJANGO_AUTO_MIGRATE=false to obey PlanetScale Change Gate / dedicated release migration jobs.
# - When DJANGO_AUTO_MIGRATE=true, acquires a PostgreSQL advisory lock and applies pending migrations once.
# - Otherwise execs Gunicorn immediately without a pre-boot django.setup() subprocess to minimize cold-start
#   latency on constrained container vCPU; schema & R2 parity are verified via GET /v1/health/deep.

PYTHON_BIN="/app/.venv/bin/python"
GUNICORN_BIN="/app/.venv/bin/gunicorn"

if [ "${DJANGO_AUTO_MIGRATE:-false}" = "true" ]; then
  echo "[entrypoint] DJANGO_AUTO_MIGRATE=true: running advisory-locked migrations..." >&2
  "${PYTHON_BIN}" /app/manage.py ensure_db_migrations --apply
fi

exec "${GUNICORN_BIN}" readerpod.wsgi:application \
  --bind 0.0.0.0:8000 \
  --workers "${GUNICORN_WORKERS:-2}" \
  --threads "${GUNICORN_THREADS:-4}" \
  --timeout "${GUNICORN_TIMEOUT:-60}"
