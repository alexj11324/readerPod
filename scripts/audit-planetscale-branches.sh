#!/usr/bin/env bash
set -euo pipefail

# Read-Only PlanetScale Branch Leak Audit (FinOps Guard)
#
# PlanetScale for Postgres bills EVERY branch as its own dedicated compute cluster
# (prorated to the millisecond). This script is 100% read-only: it queries only
# `pscale database list` and `pscale branch list`, prints an inventory table of all
# databases & branches, and exits non-zero (1) if any database exceeds
# MAX_ALLOWED_BRANCHES (default: 1, i.e., production `main` only).
#
# Usage:
#   bash scripts/audit-planetscale-branches.sh
#   PSCALE_ORG=alexjiang20232024 MAX_ALLOWED_BRANCHES=1 bash scripts/audit-planetscale-branches.sh
#   bash scripts/audit-planetscale-branches.sh --org alexjiang20232024 --max-branches 1

ORG="${PSCALE_ORG:-alexjiang20232024}"
MAX_ALLOWED_BRANCHES="${MAX_ALLOWED_BRANCHES:-1}"

usage() {
  cat <<'EOF'
Usage: audit-planetscale-branches.sh [--org <org>] [--max-branches <n>]

100% read-only FinOps guard that audits all PlanetScale databases and branches
in the target organization and exits 1 if any database exceeds MAX_ALLOWED_BRANCHES.

Options:
  --org <org>           PlanetScale organization (default: $PSCALE_ORG or alexjiang20232024)
  --max-branches <n>    Maximum allowed branches per database (default: $MAX_ALLOWED_BRANCHES or 1)
  -h, --help            Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --org)
      if [ "$#" -lt 2 ]; then
        echo "ERROR: --org requires a value." >&2
        exit 2
      fi
      ORG="$2"
      shift 2
      ;;
    --max-branches)
      if [ "$#" -lt 2 ]; then
        echo "ERROR: --max-branches requires a non-negative integer." >&2
        exit 2
      fi
      MAX_ALLOWED_BRANCHES="$2"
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

if ! [[ "$MAX_ALLOWED_BRANCHES" =~ ^[0-9]+$ ]]; then
  echo "ERROR: MAX_ALLOWED_BRANCHES must be a non-negative integer (got: '$MAX_ALLOWED_BRANCHES')." >&2
  exit 2
fi

for cmd in pscale python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required CLI tool '$cmd' is not installed or not on PATH." >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pscale-branch-audit.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

DB_JSON="$TMP_DIR/databases.json"
if ! pscale database list --org "$ORG" --format json >"$DB_JSON"; then
  echo "ERROR: Failed to list PlanetScale databases for org '$ORG'. Ensure 'pscale auth login' or service token credentials are valid." >&2
  exit 1
fi

DB_NAMES=()
while IFS= read -r db_name; do
  [ -n "$db_name" ] && DB_NAMES+=("$db_name")
done < <(
  python3 - "$DB_JSON" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)

if not isinstance(data, list):
    sys.stderr.write("ERROR: Unexpected JSON payload from `pscale database list` (expected array).\n")
    sys.exit(1)

for db in sorted(data, key=lambda item: str(item.get("name", ""))):
    name = str(db.get("name", "")).strip()
    if name:
        print(name)
PY
)

BRANCH_DIR="$TMP_DIR/branches"
mkdir -p "$BRANCH_DIR"

if [ "${#DB_NAMES[@]}" -gt 0 ]; then
  for db_name in "${DB_NAMES[@]}"; do
    if ! pscale branch list "$db_name" --org "$ORG" --format json >"$BRANCH_DIR/${db_name}.json"; then
      echo "ERROR: Failed to list PlanetScale branches for database '$db_name' (org '$ORG')." >&2
      exit 1
    fi
  done
fi

python3 - "$ORG" "$MAX_ALLOWED_BRANCHES" "$DB_JSON" "$BRANCH_DIR" <<'PY'
import json
import os
import sys

org = sys.argv[1]
max_allowed = int(sys.argv[2])
db_json_path = sys.argv[3]
branch_dir = sys.argv[4]

with open(db_json_path, "r", encoding="utf-8") as fh:
    databases = json.load(fh)

databases = sorted(databases, key=lambda item: str(item.get("name", "")))

headers = ["DATABASE", "BRANCH", "CLUSTER_SKU", "PRODUCTION", "CREATED_AT"]
rows = []
violations = []
warnings = []
db_summaries = []
total_branches = 0

for db in databases:
    db_name = str(db.get("name", ""))
    allow_data_branching = bool(db.get("allow_data_branching", False))
    if allow_data_branching:
        warnings.append(
            f"Database '{db_name}' has allow_data_branching=true (expected false to prevent accidental billed data-clone branches)."
        )

    bpath = os.path.join(branch_dir, f"{db_name}.json")
    with open(bpath, "r", encoding="utf-8") as bfh:
        branches = json.load(bfh)

    if not isinstance(branches, list):
        sys.stderr.write(f"ERROR: Unexpected JSON payload from `pscale branch list {db_name}`.\n")
        sys.exit(1)

    branches = sorted(
        branches,
        key=lambda item: (not bool(item.get("production", False)), str(item.get("name", ""))),
    )
    total_branches += len(branches)
    db_summaries.append(
        f"{db_name}: {len(branches)}/{max_allowed} branch(es) [allow_data_branching={str(allow_data_branching).lower()}]"
    )

    for br in branches:
        b_name = str(br.get("name", ""))
        sku = str(br.get("cluster_display_name") or br.get("cluster_name") or "unknown")
        prod = "true" if bool(br.get("production", False)) else "false"
        created_at = str(br.get("created_at", ""))
        rows.append([db_name, b_name, sku, prod, created_at])

    if len(branches) > max_allowed:
        extra = [
            f"{br.get('name')} ({br.get('cluster_display_name') or br.get('cluster_name') or 'unknown'}, prod={str(bool(br.get('production', False))).lower()})"
            for br in branches
        ]
        violations.append((db_name, len(branches), extra))

print(f"PlanetScale Branch Audit (org: {org}, max_allowed_branches: {max_allowed})")
if rows:
    widths = [len(h) for h in headers]
    for r in rows:
        for i, val in enumerate(r):
            widths[i] = max(widths[i], len(val))
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    print(fmt.format(*headers))
    print(fmt.format(*["-" * w for w in widths]))
    for r in rows:
        print(fmt.format(*r))
else:
    print("(no databases or branches found)")

summary_suffix = "; ".join(db_summaries) if db_summaries else "none"
print(f"Summary: {len(databases)} database(s), {total_branches} total branch(es) — {summary_suffix}")

for warn_msg in warnings:
    print(f"WARN: {warn_msg}", file=sys.stderr)

if violations:
    print(
        f"FAIL: PlanetScale branch-leak threshold exceeded (MAX_ALLOWED_BRANCHES={max_allowed})!",
        file=sys.stderr,
    )
    for db_name, count, branch_list in violations:
        print(
            f"  - Database '{db_name}' has {count} branch(es) (> {max_allowed}): {', '.join(branch_list)}",
            file=sys.stderr,
        )
    print(
        "  Each PlanetScale for Postgres branch bills as its own dedicated compute cluster.",
        file=sys.stderr,
    )
    print(
        f"  Inspect and remove leaked branches manually after verification: pscale branch delete <db> <branch> --org {org}",
        file=sys.stderr,
    )
    sys.exit(1)

print(
    f"PASS: Zero leaked PlanetScale branches detected ({len(databases)} DB(s), {total_branches} branch(es), all <= {max_allowed})."
)
PY
