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
#   3. Unsigned build only (no measurement, never use as release evidence):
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
from decimal import Decimal, InvalidOperation

try:
    rate, min_rate = map(Decimal, sys.argv[1:])
except InvalidOperation:
    print("ERROR: expected a numeric crash-free rate and threshold.", file=sys.stderr)
    sys.exit(2)

if not all(n.is_finite() and 0 <= n <= 100 for n in (rate, min_rate)):
    print("ERROR: both rates must be finite percentages in [0, 100].", file=sys.stderr)
    sys.exit(2)

if rate >= min_rate:
    print(f"PASS: Crash-Free Session Rate {rate}% >= {min_rate}% SLO threshold.")
    sys.exit(0)
else:
    print(f"FAIL: Crash-Free Session Rate {rate}% < {min_rate}% SLO threshold. HALT phased release!", file=sys.stderr)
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
if not sys.argv[1].isdecimal() or int(sys.argv[1]) < 1:
    print("ERROR: lookback must be a positive number of hours.", file=sys.stderr)
    sys.exit(2)
hours = int(sys.argv[1])
# MetricKitDiagnosticsMonitor sends one event per diagnostic. sample_count
# describes the entire batch on each row. Summing it would multiply crashes.
# The simulator may use the same bundle ID as a production iPhone. Count
# launches only with an explicit device flag. Keep possible crashes without
# that evidence separate so missing metadata can never improve the result.
app = "coalesce(properties.$app_namespace, '')"
sim = "coalesce(toString(properties.$is_emulator), '')"
device = f"({app} = 'app.readerpod.ios' AND {sim} = 'false')"
crash = (
    "((event = 'ios_metrickit_diagnostic' AND properties.diagnostic_kind = 'crash') "
    "OR event = 'metrickit_crash_diagnostic' OR event = '$exception')"
)
hogql = (
    "SELECT "
    f"countIf((event = '$session_start' OR event = 'Application Opened') AND {device}) AS sessions, "
    f"countIf({crash} AND {device}) AS crashes, "
    f"countIf({crash} AND NOT {device}) AS unclassified_crashes "
    f"FROM events WHERE timestamp >= now() - INTERVAL {hours} HOUR AND timestamp < now() "
    f"AND {app} IN ('', 'app.readerpod.ios') AND {sim} != 'true'"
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
from decimal import Decimal

try:
    payload = json.loads(sys.argv[1])
    if payload.get("error"):
        raise ValueError
    (row,) = payload["results"]
    sessions, crashes, unclassified_crashes = row
    if any(type(value) is not int or value < 0 for value in row):
        raise ValueError
except (AttributeError, KeyError, TypeError, ValueError):
    print("ERROR: expected valid session and crash counts from PostHog.", file=sys.stderr)
    sys.exit(2)
if unclassified_crashes:
    print("NOT_MEASURED: a crash report lacks a verified app or device flag.", file=sys.stderr)
    sys.exit(2)
if sessions == 0:
    print("NOT_MEASURED: no verified ReaderPod device starts in this window.", file=sys.stderr)
    sys.exit(2)
# The aggregate is an estimate. Reports may arrive later than the app opens.
# Keep full precision for the comparison, including values just below the floor.
print(f"Estimated from {sessions} ReaderPod device starts and {crashes} crash reports.", file=sys.stderr)
print(Decimal(100 * max(0, sessions - crashes)) / sessions)
PY
)
  evaluate_rate "$COMPUTED_RATE" "$MIN_CRASH_FREE_RATE"
  exit $?
fi

if [[ "$ALLOW_UNCONFIGURED" -eq 1 ]]; then
  echo "NOT_MEASURED: PostHog is unconfigured. Unsigned build checks only. Release stability is unverified."
  exit 0
fi

echo "ERROR: Provide --crash-free-rate <pct> or set POSTHOG_PROJECT_ID + POSTHOG_PERSONAL_API_KEY (or pass --allow-unconfigured for preflight)." >&2
exit 1
