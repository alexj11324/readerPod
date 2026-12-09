#!/usr/bin/env bash
set -euo pipefail

# Zero-Cost ($0.00, 0 PlanetScale Branches) Local Migration Rehearsal Harness
#
# Rehearses Django migrations against an exact local copy of the production
# PlanetScale Postgres schema WITHOUT creating any billed PlanetScale branch:
#   1. Read-only dump of schema DDL ONLY (`pscale branch schema`) — zero user data.
#   2. Read-only dump of applied `django_migrations` metadata (`pscale sql --role reader`).
#   3. Boots an ephemeral local Docker `pgvector/pgvector:pg16` container with
#      `trap 'cleanup' EXIT INT TERM` (runs `docker rm -f` on exit).
#   4. Loads schema + `django_migrations` into local Postgres, then runs:
#        - `python manage.py check`
#        - `python manage.py makemigrations --check --dry-run`
#        - `python manage.py migrate --noinput`
#        - `python manage.py ensure_db_migrations --check` (when present) + `manage.py migrate --check`
#   5. Auto-destroys the Docker container and temporary files on exit.
#
# Usage:
#   bash scripts/rehearse-migrations-local-pg.sh
#   bash scripts/rehearse-migrations-local-pg.sh --org alexjiang20232024 --db readerpod --branch main
#   bash scripts/rehearse-migrations-local-pg.sh --dump-only /tmp/rehearsal.sql

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BACKEND_DIR="${REPO_ROOT}/backend"

ORG="${PSCALE_ORG:-alexjiang20232024}"
DB="${PSCALE_DB:-readerpod}"
BRANCH="${PSCALE_BRANCH:-main}"
PG_IMAGE="${PG_DOCKER_IMAGE:-pgvector/pgvector:pg16}"
DUMP_ONLY_PATH=""

usage() {
  cat <<'EOF'
Usage: rehearse-migrations-local-pg.sh [options]

Zero-cost ($0.00, 0 PlanetScale branches) local Django migration rehearsal against
production schema DDL + django_migrations metadata in ephemeral Docker Postgres 16.

Options:
  --org <org>           PlanetScale org (default: $PSCALE_ORG or alexjiang20232024)
  --db <db>             PlanetScale database (default: $PSCALE_DB or readerpod)
  --branch <branch>     PlanetScale source branch to inspect read-only (default: main)
  --image <image>       Local Docker Postgres image (default: pgvector/pgvector:pg16)
  --dump-only <file>    Write normalized schema+migrations SQL to <file> and exit (skip Docker)
  -h, --help            Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --org)
      ORG="${2:?--org requires a value}"
      shift 2
      ;;
    --db)
      DB="${2:?--db requires a value}"
      shift 2
      ;;
    --branch)
      BRANCH="${2:?--branch requires a value}"
      shift 2
      ;;
    --image)
      PG_IMAGE="${2:?--image requires a value}"
      shift 2
      ;;
    --dump-only)
      DUMP_ONLY_PATH="${2:?--dump-only requires an output path}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

for cmd in pscale python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required CLI tool '$cmd' is not installed or not on PATH." >&2
    exit 1
  fi
done

if [ -z "$DUMP_ONLY_PATH" ] && ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: 'docker' is required for ephemeral local Postgres rehearsal (or pass --dump-only <file>)." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/readerpod-pg-rehearsal.XXXXXX")"
CONTAINER_NAME="readerpod-pg-rehearsal-$$-$(date +%s)"
CONTAINER_STARTED="false"

cleanup() {
  if [ "$CONTAINER_STARTED" = "true" ]; then
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

SCHEMA_JSON="$WORK_DIR/schema.json"
MIGRATIONS_JSON="$WORK_DIR/django_migrations.json"
SEED_SQL="$WORK_DIR/rehearsal_seed.sql"

echo "[1/5] Dumping read-only schema DDL from PlanetScale (${ORG}/${DB}/${BRANCH}) — 0 branches created, 0 user data..."
pscale branch schema "$DB" "$BRANCH" --org "$ORG" --format json >"$SCHEMA_JSON"

echo "[2/5] Dumping read-only django_migrations metadata via pscale sql (--role reader)..."
pscale sql "$DB" "$BRANCH" \
  --org "$ORG" \
  --role reader \
  --format json \
  --query "SELECT id, app, name, applied FROM django_migrations ORDER BY id" \
  >"$MIGRATIONS_JSON"

echo "[3/5] Normalizing Postgres DDL (two-pass FK ordering + DEFERRABLE dedup + sequence sync)..."
python3 - "$SCHEMA_JSON" "$MIGRATIONS_JSON" "$SEED_SQL" <<'PY'
import json
import re
import sys

schema_path, mig_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]

with open(schema_path, "r", encoding="utf-8") as fh:
    tables = json.load(fh)

with open(mig_path, "r", encoding="utf-8") as fh:
    mig_payload = json.load(fh)

if not isinstance(tables, list) or not tables:
    sys.stderr.write("ERROR: PlanetScale schema dump returned zero tables.\n")
    sys.exit(1)

if not isinstance(mig_payload, dict) or mig_payload.get("status") != "ok":
    sys.stderr.write(f"ERROR: Unexpected pscale sql response: {mig_payload}\n")
    sys.exit(1)

mig_rows = mig_payload.get("rows") or []


def normalize_deferrable(stmt: str) -> str:
    # PlanetScale's Postgres schema renderer can emit duplicated DEFERRABLE clauses.
    stmt = re.sub(
        r"(DEFERRABLE INITIALLY DEFERRED)(?:\s+\1)+",
        r"\1",
        stmt,
    )
    stmt = re.sub(
        r"(DEFERRABLE INITIALLY IMMEDIATE)(?:\s+\1)+",
        r"\1",
        stmt,
    )
    stmt = re.sub(
        r"(NOT DEFERRABLE)(?:\s+\1)+",
        r"\1",
        stmt,
    )
    return stmt


def sql_quote(val: str) -> str:
    return "'" + val.replace("'", "''") + "'"


create_pass = []
fk_pass = []
needs_vector = False

for table in tables:
    raw = str(table.get("raw", ""))
    if re.search(r"\bvector\s*\(", raw, re.IGNORECASE):
        needs_vector = True

    table_match = re.search(r"CREATE\s+TABLE\s+([^\s(]+)\s*\(", raw)
    qualified_table = table_match.group(1) if table_match else f"public.{table.get('name', '')}"

    in_create_table = False
    table_body_lines = []
    post_table_lines = []

    for line in raw.splitlines():
        if not in_create_table:
            if line.startswith("CREATE TABLE "):
                in_create_table = True
                table_body_lines = [line]
            elif line.strip():
                post_table_lines.append(normalize_deferrable(line))
        else:
            if line.strip() == ");":
                in_create_table = False
                # Strip trailing comma from the last remaining body line inside CREATE TABLE (...)
                if len(table_body_lines) > 1:
                    table_body_lines[-1] = re.sub(r",\s*$", "", table_body_lines[-1])
                table_body_lines.append(");")
            elif re.match(r"^\s+CONSTRAINT\s+\S+\s+FOREIGN\s+KEY\b", line):
                fk_clause = re.sub(r",\s*$", "", line.strip())
                fk_clause = normalize_deferrable(fk_clause)
                fk_pass.append(f"ALTER TABLE {qualified_table} ADD {fk_clause};")
            else:
                table_body_lines.append(normalize_deferrable(line))

    create_pass.append(f"-- Table: {qualified_table}")
    create_pass.extend(table_body_lines)
    create_pass.extend(post_table_lines)
    create_pass.append("")

with open(out_path, "w", encoding="utf-8") as out:
    out.write("-- ReaderPod Local Ephemeral Postgres 16 Migration Rehearsal Seed\n")
    out.write("-- Source: read-only PlanetScale schema DDL + django_migrations metadata (0 user data)\n")
    out.write("SET client_min_messages = warning;\n")
    out.write("BEGIN;\n\n")
    if needs_vector:
        out.write("CREATE EXTENSION IF NOT EXISTS vector;\n\n")
    out.write("-- Pass 1: Tables and Indexes\n")
    out.write("\n".join(create_pass))
    out.write("\n-- Pass 2: Foreign Key Constraints\n")
    out.write("\n".join(fk_pass))
    out.write("\n\n-- Pass 3: Applied django_migrations Rows\n")
    for row in mig_rows:
        rid = int(row["id"])
        app = sql_quote(str(row["app"]))
        name = sql_quote(str(row["name"]))
        applied = sql_quote(str(row["applied"]))
        out.write(
            f"INSERT INTO public.django_migrations (id, app, name, applied) "
            f"VALUES ({rid}, {app}, {name}, {applied});\n"
        )
    out.write(
        "SELECT setval("
        "pg_get_serial_sequence('public.django_migrations', 'id'), "
        "COALESCE((SELECT MAX(id) FROM public.django_migrations), 1), "
        "true);\n"
    )
    out.write("\nCOMMIT;\n")

print(
    f"Prepared rehearsal SQL: {len(tables)} tables, {len(fk_pass)} FK constraints, "
    f"{len(mig_rows)} applied django_migrations rows."
)
PY

if [ -n "$DUMP_ONLY_PATH" ]; then
  mkdir -p "$(dirname "$DUMP_ONLY_PATH")"
  cp "$SEED_SQL" "$DUMP_ONLY_PATH"
  echo "PASS (--dump-only): Wrote normalized rehearsal SQL to $DUMP_ONLY_PATH (0 PlanetScale branches created)."
  exit 0
fi

echo "[4/5] Booting ephemeral local Docker Postgres (${PG_IMAGE}, container: ${CONTAINER_NAME})..."
EPHEMERAL_PG_PASS="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
docker run -d \
  --name "$CONTAINER_NAME" \
  -e POSTGRES_USER=postgres \
  -e "POSTGRES_PASSWORD=${EPHEMERAL_PG_PASS}" \
  -e POSTGRES_DB=readerpod_rehearsal \
  -p 127.0.0.1::5432 \
  "$PG_IMAGE" >/dev/null
CONTAINER_STARTED="true"

READY="false"
for _ in $(seq 1 30); do
  if docker exec "$CONTAINER_NAME" pg_isready -U postgres -d readerpod_rehearsal >/dev/null 2>&1; then
    READY="true"
    break
  fi
  sleep 1
done

if [ "$READY" != "true" ]; then
  echo "ERROR: Ephemeral Postgres container '${CONTAINER_NAME}' did not become ready within 30s." >&2
  docker logs "$CONTAINER_NAME" >&2 || true
  exit 1
fi

HOST_PORT="$(docker port "$CONTAINER_NAME" 5432/tcp | head -n 1 | awk -F: '{print $NF}')"
if [ -z "$HOST_PORT" ]; then
  echo "ERROR: Could not determine ephemeral host port for container '${CONTAINER_NAME}'." >&2
  exit 1
fi

echo "Loading production schema DDL + django_migrations into ephemeral Postgres (127.0.0.1:${HOST_PORT})..."
docker exec -i "$CONTAINER_NAME" \
  psql -v ON_ERROR_STOP=1 -U postgres -d readerpod_rehearsal <"$SEED_SQL" >/dev/null

# Ephemeral settings wrapper matching backend-ci.yml (disables SSL for localhost Docker Postgres)
cat <<'PY' >"$WORK_DIR/rehearsal_settings.py"
from readerpod.settings import *  # noqa: F401, F403

DATABASES["default"].setdefault("OPTIONS", {})["sslmode"] = "disable"
PY

PYTHON_CMD=()
if [ -n "${PYTHON_BIN:-}" ]; then
  PYTHON_CMD=("$PYTHON_BIN")
elif [ -x "${BACKEND_DIR}/.venv/bin/python" ]; then
  PYTHON_CMD=("${BACKEND_DIR}/.venv/bin/python")
elif command -v uv >/dev/null 2>&1 && [ -f "${BACKEND_DIR}/pyproject.toml" ]; then
  PYTHON_CMD=(uv run --project "$BACKEND_DIR" python)
else
  PYTHON_CMD=(python3)
fi

echo "[5/5] Rehearsing Django migrations against local Postgres 16 (using: ${PYTHON_CMD[*]})..."
(
  cd "$BACKEND_DIR"
  export DATABASE_URL="postgres://postgres:${EPHEMERAL_PG_PASS}@127.0.0.1:${HOST_PORT}/readerpod_rehearsal"
  export DJANGO_SETTINGS_MODULE="rehearsal_settings"
  export DJANGO_SECRET_KEY="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
  export PYTHONPATH="${WORK_DIR}:${BACKEND_DIR}"

  "${PYTHON_CMD[@]}" manage.py check
  "${PYTHON_CMD[@]}" manage.py makemigrations --check --dry-run
  "${PYTHON_CMD[@]}" manage.py migrate --noinput

  if [ -f "${BACKEND_DIR}/apps/library/management/commands/ensure_db_migrations.py" ]; then
    "${PYTHON_CMD[@]}" manage.py ensure_db_migrations --check
  fi
  "${PYTHON_CMD[@]}" manage.py migrate --check
)

echo "PASS: Local Postgres 16 migration rehearsal succeeded (\$0.00 cost, 0 PlanetScale branches created; Docker container auto-destroyed on exit)."
