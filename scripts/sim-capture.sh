#!/usr/bin/env bash
# Non-destructive iOS Simulator screen switcher & screenshot helper.
# Navigates the RUNNING ReaderPod.app in-process via Darwin notification + sandbox tmp file
# (ZERO app restarts, ZERO `simctl terminate`, ZERO iOS URL-scheme confirmation alerts).
#
# Usage:
#   scripts/sim-capture.sh <UDID_OR_BOOTED> <OUTPUT_DIR> <screen1> [screen2 ...]

set -euo pipefail

if [[ $# -lt 3 ]]; then
  echo "Usage: $0 <UDID_OR_BOOTED> <OUTPUT_DIR> <screen1> [screen2 ...]" >&2
  exit 1
fi

UDID="$1"
OUT_DIR="$2"
shift 2

BUNDLE_ID="app.readerpod.ios"
mkdir -p "$OUT_DIR"

# Launch ONCE only if not already running (never terminate between screens).
xcrun simctl launch "$UDID" "$BUNDLE_ID" >/dev/null
sleep 1.0

DATA_CONTAINER="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
ROUTE_FILE="${DATA_CONTAINER}/tmp/debug_route.txt"
mkdir -p "${DATA_CONTAINER}/tmp"

for SCREEN in "$@"; do
  printf '%s' "$SCREEN" > "$ROUTE_FILE"
  xcrun simctl spawn "$UDID" notifyutil -p app.readerpod.debug.navigate >/dev/null
  sleep 1.1
  xcrun simctl io "$UDID" screenshot "${OUT_DIR}/${SCREEN}.png" >/dev/null
  echo "Captured ${OUT_DIR}/${SCREEN}.png"
done
