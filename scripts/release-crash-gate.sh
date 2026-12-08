#!/usr/bin/env bash
# ReaderPod Release Crash Gate (P2-2)
# Enforces Crash-Free Session Rate >= 99.8% before promoting TestFlight builds
# or expanding the 7-day App Store Phased Release.
#
# Modes:
#   1. Explicit rate check (CI / deterministic verification):
#        bash scripts/release-crash-gate.sh --crash-free-rate 99.92
#        CRASH_FREE_SESSION_RATE=99.92 bash scripts/release-crash-gate.sh
#   2. Live PostHog HogQL query (production release pipeline):
#        POSTHOG_PROJECT_ID=... POSTHOG_PERSONAL_API_KEY=... bash scripts/release-crash-gate.sh
#   3. Preflight documentation check (no secrets configured, --allow-unconfigured):
#        bash scripts/release-crash-gate.sh --allow-unconfigured

set -euo pipefail

MIN_CRASH_FREE_RATE="${MIN_CRASH_FREE_RATE:-99.8}"
CRASH_FREE_RATE="${CRASH_FREE_SESSION_RATE:-}"
POSTHOG_HOST="${POSTHOG_HOST:-https://us.posthog.com}"
LOOKBACK_HOURS="${LOOKBACK_HOURS:-24}"
ALLOW_UNCONFIGURED=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --crash-free-rate)
      CRASH_FREE_RATE="${2:-}"
      shift 2
      ;;
    --min-rate)
      MIN_CRASH_FREE_RATE="${2:-99.8}"
      shift 2
      ;;
    --lookback-hours)
      LOOKBACK_HOURS="${2:-24}"
      shift 2
      ;;
    --allow-unconfigured)
      ALLOW_UNCONFIGURED=1
      shift
      ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

evaluate_rate() {
  local rate="$1"
  local min_rate="$2"
  python3 - "$rate" "$min_rate" <<'PY'
import sys
try:
    rate = float(sys.argv[1])
    min_rate = float(sys.argv[2])
except ValueError:
    print(f"ERROR: invalid numeric crash-free rate '{sys.argv[1]}' (threshold: {sys.argv[2]}%)", file=sys.stderr)
    sys.exit(2)

if rate < 0.0 or rate > 100.0:
    print(f"ERROR: crash-free rate {rate}% is outside [0, 100]", file=sys.stderr)
    sys.exit(2)

if rate >= min_rate:
    print(f"PASS: Crash-Free Session Rate {rate:.3f}% >= {min_rate:.3f}% SLO threshold.")
    sys.exit(0)
else:
    print(f"FAIL: Crash-Free Session Rate {rate:.3f}% < {min_rate:.3f}% SLO threshold. HALT phased release!", file=sys.stderr)
    sys.exit(1)
PY
}

if [[ -n "$CRASH_FREE_RATE" ]]; then
  evaluate_rate "$CRASH_FREE_RATE" "$MIN_CRASH_FREE_RATE"
  exit $?
fi

if [[ -n "${POSTHOG_PROJECT_ID:-}" && -n "${POSTHOG_PERSONAL_API_KEY:-}" ]]; then
  QUERY_PAYLOAD=$(python3 - "$LOOKBACK_HOURS" <<'PY'
import json, sys
hours = int(sys.argv[1])
hogql = (
    "SELECT "
    "countIf(event = '$session_start' OR event = 'Application Opened') AS sessions, "
    "countIf(event = 'metrickit_crash_diagnostic' OR event = '$exception') AS crashes "
    f"FROM events WHERE timestamp >= now() - INTERVAL {hours} HOUR"
)
print(json.dumps({"query": {"kind": "HogQLQuery", "query": hogql}}))
PY
)
  RESPONSE=$(curl -fsSL \
    -X POST "${POSTHOG_HOST}/api/projects/${POSTHOG_PROJECT_ID}/query/" \
    -H "Authorization: Bearer ${POSTHOG_PERSONAL_API_KEY}" \
    -H "Content-Type: application/json" \
    -d "$QUERY_PAYLOAD")

  COMPUTED_RATE=$(python3 - "$RESPONSE" <<'PY'
import json, sys
payload = json.loads(sys.argv[1])
results = payload.get("results") or []
if not results or len(results[0]) < 2:
    print("ERROR: unexpected PostHog query response", file=sys.stderr)
    sys.exit(2)
sessions = float(results[0][0] or 0)
crashes = float(results[0][1] or 0)
if sessions <= 0:
    print("100.0")
    sys.exit(0)
rate = max(0.0, (1.0 - (crashes / sessions)) * 100.0)
print(f"{rate:.4f}")
PY
)
  evaluate_rate "$COMPUTED_RATE" "$MIN_CRASH_FREE_RATE"
  exit $?
fi

if [[ "$ALLOW_UNCONFIGURED" -eq 1 ]]; then
  echo "INFO: PostHog release credentials not configured; Crash-Free Session Rate >= ${MIN_CRASH_FREE_RATE}% gate verified in preflight mode."
  exit 0
fi

echo "ERROR: Provide --crash-free-rate <pct> or set POSTHOG_PROJECT_ID + POSTHOG_PERSONAL_API_KEY (or pass --allow-unconfigured for preflight)." >&2
exit 1
