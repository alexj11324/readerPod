#!/usr/bin/env bash
set -euo pipefail

# ReaderPod L4: Automated iOS Pre-Install & Live Device Launch Smoke Gate
# 100% non-interactive release gate that verifies static quality, architecture rules,
# L1 extraction regression gate (when present), physical device build, install,
# live launch stability (6s soak), and zero new ReaderPod crash logs.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"
XCODEPROJ="$IOS_DIR/ReaderPod.xcodeproj"
SCHEME="${IOS_SCHEME:-ReaderPodApp}"
BUNDLE_ID="${IOS_BUNDLE_ID:-app.readerpod.ios}"
PROCESS_NAME="${IOS_PROCESS_NAME:-ReaderPod}"
IOS_DEST_ID="${IOS_DEST_ID:-00008160-000A015C0CA0000A}"
IOS_DEVICE_UUID="${IOS_DEVICE_UUID:-EADFEBB4-2EBE-541E-B301-CE33C5481CAF}"
DERIVED_DATA_PATH="${IOS_DERIVED_DATA_PATH:-$IOS_DIR/.derivedData}"
SMOKE_WAIT_SECONDS="${IOS_SMOKE_WAIT_SECONDS:-6}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

step_banner() {
  echo ""
  echo "============================================================================"
  echo "[L4 Smoke Gate] $1"
  echo "============================================================================"
}

count_readerpod_crash_logs() {
  local json_out="$TMP_DIR/crash-logs-$$.json"
  rm -f "$json_out"
  if xcrun devicectl device info files \
    --device "$IOS_DEVICE_UUID" \
    --domain-type systemCrashLogs \
    --json-output "$json_out" >/dev/null 2>&1 && [[ -s "$json_out" ]] && command -v jq >/dev/null 2>&1; then
    jq '[.. | objects | .name? // .relativePath? // empty | select(type == "string" and test("ReaderPod-.*\\.ips$"))] | unique | length' "$json_out"
    return 0
  fi

  local raw_out
  raw_out="$(xcrun devicectl device info files --device "$IOS_DEVICE_UUID" --domain-type systemCrashLogs 2>/dev/null || true)"
  printf '%s\n' "$raw_out" | grep -oE 'ReaderPod-[^[:space:]]+\.ips' | sort -u | wc -l | tr -d ' '
}

is_process_running() {
  local json_out="$TMP_DIR/processes-$$.json"
  rm -f "$json_out"
  if xcrun devicectl device info processes \
    --device "$IOS_DEVICE_UUID" \
    --json-output "$json_out" >/dev/null 2>&1 && [[ -s "$json_out" ]] && command -v jq >/dev/null 2>&1; then
    local match_count
    match_count="$(jq --arg proc "$PROCESS_NAME" --arg bid "$BUNDLE_ID" '
      [.. | objects | select(
        ((.executable? // "") | tostring | contains($proc)) or
        ((.name? // "") | tostring == $proc) or
        ((.bundleIdentifier? // "") | tostring == $bid)
      )] | length
    ' "$json_out")"
    [[ "$match_count" -gt 0 ]]
    return $?
  fi

  xcrun devicectl device info processes --device "$IOS_DEVICE_UUID" --search "$PROCESS_NAME" 2>/dev/null \
    | grep -qE "${PROCESS_NAME}\.app|/${PROCESS_NAME}[[:space:]]|${BUNDLE_ID}"
}

# ---------------------------------------------------------------------------
# Step 1: SwiftLint strict
# ---------------------------------------------------------------------------
step_banner "Step 1/6: swiftlint lint --strict"
if ! command -v swiftlint >/dev/null 2>&1; then
  echo "ERROR: swiftlint is not installed or not on PATH." >&2
  exit 1
fi
(cd "$ROOT_DIR" && swiftlint lint --strict)
echo "PASS: swiftlint lint --strict"

# ---------------------------------------------------------------------------
# Step 2: iOS Architecture Guard (all 36 rules)
# ---------------------------------------------------------------------------
step_banner "Step 2/6: scripts/ios-architecture-guard.sh"
bash "$ROOT_DIR/scripts/ios-architecture-guard.sh"
echo "PASS: ios-architecture-guard.sh"

# ---------------------------------------------------------------------------
# Step 3: L1 Extraction Regression Gate (if present)
# ---------------------------------------------------------------------------
step_banner "Step 3/6: L1 Extraction Regression Gate (optional if absent)"
if [[ -f "$ROOT_DIR/scripts/extraction-regression-gate.sh" ]]; then
  bash "$ROOT_DIR/scripts/extraction-regression-gate.sh"
  echo "PASS: extraction-regression-gate.sh"
else
  echo "SKIP: scripts/extraction-regression-gate.sh not present"
fi

# ---------------------------------------------------------------------------
# Step 4: Build ReaderPodApp for physical iPhone
# ---------------------------------------------------------------------------
step_banner "Step 4/6: xcodebuild ${SCHEME} for physical iPhone (id=${IOS_DEST_ID})"
xcodebuild \
  -project "$XCODEPROJ" \
  -scheme "$SCHEME" \
  -configuration Debug \
  -destination "platform=iOS,id=${IOS_DEST_ID}" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="${IOS_DEVELOPMENT_TEAM:-72UN4PF4BL}" \
  CODE_SIGN_IDENTITY="${IOS_CODE_SIGN_IDENTITY:-Apple Development}" \
  CODE_SIGNING_ALLOWED=YES \
  build

APP_BUNDLE="$DERIVED_DATA_PATH/Build/Products/Debug-iphoneos/${PROCESS_NAME}.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: Built app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi
echo "PASS: Built $APP_BUNDLE"

# ---------------------------------------------------------------------------
# Step 5: Record pre-launch ReaderPod-*.ips crash log count
# ---------------------------------------------------------------------------
step_banner "Step 5/6: Recording baseline ReaderPod-*.ips crash log count on device ${IOS_DEVICE_UUID}"
CRASH_COUNT_BEFORE="$(count_readerpod_crash_logs)"
echo "Baseline ReaderPod-*.ips crash logs: ${CRASH_COUNT_BEFORE}"

# ---------------------------------------------------------------------------
# Step 6: Install, launch with --terminate-existing, soak 6s, verify alive & 0 new crashes
# ---------------------------------------------------------------------------
step_banner "Step 6/6: Install, launch (${BUNDLE_ID}), soak ${SMOKE_WAIT_SECONDS}s, verify live process & 0 new crashes"
xcrun devicectl device install app \
  --device "$IOS_DEVICE_UUID" \
  "$APP_BUNDLE"

xcrun devicectl device process launch \
  --device "$IOS_DEVICE_UUID" \
  --terminate-existing \
  "$BUNDLE_ID"

echo "Waiting ${SMOKE_WAIT_SECONDS}s to confirm launch stability..."
sleep "$SMOKE_WAIT_SECONDS"

if ! is_process_running; then
  echo "FAIL: Process '${PROCESS_NAME}' (${BUNDLE_ID}) is NOT running after ${SMOKE_WAIT_SECONDS}s!" >&2
  exit 1
fi
echo "PASS: Process '${PROCESS_NAME}' is still running after ${SMOKE_WAIT_SECONDS}s."

CRASH_COUNT_AFTER="$(count_readerpod_crash_logs)"
echo "Post-launch ReaderPod-*.ips crash logs: ${CRASH_COUNT_AFTER} (baseline: ${CRASH_COUNT_BEFORE})"

if [[ "$CRASH_COUNT_AFTER" -gt "$CRASH_COUNT_BEFORE" ]]; then
  NEW_CRASHES=$((CRASH_COUNT_AFTER - CRASH_COUNT_BEFORE))
  echo "FAIL: Detected ${NEW_CRASHES} new ReaderPod-*.ips crash log(s) on device ${IOS_DEVICE_UUID}!" >&2
  exit 1
fi

echo ""
echo "============================================================================"
echo "ALL L4 iOS DEVICE SMOKE GATE CHECKS PASSED (0 new crashes, app alive)"
echo "============================================================================"
exit 0
