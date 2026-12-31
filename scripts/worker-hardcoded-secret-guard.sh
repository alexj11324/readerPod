#!/usr/bin/env bash
set -euo pipefail
root="${1:-infra}"
# Scan deployment assets and first-party code; only package-manager dependency directories are excluded. Never echo a matching value.
pattern='(sk_live_|sk_test_|pk_live_|AIza[0-9A-Za-z_-]{35}|AKIA[A-Z0-9]{16})'
set +e
matches=$(grep -rlE --exclude-dir=node_modules -- "$pattern" "$root")
rc=$?
set -e
case "$rc" in
  0) printf 'ERROR: Hardcoded secret pattern in %s file(s)\n' "$(printf '%s\n' "$matches" | wc -l | tr -d ' ')"; exit 1 ;;
  1) echo 'PASS: no hardcoded secret patterns in first-party Worker sources or deployment assets' ;;
  *) echo 'ERROR: Worker source scan failed'; exit "$rc" ;;
esac
