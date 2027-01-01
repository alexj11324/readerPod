#!/usr/bin/env bash
set -euo pipefail

# Comprehensive deterministic self-test suite for scripts/ios-testflight-upload.sh.
# Uses synthetic mock .xcarchive bundles and mock asc/xcodegen/xcodebuild binaries
# in a temporary PATH — zero real network or App Store Connect API calls.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
REPO_ROOT="$(cd -P "${SCRIPT_DIR}/../.." && pwd -P)"
RUNNER="${REPO_ROOT}/scripts/ios-testflight-upload.sh"

[[ -x "$RUNNER" ]] || { echo "FAIL: ${RUNNER} is missing or not executable" >&2; exit 1; }
bash -n "$RUNNER"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT
TMP_ROOT="$(cd -P "$TMP_ROOT" && pwd -P)"

PASS_COUNT=0
pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS [%02d]: %s\n' "$PASS_COUNT" "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

CANARY_CLERK="pk_live_CANARY_SECRET_CLERK_999111"
CANARY_RC="appl_CANARY_SECRET_RC_999222"
CANARY_PH="phc_CANARY_SECRET_POSTHOG_999333"
CANARY_BAD_CLERK="pk_test_CANARY_LEAK_CLERK_888111"
CANARY_BAD_RC="test_CANARY_LEAK_RC_888222"
CANARY_BAD_PH="phc_placeholder_CANARY_LEAK_888333"

assert_no_secrets_leaked() {
  local output="$1"
  local label="$2"
  local secret=""
  for secret in \
    "$CANARY_CLERK" \
    "$CANARY_RC" \
    "$CANARY_PH" \
    "$CANARY_BAD_CLERK" \
    "$CANARY_BAD_RC" \
    "$CANARY_BAD_PH"; do
    if grep -Fq "$secret" <<< "$output"; then
      fail "${label}: leaked secret canary '${secret}' into output!"
    fi
  done
}

# Build a synthetic .xcarchive with valid defaults and optional mutation flags.
make_mock_archive() {
  local dest="$1"
  local mutation="${2:-valid}"
  local ver="${3:-1.0.1}"
  local build="${4:-11}"

  rm -rf "$dest"
  python3 - "$dest" "$mutation" "$ver" "$build" "$CANARY_CLERK" "$CANARY_RC" "$CANARY_PH" "$CANARY_BAD_CLERK" "$CANARY_BAD_RC" "$CANARY_BAD_PH" <<'PY'
import os
import plistlib
import sys

dest, mutation, ver, build, clerk, rc, ph, bad_clerk, bad_rc, bad_ph = sys.argv[1:11]

app_dir = os.path.join(dest, "Products", "Applications", "ReaderPod.app")
share_dir = os.path.join(app_dir, "PlugIns", "ShareExtension.appex")
dsym_dir = os.path.join(dest, "dSYMs", "ReaderPod.app.dSYM", "Contents")
os.makedirs(share_dir, exist_ok=True)
os.makedirs(dsym_dir, exist_ok=True)

lprojs = ["en.lproj", "es.lproj", "fr.lproj", "ja.lproj", "ko.lproj", "zh-Hans.lproj", "zh-Hant.lproj"]
if mutation == "few_lproj":
    lprojs = lprojs[:6]
for lp in lprojs:
    os.makedirs(os.path.join(app_dir, lp), exist_ok=True)

app_plist = {
    "CFBundleIdentifier": "app.readerpod.ios",
    "CFBundleShortVersionString": ver,
    "CFBundleVersion": build,
    "API_BASE_URL": "https://getreaderpod.app/v1",
    "READERPOD_ENVIRONMENT": "production",
    "CLERK_PUBLISHABLE_KEY": clerk,
    "REVENUECAT_PUBLIC_API_KEY": rc,
    "POSTHOG_PROJECT_TOKEN": ph,
    "ITSAppUsesNonExemptEncryption": False,
}

share_plist = {
    "CFBundleIdentifier": "app.readerpod.ios.share",
    "CFBundleShortVersionString": ver,
    "CFBundleVersion": build,
}

if mutation == "bad_bundle_id":
    app_plist["CFBundleIdentifier"] = "app.readerpod.ios.dev"
elif mutation == "bad_short_version":
    app_plist["CFBundleShortVersionString"] = "0.9.9"
elif mutation == "quoted_build_number":
    app_plist["CFBundleVersion"] = '"7"'
    share_plist["CFBundleVersion"] = '"7"'
elif mutation == "bad_share_bundle_id":
    share_plist["CFBundleIdentifier"] = "app.readerpod.ios.dev.share"
elif mutation == "mismatch_share_build":
    share_plist["CFBundleVersion"] = "999"
elif mutation == "preview_api_url":
    app_plist["API_BASE_URL"] = "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1"
elif mutation == "localhost_api_url":
    app_plist["API_BASE_URL"] = "http://localhost:8000/v1"
elif mutation == "bad_environment":
    app_plist["READERPOD_ENVIRONMENT"] = "staging"
elif mutation == "pk_test_leak":
    app_plist["CLERK_PUBLISHABLE_KEY"] = bad_clerk
elif mutation == "rc_test_leak":
    app_plist["REVENUECAT_PUBLIC_API_KEY"] = bad_rc
elif mutation == "posthog_placeholder":
    app_plist["POSTHOG_PROJECT_TOKEN"] = bad_ph
elif mutation == "missing_encryption_flag":
    del app_plist["ITSAppUsesNonExemptEncryption"]
elif mutation == "encryption_flag_true":
    app_plist["ITSAppUsesNonExemptEncryption"] = True
elif mutation == "encryption_flag_string":
    app_plist["ITSAppUsesNonExemptEncryption"] = "false"
elif mutation == "bundled_feed_directory":
    with open(os.path.join(app_dir, "feed-directory-v1.json"), "w", encoding="utf-8") as fh:
        fh.write('{"items":[]}\n')
elif mutation == "missing_dsym":
    import shutil
    shutil.rmtree(os.path.join(dest, "dSYMs", "ReaderPod.app.dSYM"))
elif mutation == "tn3110_misplaced_dsym":
    os.makedirs(os.path.join(dest, "Products", "Applications", "ReaderPod.app.dSYM"), exist_ok=True)
elif mutation in ("valid", "few_lproj"):
    pass
else:
    raise ValueError(f"Unknown mutation: {mutation}")

with open(os.path.join(app_dir, "Info.plist"), "wb") as fh:
    plistlib.dump(app_plist, fh, fmt=plistlib.FMT_BINARY)
with open(os.path.join(share_dir, "Info.plist"), "wb") as fh:
    plistlib.dump(share_plist, fh, fmt=plistlib.FMT_BINARY)
if os.path.isdir(dsym_dir):
    with open(os.path.join(dsym_dir, "Info.plist"), "wb") as fh:
        plistlib.dump({"CFBundleIdentifier": "com.apple.xcode.dsym.app.readerpod.ios"}, fh, fmt=plistlib.FMT_XML)
PY
}

# Create a configurable mock `asc` binary in a directory for PATH injection.
make_mock_asc() {
  local bin_dir="$1"
  mkdir -p "$bin_dir"
  cat > "${bin_dir}/asc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="${MOCK_ASC_STATE_DIR:?MOCK_ASC_STATE_DIR must be set}"
LOG_FILE="${STATE_DIR}/asc.log"
printf '%s\n' "$*" >> "$LOG_FILE"

cmd1="${1:-}"
cmd2="${2:-}"
cmd3="${3:-}"

case "${cmd1} ${cmd2} ${cmd3}" in
  "builds next-build-number "*)
    if [[ "${MOCK_ASC_FAIL_NEXT_BUILD:-0}" == "1" ]]; then
      echo "simulated asc auth error" >&2
      exit 1
    fi
    next_num="${MOCK_ASC_NEXT_BUILD:-12}"
    printf '{"latestProcessedBuildNumber":"11","latestObservedBuildNumber":"11","nextBuildNumber":"%s"}\n' "$next_num"
    ;;

  "testflight groups list"*)
    if [[ " $* " == *" --build-id "* ]]; then
      cat "${STATE_DIR}/build_groups.json"
    else
      cat "${STATE_DIR}/app_groups.json"
    fi
    ;;

  "builds wait "*)
    proc_state="${MOCK_ASC_PROCESSING_STATE:-VALID}"
    build_id="${MOCK_ASC_BUILD_ID:-build-uuid-001}"
    printf 'Waiting for build %s... (%s, 0s elapsed)\n' "$build_id" "$proc_state" >&2
    if [[ "${MOCK_ASC_WAIT_EXIT_NONZERO:-0}" == "1" ]]; then
      printf '{"buildId":"%s","processingState":"%s"}\n' "$build_id" "$proc_state"
      exit 1
    fi
    printf '{"data":{"type":"builds","id":"%s","attributes":{"processingState":"%s"}},"buildId":"%s","processingState":"%s"}\n' \
      "$build_id" "$proc_state" "$build_id" "$proc_state"
    ;;

  "builds build-beta-detail view"*)
    state_file="${STATE_DIR}/internal_build_state.txt"
    cur_state="$(cat "$state_file")"
    build_id="${MOCK_ASC_BUILD_ID:-build-uuid-001}"
    printf '{"data":{"type":"buildBetaDetails","id":"%s","attributes":{"internalBuildState":"%s","externalBuildState":"READY_FOR_BETA_SUBMISSION"}}}\n' \
      "$build_id" "$cur_state"
    ;;

  "builds add-groups "*)
    if [[ "${MOCK_ASC_ADD_GROUPS_KEEP_STATE:-0}" != "1" ]]; then
      printf 'IN_BETA_TESTING\n' > "${STATE_DIR}/internal_build_state.txt"
    fi
    printf '{"ok":true}\n'
    ;;

  *)
    echo "mock asc: unsupported invocation: $*" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "${bin_dir}/asc"
}

write_default_group_fixtures() {
  local state_dir="$1"
  local auto_flag="${2:-false}"
  mkdir -p "$state_dir"
  cat > "${state_dir}/app_groups.json" <<EOF
{
  "data": [
    {
      "type": "betaGroups",
      "id": "grp-internal-auto-1",
      "attributes": {
        "name": "ReaderPod Internal Auto",
        "isInternalGroup": true,
        "hasAccessToAllBuilds": ${auto_flag}
      }
    },
    {
      "type": "betaGroups",
      "id": "grp-internal-manual-2",
      "attributes": {
        "name": "ReaderPod Internal",
        "isInternalGroup": true,
        "hasAccessToAllBuilds": false
      }
    }
  ]
}
EOF
  cat > "${state_dir}/build_groups.json" <<EOF
{
  "buildId": "build-uuid-001",
  "appId": "6844244508",
  "complete": true,
  "groupCount": 1,
  "groups": [
    {
      "id": "grp-internal-manual-2",
      "name": "ReaderPod Internal",
      "type": "internal",
      "membership": "explicit",
      "hasAccessToAllBuilds": false
    }
  ]
}
EOF
}

# ---------------------------------------------------------------------------
# 1. Valid Release .xcarchive passes all 14 audit checks & leaks zero secrets
# ---------------------------------------------------------------------------
VALID_ARCH="${TMP_ROOT}/valid.xcarchive"
make_mock_archive "$VALID_ARCH" "valid" "1.0.1" "11"

OUT_VALID="$("$RUNNER" --verify-archive "$VALID_ARCH" --version 1.0.1 --build-number 11 2>&1)" \
  || fail "Valid .xcarchive unexpectedly failed audit: ${OUT_VALID}"
assert_no_secrets_leaked "$OUT_VALID" "valid archive audit"
for i in $(seq -w 1 14); do
  grep -Fq "PASS [${i}/14]:" <<< "$OUT_VALID" || fail "Missing PASS [${i}/14] in valid archive output"
done
# Also verify offline audit works when --build-number is omitted
OUT_VALID_NO_BN="$("$RUNNER" --verify-archive "$VALID_ARCH" --version 1.0.1 2>&1)" \
  || fail "Valid .xcarchive failed without --build-number: ${OUT_VALID_NO_BN}"
assert_no_secrets_leaked "$OUT_VALID_NO_BN" "valid archive audit (no --build-number)"
pass "Valid Release .xcarchive passes all 14 audit checks and leaks zero secret values"

# ---------------------------------------------------------------------------
# 2. Every negative audit mutation fails closed (exit non-zero) & leaks zero secrets
# ---------------------------------------------------------------------------
run_negative_audit() {
  local mutation="$1"
  local expected_check="$2"
  local expected_build="${3:-11}"
  local arch="${TMP_ROOT}/bad-${mutation}.xcarchive"
  make_mock_archive "$arch" "$mutation" "1.0.1" "11"

  local out=""
  local rc=0
  if [[ -n "$expected_build" ]]; then
    out="$("$RUNNER" --verify-archive "$arch" --version 1.0.1 --build-number "$expected_build" 2>&1)" || rc=$?
  else
    out="$("$RUNNER" --verify-archive "$arch" --version 1.0.1 2>&1)" || rc=$?
  fi
  if (( rc == 0 )); then
    fail "Mutation '${mutation}' unexpectedly passed audit!"
  fi
  assert_no_secrets_leaked "$out" "negative audit (${mutation})"
  grep -Fq "FAIL [${expected_check}/14]:" <<< "$out" \
    || fail "Mutation '${mutation}' did not flag expected check [${expected_check}/14]. Output: ${out}"
}

run_negative_audit "bad_bundle_id"          "01" "11"
run_negative_audit "bad_short_version"      "02" "11"
run_negative_audit "quoted_build_number"    "03" "7"
run_negative_audit "quoted_build_number"    "03" ""
run_negative_audit "bad_share_bundle_id"    "04" "11"
run_negative_audit "mismatch_share_build"   "05" "11"
run_negative_audit "preview_api_url"        "06" "11"
run_negative_audit "localhost_api_url"      "06" "11"
run_negative_audit "bad_environment"        "07" "11"
run_negative_audit "pk_test_leak"           "08" "11"
run_negative_audit "rc_test_leak"           "09" "11"
run_negative_audit "posthog_placeholder"    "10" "11"
run_negative_audit "missing_encryption_flag" "11" "11"
run_negative_audit "encryption_flag_true"   "11" "11"
run_negative_audit "encryption_flag_string" "11" "11"
run_negative_audit "few_lproj"              "12" "11"
run_negative_audit "bundled_feed_directory" "13" "11"
run_negative_audit "missing_dsym"           "14" "11"
run_negative_audit "tn3110_misplaced_dsym"  "14" "11"
pass "All 19 negative audit mutations fail closed on exact check IDs and leak zero secrets"

# ---------------------------------------------------------------------------
# 3. Post-upload verification helper: READY_FOR_BETA_TESTING -> add-groups -> IN_BETA_TESTING
# ---------------------------------------------------------------------------
MOCK_BIN="${TMP_ROOT}/mock-bin"
make_mock_asc "$MOCK_BIN"

STATE_AUTO_ATTACH="${TMP_ROOT}/state-auto-attach"
write_default_group_fixtures "$STATE_AUTO_ATTACH" "true"
printf 'READY_FOR_BETA_TESTING\n' > "${STATE_AUTO_ATTACH}/internal_build_state.txt"

OUT_ATTACH="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_AUTO_ATTACH" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_BUILD_ID="build-uuid-001" \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 2>&1
)" || fail "Post-upload auto-attach unexpectedly failed: ${OUT_ATTACH}"

grep -Fq "Processing State     : VALID" <<< "$OUT_ATTACH" || fail "Missing VALID in summary: ${OUT_ATTACH}"
grep -Fq "Internal Build State : IN_BETA_TESTING" <<< "$OUT_ATTACH" || fail "Missing IN_BETA_TESTING in summary: ${OUT_ATTACH}"
grep -Fq "builds add-groups --build-id build-uuid-001 --group grp-internal-manual-2" "${STATE_AUTO_ATTACH}/asc.log" \
  || fail "Expected asc builds add-groups call for manual internal group; log: $(cat "${STATE_AUTO_ATTACH}/asc.log")"
pass "Post-upload verification auto-attaches internal group on READY_FOR_BETA_TESTING and succeeds once IN_BETA_TESTING"

# 3b. Already IN_BETA_TESTING skips add-groups cleanly
STATE_ALREADY="${TMP_ROOT}/state-already"
write_default_group_fixtures "$STATE_ALREADY" "true"
printf 'IN_BETA_TESTING\n' > "${STATE_ALREADY}/internal_build_state.txt"

OUT_ALREADY="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_ALREADY" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_BUILD_ID="build-uuid-002" \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 2>&1
)" || fail "Already IN_BETA_TESTING verification failed: ${OUT_ALREADY}"

if grep -Fq "builds add-groups" "${STATE_ALREADY}/asc.log"; then
  fail "Should not invoke asc builds add-groups when already IN_BETA_TESTING"
fi
pass "Post-upload verification succeeds without add-groups when already IN_BETA_TESTING"

# 3c. Explicit --internal-group-id attaches specified group & rejects invalid group ID
STATE_EXPLICIT="${TMP_ROOT}/state-explicit"
write_default_group_fixtures "$STATE_EXPLICIT" "false"
printf 'READY_FOR_BETA_TESTING\n' > "${STATE_EXPLICIT}/internal_build_state.txt"

OUT_EXPLICIT="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_EXPLICIT" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_BUILD_ID="build-uuid-003" \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 --internal-group-id grp-internal-auto-1 2>&1
)" || fail "Explicit --internal-group-id verification failed: ${OUT_EXPLICIT}"

grep -Fq "builds add-groups --build-id build-uuid-003 --group grp-internal-auto-1" "${STATE_EXPLICIT}/asc.log" \
  || fail "Expected explicit group ID in add-groups call; log: $(cat "${STATE_EXPLICIT}/asc.log")"

RC_BAD_GROUP=0
OUT_BAD_GROUP="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_EXPLICIT" \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 --internal-group-id nonexistent-grp 2>&1
)" || RC_BAD_GROUP=$?
(( RC_BAD_GROUP != 0 )) || fail "Expected non-zero exit for unknown --internal-group-id"
grep -Fq "is not an internal group" <<< "$OUT_BAD_GROUP" || fail "Unexpected error for invalid group ID: ${OUT_BAD_GROUP}"
pass "Explicit --internal-group-id attaches target group and rejects unknown/non-internal group IDs"

# 3d. Fail-closed if processingState == INVALID (even if asc exits 0!)
STATE_INVALID="${TMP_ROOT}/state-invalid"
write_default_group_fixtures "$STATE_INVALID" "true"
printf 'READY_FOR_BETA_TESTING\n' > "${STATE_INVALID}/internal_build_state.txt"

RC_INVALID=0
OUT_INVALID="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_INVALID" \
  MOCK_ASC_PROCESSING_STATE="INVALID" \
  MOCK_ASC_WAIT_EXIT_NONZERO=0 \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 2>&1
)" || RC_INVALID=$?
(( RC_INVALID != 0 )) || fail "Expected fail-closed exit when processingState == INVALID"
grep -Fq "processingState='INVALID'" <<< "$OUT_INVALID" || fail "Expected INVALID diagnostic: ${OUT_INVALID}"

# 3e. Fail-closed if internalBuildState remains READY_FOR_BETA_TESTING after add-groups
STATE_STUCK="${TMP_ROOT}/state-stuck"
write_default_group_fixtures "$STATE_STUCK" "false"
printf 'READY_FOR_BETA_TESTING\n' > "${STATE_STUCK}/internal_build_state.txt"

RC_STUCK=0
OUT_STUCK="$(
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_STUCK" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_ADD_GROUPS_KEEP_STATE=1 \
  READERPOD_TF_VERIFY_RETRY_COUNT=2 \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --verify-upload --app-id 6844244508 --version 1.0.1 --build-number 12 2>&1
)" || RC_STUCK=$?
(( RC_STUCK != 0 )) || fail "Expected fail-closed exit when internalBuildState never reaches IN_BETA_TESTING"
grep -Fq "expected IN_BETA_TESTING" <<< "$OUT_STUCK" || fail "Expected IN_BETA_TESTING failure diagnostic: ${OUT_STUCK}"
pass "Post-upload verification fails closed on processingState=INVALID and stuck READY_FOR_BETA_TESTING"

# ---------------------------------------------------------------------------
# 4. --dry-run resolves plan via mocked asc next-build-number & fails closed without asc
# ---------------------------------------------------------------------------
STATE_DRY="${TMP_ROOT}/state-dry"
write_default_group_fixtures "$STATE_DRY" "true"
FAKE_HOME="${TMP_ROOT}/fake-home"
mkdir -p "${FAKE_HOME}/.config/readerpod"
cat > "${FAKE_HOME}/.config/readerpod/Local.Release.xcconfig" <<EOF
READERPOD_PROD_CLERK_PUBLISHABLE_KEY = ${CANARY_CLERK}
READERPOD_PROD_POSTHOG_PROJECT_TOKEN = ${CANARY_PH}
READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY = ${CANARY_RC}
EOF
chmod 600 "${FAKE_HOME}/.config/readerpod/Local.Release.xcconfig"

OUT_DRY="$(
  HOME="$FAKE_HOME" \
  XDG_CONFIG_HOME="" \
  PATH="${MOCK_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_DRY" \
  MOCK_ASC_NEXT_BUILD="42" \
  "$RUNNER" --dry-run --no-fetch --ref HEAD 2>&1
)" || fail "--dry-run failed: ${OUT_DRY}"

assert_no_secrets_leaked "$OUT_DRY" "--dry-run"
grep -Fq "ReaderPod TestFlight Release Plan (DRY RUN)" <<< "$OUT_DRY" || fail "Missing dry-run header"
grep -Fq "Build Number         : 42 (asc builds next-build-number)" <<< "$OUT_DRY" || fail "Missing mocked nextBuildNumber 42: ${OUT_DRY}"
grep -Fq "Auto-Distribute Group: true" <<< "$OUT_DRY" || fail "Missing Auto-Distribute Group: true: ${OUT_DRY}"
pass "--dry-run resolves marketing version, mocked asc next-build-number, and internal groups without leaking secrets"

# 4b. Fail-closed when asc CLI is unavailable in PATH
NO_ASC_BIN="${TMP_ROOT}/no-asc-bin"
mkdir -p "$NO_ASC_BIN"
for tool in bash git python3 date dirname basename mktemp rm mkdir cat grep printf tr chmod; do
  resolved="$(command -v "$tool" || true)"
  if [[ -n "$resolved" ]]; then
    ln -sf "$resolved" "${NO_ASC_BIN}/${tool}"
  fi
done
RC_NO_ASC=0
OUT_NO_ASC="$(
  HOME="$FAKE_HOME" \
  XDG_CONFIG_HOME="" \
  PATH="$NO_ASC_BIN" \
  "$RUNNER" --dry-run --no-fetch --ref HEAD 2>&1
)" || RC_NO_ASC=$?
(( RC_NO_ASC != 0 )) || fail "Expected fail-closed exit when asc is unavailable"
grep -Fq "Required command 'asc' not found" <<< "$OUT_NO_ASC" || fail "Unexpected missing-asc error: ${OUT_NO_ASC}"
pass "--dry-run fails closed when asc CLI is unavailable and --build-number is omitted"

# ---------------------------------------------------------------------------
# 5. End-to-end mocked archive -> audit -> exportArchive -> post-upload verify
#    (verifies detached temp worktree cleanup, secret hydration, and pre-upload abort)
# ---------------------------------------------------------------------------
FIX_REPO="${TMP_ROOT}/fixture-repo"
mkdir -p "${FIX_REPO}/ios/Config" "${FIX_REPO}/ios/ReaderPod.xcodeproj"
cat > "${FIX_REPO}/.gitignore" <<'EOF'
ios/Config/Local.Release.xcconfig
DerivedData/
EOF
cat > "${FIX_REPO}/ios/project.yml" <<'EOF'
name: ReaderPod
targets:
  ReaderPodApp:
    settings:
      base:
        MARKETING_VERSION: "1.2.3"
        CURRENT_PROJECT_VERSION: "1"
  ShareExtension:
    settings:
      base:
        MARKETING_VERSION: "1.2.3"
        CURRENT_PROJECT_VERSION: "1"
EOF
cat > "${FIX_REPO}/ios/Config/Release.xcconfig" <<'EOF'
#include? "Local.Release.xcconfig"
READERPOD_ENVIRONMENT = production
EOF
git -C "$FIX_REPO" init -q -b main
git -C "$FIX_REPO" config user.name "ReaderPod Test"
git -C "$FIX_REPO" config user.email "test@readerpod.invalid"
git -C "$FIX_REPO" add .
git -C "$FIX_REPO" commit -qm "fixture baseline"

E2E_BIN="${TMP_ROOT}/e2e-bin"
make_mock_asc "$E2E_BIN"

cat > "${E2E_BIN}/xcodegen" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p ReaderPod.xcodeproj
printf 'xcodegen %s (cwd=%s)\n' "$*" "$(pwd -P)" >> "${MOCK_E2E_LOG}"
EOF
chmod +x "${E2E_BIN}/xcodegen"

cat > "${E2E_BIN}/xcodebuild" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'xcodebuild %s\n' "$*" >> "${MOCK_E2E_LOG}"

if [[ "${1:-}" == "archive" ]]; then
  archive_path=""
  project_path=""
  marketing_ver=""
  build_ver=""
  sign_style=""
  sign_identity=""
  prev=""
  for arg in "$@"; do
    case "$prev" in
      -archivePath) archive_path="$arg" ;;
      -project) project_path="$arg" ;;
    esac
    prev="$arg"
    case "$arg" in
      MARKETING_VERSION=*) marketing_ver="${arg#MARKETING_VERSION=}" ;;
      CURRENT_PROJECT_VERSION=*) build_ver="${arg#CURRENT_PROJECT_VERSION=}" ;;
      CODE_SIGN_STYLE=*) sign_style="${arg#CODE_SIGN_STYLE=}" ;;
      CODE_SIGN_IDENTITY=*) sign_identity="${arg#CODE_SIGN_IDENTITY=}" ;;
    esac
  done
  if [[ "$sign_style" != "Automatic" ]]; then
    echo "mock xcodebuild: expected CODE_SIGN_STYLE=Automatic (got '${sign_style}')" >&2
    exit 1
  fi
  if [[ "$sign_identity" != "Apple Development" ]]; then
    echo "mock xcodebuild: expected CODE_SIGN_IDENTITY='Apple Development' to override project.yml '-' (got '${sign_identity}')" >&2
    exit 1
  fi
  worktree_ios="$(dirname "$project_path")"
  if [[ "${MOCK_ALLOW_ENV_KEYS:-0}" == "1" ]]; then
    if [[ -z "${READERPOD_PROD_CLERK_PUBLISHABLE_KEY:-}" || -z "${READERPOD_PROD_POSTHOG_PROJECT_TOKEN:-}" || -z "${READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY:-}" ]]; then
      echo "mock xcodebuild: expected READERPOD_PROD_* env vars when Local.Release.xcconfig absent" >&2
      exit 1
    fi
  else
    if [[ ! -f "${worktree_ios}/Config/Local.Release.xcconfig" ]]; then
      echo "mock xcodebuild: Local.Release.xcconfig was not hydrated!" >&2
      exit 1
    fi
    # Verify hydrated config has 0600 permissions without printing contents
    python3 - "${worktree_ios}/Config/Local.Release.xcconfig" <<'PY'
import os, stat, sys
mode = stat.S_IMODE(os.stat(sys.argv[1]).st_mode)
assert mode == 0o600, f"expected 0600, got {oct(mode)}"
PY
  fi
  bash "${MOCK_MAKE_ARCHIVE_HELPER}" "$archive_path" "${MOCK_ARCHIVE_MUTATION:-valid}" "$marketing_ver" "$build_ver"
elif [[ "${1:-}" == "-exportArchive" ]]; then
  export_plist=""
  prev=""
  for arg in "$@"; do
    if [[ "$prev" == "-exportOptionsPlist" ]]; then
      export_plist="$arg"
    fi
    prev="$arg"
  done
  # Assert manageAppVersionAndBuildNumber is false so Xcode cannot rewrite audited build numbers
  python3 - "$export_plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as fh:
    doc = plistlib.load(fh)
assert doc.get("destination") == "upload", doc
assert doc.get("method") == "app-store-connect", doc
assert doc.get("manageAppVersionAndBuildNumber") is False, doc
assert doc.get("uploadSymbols") is True, doc
PY
  touch "${MOCK_EXPORT_MARKER}"
else
  echo "mock xcodebuild: unexpected args: $*" >&2
  exit 2
fi
EOF
chmod +x "${E2E_BIN}/xcodebuild"

HELPER_MAKE_ARCH="${TMP_ROOT}/make-archive-helper.sh"
cat > "$HELPER_MAKE_ARCH" <<EOF
#!/usr/bin/env bash
set -euo pipefail
python3 - "\$1" "\$2" "\$3" "\$4" "${CANARY_CLERK}" "${CANARY_RC}" "${CANARY_PH}" "${CANARY_BAD_CLERK}" <<'PY'
import os, plistlib, sys
dest, mutation, ver, build, clerk, rc, ph, bad_clerk = sys.argv[1:9]
app_dir = os.path.join(dest, "Products", "Applications", "ReaderPod.app")
share_dir = os.path.join(app_dir, "PlugIns", "ShareExtension.appex")
dsym_dir = os.path.join(dest, "dSYMs", "ReaderPod.app.dSYM", "Contents")
os.makedirs(share_dir, exist_ok=True)
os.makedirs(dsym_dir, exist_ok=True)
for lp in ("en.lproj", "es.lproj", "fr.lproj", "ja.lproj", "ko.lproj", "zh-Hans.lproj", "zh-Hant.lproj"):
    os.makedirs(os.path.join(app_dir, lp), exist_ok=True)
app_plist = {
    "CFBundleIdentifier": "app.readerpod.ios",
    "CFBundleShortVersionString": ver,
    "CFBundleVersion": build,
    "API_BASE_URL": "https://getreaderpod.app/v1",
    "READERPOD_ENVIRONMENT": "production",
    "CLERK_PUBLISHABLE_KEY": bad_clerk if mutation == "pk_test_leak" else clerk,
    "REVENUECAT_PUBLIC_API_KEY": rc,
    "POSTHOG_PROJECT_TOKEN": ph,
    "ITSAppUsesNonExemptEncryption": False,
}
share_plist = {
    "CFBundleIdentifier": "app.readerpod.ios.share",
    "CFBundleShortVersionString": ver,
    "CFBundleVersion": build,
}
with open(os.path.join(app_dir, "Info.plist"), "wb") as fh:
    plistlib.dump(app_plist, fh, fmt=plistlib.FMT_BINARY)
with open(os.path.join(share_dir, "Info.plist"), "wb") as fh:
    plistlib.dump(share_plist, fh, fmt=plistlib.FMT_BINARY)
with open(os.path.join(dsym_dir, "Info.plist"), "wb") as fh:
    plistlib.dump({"CFBundleIdentifier": "com.apple.xcode.dsym.app.readerpod.ios"}, fh, fmt=plistlib.FMT_XML)
PY
EOF
chmod +x "$HELPER_MAKE_ARCH"

# 5a. Full happy-path E2E run
STATE_E2E="${TMP_ROOT}/state-e2e"
write_default_group_fixtures "$STATE_E2E" "false"
printf 'READY_FOR_BETA_TESTING\n' > "${STATE_E2E}/internal_build_state.txt"
E2E_ARCHIVE="${TMP_ROOT}/out/ReaderPod-E2E.xcarchive"
E2E_EXPORT_MARKER="${TMP_ROOT}/e2e-exported"
E2E_LOG="${TMP_ROOT}/e2e.log"

OUT_E2E="$(
  cd "$FIX_REPO" && \
  HOME="$FAKE_HOME" \
  XDG_CONFIG_HOME="" \
  PATH="${E2E_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_E2E" \
  MOCK_ASC_NEXT_BUILD="15" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_BUILD_ID="build-e2e-15" \
  MOCK_E2E_LOG="$E2E_LOG" \
  MOCK_EXPORT_MARKER="$E2E_EXPORT_MARKER" \
  MOCK_MAKE_ARCHIVE_HELPER="$HELPER_MAKE_ARCH" \
  MOCK_ARCHIVE_MUTATION="valid" \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --ref main --no-fetch --archive-path "$E2E_ARCHIVE" 2>&1
)" || fail "Full mocked E2E release failed: ${OUT_E2E}"

assert_no_secrets_leaked "$OUT_E2E" "full E2E release"
[[ -f "$E2E_EXPORT_MARKER" ]] || fail "Expected xcodebuild -exportArchive to execute after audit PASS"
[[ ! -e "${FIX_REPO}/ios/Config/Local.Release.xcconfig" ]] || fail "Caller working tree was mutated with Local.Release.xcconfig!"
[[ -z "$(git -C "$FIX_REPO" status --porcelain)" ]] || fail "Caller working tree is dirty after release!"
WORKTREE_COUNT="$(git -C "$FIX_REPO" worktree list --porcelain | grep -c '^worktree ')"
[[ "$WORKTREE_COUNT" -eq 1 ]] || fail "Detached temporary worktree was not cleaned up (found ${WORKTREE_COUNT} worktrees)"
grep -Fq "Version (Build)      : 1.2.3 (15)" <<< "$OUT_E2E" || fail "Missing version/build in E2E summary: ${OUT_E2E}"
grep -Fq "Internal Build State : IN_BETA_TESTING" <<< "$OUT_E2E" || fail "Missing IN_BETA_TESTING in E2E summary: ${OUT_E2E}"
pass "Full mocked E2E release archives in detached worktree, hydrates 0600 config, passes 14-pt audit, uploads, verifies IN_BETA_TESTING, and cleans worktree"

# 5b. Pre-upload abort gate: failed 14-point audit MUST block xcodebuild -exportArchive (0 bytes uploaded)
STATE_ABORT="${TMP_ROOT}/state-abort"
write_default_group_fixtures "$STATE_ABORT" "true"
printf 'IN_BETA_TESTING\n' > "${STATE_ABORT}/internal_build_state.txt"
ABORT_ARCHIVE="${TMP_ROOT}/out/ReaderPod-Abort.xcarchive"
ABORT_EXPORT_MARKER="${TMP_ROOT}/abort-exported"
ABORT_LOG="${TMP_ROOT}/abort.log"

RC_ABORT=0
OUT_ABORT="$(
  cd "$FIX_REPO" && \
  HOME="$FAKE_HOME" \
  XDG_CONFIG_HOME="" \
  PATH="${E2E_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_ABORT" \
  MOCK_ASC_NEXT_BUILD="16" \
  MOCK_E2E_LOG="$ABORT_LOG" \
  MOCK_EXPORT_MARKER="$ABORT_EXPORT_MARKER" \
  MOCK_MAKE_ARCHIVE_HELPER="$HELPER_MAKE_ARCH" \
  MOCK_ARCHIVE_MUTATION="pk_test_leak" \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --ref main --no-fetch --archive-path "$ABORT_ARCHIVE" 2>&1
)" || RC_ABORT=$?

(( RC_ABORT != 0 )) || fail "Expected non-zero exit when archive audit fails!"
assert_no_secrets_leaked "$OUT_ABORT" "aborted E2E release"
[[ ! -e "$ABORT_EXPORT_MARKER" ]] || fail "SECURITY FAILURE: xcodebuild -exportArchive ran despite failed 14-point audit!"
WORKTREE_COUNT_AFTER_ABORT="$(git -C "$FIX_REPO" worktree list --porcelain | grep -c '^worktree ')"
[[ "$WORKTREE_COUNT_AFTER_ABORT" -eq 1 ]] || fail "Detached temporary worktree leaked after audit abort"
pass "Failed 14-point audit aborts BEFORE xcodebuild -exportArchive (0 bytes uploaded) and still cleans worktree"

# 5c. Symlinked host Local.Release.xcconfig is refused fail-closed
SYMLINK_HOME="${TMP_ROOT}/symlink-home"
mkdir -p "${SYMLINK_HOME}/.config/readerpod"
printf 'READERPOD_PROD_CLERK_PUBLISHABLE_KEY = %s\n' "$CANARY_CLERK" > "${TMP_ROOT}/target.xcconfig"
ln -s "${TMP_ROOT}/target.xcconfig" "${SYMLINK_HOME}/.config/readerpod/Local.Release.xcconfig"

RC_SYM=0
OUT_SYM="$(
  cd "$FIX_REPO" && \
  HOME="$SYMLINK_HOME" \
  XDG_CONFIG_HOME="" \
  PATH="${E2E_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_ABORT" \
  "$RUNNER" --dry-run --no-fetch --ref main --build-number 17 2>&1
)" || RC_SYM=$?
(( RC_SYM != 0 )) || fail "Expected symlinked Local.Release.xcconfig to be refused"
grep -Fq "Refusing symlinked or non-regular host Local.Release.xcconfig" <<< "$OUT_SYM" \
  || fail "Unexpected symlink refusal message: ${OUT_SYM}"
pass "Symlinked host Local.Release.xcconfig is refused fail-closed"

# 5d. Regression guard: live fetch (`--ref origin/main` without `--no-fetch`) + env-var fallback must never pollute $(...) stdout with log_info
BARE_ORIGIN="${TMP_ROOT}/origin.git"
git init --bare -q "$BARE_ORIGIN"
git -C "$FIX_REPO" remote add origin "$BARE_ORIGIN"
git -C "$FIX_REPO" push -q origin main
git -C "$FIX_REPO" fetch -q origin main

EMPTY_HOME="${TMP_ROOT}/empty-home"
mkdir -p "$EMPTY_HOME"
STATE_FETCH="${TMP_ROOT}/state-fetch"
write_default_group_fixtures "$STATE_FETCH" "true"
printf 'IN_BETA_TESTING\n' > "${STATE_FETCH}/internal_build_state.txt"
FETCH_ARCHIVE="${TMP_ROOT}/out/ReaderPod-Fetch.xcarchive"
FETCH_EXPORT_MARKER="${TMP_ROOT}/fetch-exported"
FETCH_LOG="${TMP_ROOT}/fetch.log"

OUT_FETCH="$(
  cd "$FIX_REPO" && \
  HOME="$EMPTY_HOME" \
  XDG_CONFIG_HOME="" \
  READERPOD_PROD_CLERK_PUBLISHABLE_KEY="$CANARY_CLERK" \
  READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY="$CANARY_RC" \
  READERPOD_PROD_POSTHOG_PROJECT_TOKEN="$CANARY_PH" \
  PATH="${E2E_BIN}:${PATH}" \
  MOCK_ASC_STATE_DIR="$STATE_FETCH" \
  MOCK_ASC_NEXT_BUILD="18" \
  MOCK_ASC_PROCESSING_STATE="VALID" \
  MOCK_ASC_BUILD_ID="build-fetch-18" \
  MOCK_E2E_LOG="$FETCH_LOG" \
  MOCK_EXPORT_MARKER="$FETCH_EXPORT_MARKER" \
  MOCK_MAKE_ARCHIVE_HELPER="$HELPER_MAKE_ARCH" \
  MOCK_ARCHIVE_MUTATION="valid" \
  MOCK_ALLOW_ENV_KEYS=1 \
  READERPOD_TF_VERIFY_RETRY_DELAY=0 \
  "$RUNNER" --ref origin/main --archive-path "$FETCH_ARCHIVE" 2>&1
)" || fail "Live-fetch + env-fallback E2E release failed: ${OUT_FETCH}"

assert_no_secrets_leaked "$OUT_FETCH" "live-fetch + env-fallback E2E release"
[[ -f "$FETCH_EXPORT_MARKER" ]] || fail "Expected xcodebuild -exportArchive after live origin/main fetch + env fallback"
grep -Fq "Version (Build)      : 1.2.3 (18)" <<< "$OUT_FETCH" || fail "Missing version/build in live-fetch summary: ${OUT_FETCH}"
grep -Fq "Internal Build State : IN_BETA_TESTING" <<< "$OUT_FETCH" || fail "Missing IN_BETA_TESTING in live-fetch summary: ${OUT_FETCH}"
pass "Live origin/main fetch (without --no-fetch) + READERPOD_PROD_* env fallback emit clean stderr logs without polluting command substitutions"

# 6. Optional bounded local archive concurrency. The default invocation is identical.
if grep -Eq '(^| )-jobs( |$)' "$E2E_LOG" "$FETCH_LOG"; then
  fail "Default archive/export unexpectedly added a -jobs argument"
fi
for jobs in 1 2; do
  jobs_state="${TMP_ROOT}/state-jobs-${jobs}"
  jobs_log="${TMP_ROOT}/jobs-${jobs}.log"
  jobs_archive="${TMP_ROOT}/out/ReaderPod-Jobs-${jobs}.xcarchive"
  jobs_export="${TMP_ROOT}/jobs-${jobs}-exported"
  write_default_group_fixtures "$jobs_state" "true"
  printf 'IN_BETA_TESTING\n' > "${jobs_state}/internal_build_state.txt"
  OUT_JOBS="$(
    cd "$FIX_REPO" && \
    HOME="$FAKE_HOME" XDG_CONFIG_HOME="" PATH="${E2E_BIN}:${PATH}" \
    MOCK_ASC_STATE_DIR="$jobs_state" MOCK_ASC_NEXT_BUILD="15" \
    MOCK_ASC_PROCESSING_STATE="VALID" MOCK_ASC_BUILD_ID="build-jobs-${jobs}" \
    MOCK_E2E_LOG="$jobs_log" MOCK_EXPORT_MARKER="$jobs_export" \
    MOCK_MAKE_ARCHIVE_HELPER="$HELPER_MAKE_ARCH" MOCK_ARCHIVE_MUTATION="valid" \
    READERPOD_TF_VERIFY_RETRY_DELAY=0 \
    "$RUNNER" --ref main --no-fetch --archive-path "$jobs_archive" --jobs "$jobs" 2>&1
  )" || fail "Local archive --jobs ${jobs} failed: ${OUT_JOBS}"
  assert_no_secrets_leaked "$OUT_JOBS" "local archive --jobs ${jobs}"
  grep '^xcodebuild archive ' "$jobs_log" | grep -Eq "(^| )-jobs ${jobs}( |$)" || fail "Archive missing exact -jobs ${jobs}"
  if grep '^xcodebuild -exportArchive ' "$jobs_log" | grep -Eq '(^| )-jobs( |$)'; then
    fail "Export unexpectedly received -jobs ${jobs}"
  fi
  [[ -f "$jobs_export" ]] || fail "Expected export after 14-point audit with --jobs ${jobs}"
  grep -Fq "PASS: All 14 Release Archive Safety Audit checks passed." <<< "$OUT_JOBS" || fail "Missing 14-point audit with --jobs ${jobs}"
  grep -Fq "Internal Build State : IN_BETA_TESTING" <<< "$OUT_JOBS" || fail "Missing final distribution with --jobs ${jobs}"
  OUT_PLAN="$(
    cd "$FIX_REPO" && \
    HOME="$FAKE_HOME" XDG_CONFIG_HOME="" PATH="${E2E_BIN}:${PATH}" \
    MOCK_ASC_STATE_DIR="$jobs_state" MOCK_ASC_NEXT_BUILD="15" \
    "$RUNNER" --ref main --no-fetch --dry-run --jobs "$jobs" 2>&1
  )" || fail "--jobs ${jobs} dry-run failed: ${OUT_PLAN}"
  grep -Fq "Archive Jobs         : ${jobs}" <<< "$OUT_PLAN" || fail "Dry-run did not report archive jobs ${jobs}"
  pass "Local archive --jobs ${jobs} limits only archive, retains audit/export/ASC wait and dry-run reports it"
done

reject_jobs() {
  local expected="$1"
  shift
  local output rc=0
  output="$(PATH="$NO_ASC_BIN" "$RUNNER" "$@" 2>&1)" || rc=$?
  (( rc != 0 )) || fail "Unexpected success for invalid local archive jobs option"
  grep -Fq -- "$expected" <<< "$output" || fail "Wrong failure before tools: ${output}"
  [[ "$output" != *"Archiving ReaderPod"* ]] || fail "Invalid --jobs reached archive"
}
for bad in '' 0 3 -1 01 1.5 xyz; do
  reject_jobs "--jobs requires 1 or 2" --jobs "$bad"
done
reject_jobs "requires a value" --jobs
reject_jobs "--jobs can only be specified once" --jobs 1 --jobs 2
reject_jobs "--jobs is only supported for local archive" --jobs 1 --hosted-signing
reject_jobs "--jobs is only supported for local archive" --verify-archive "$VALID_ARCH" --jobs 2
reject_jobs "--jobs is only supported for local archive" --jobs 1 --verify-upload --build-number 1
pass "Invalid, duplicate, missing, hosted and verify-only --jobs options fail closed before tools"

printf '\nALL %d TESTS PASSED for scripts/ios-testflight-upload.sh.\n' "$PASS_COUNT"
