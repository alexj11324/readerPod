#!/usr/bin/env bash
set -euo pipefail

# Big-Tech 4-Layer iOS UI & Layout Stability Regression Gate
# 1. SwiftLint strict gate
# 2. 46-rule iOS Architecture, HIG & Anti-Scroll-Jump Guard
# 3. Deterministic XCUITest Layout Stability, Tab Bar Isolation & Scroll-Anchor CLS Suite
# 4. Non-blank visual screenshot attachments saved into xcresult

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT_DIR"

echo "=== [1/3] SwiftLint Strict Gate ==="
swiftlint lint --strict

echo "=== [2/3] 46-Rule iOS Architecture & Anti-Scroll-Jump Guard ==="
bash scripts/ios-architecture-guard.sh

echo "=== [3/3] XCUITest Layout Stability, Tab Bar Isolation & Scroll CLS Suite ==="
# Use only an already-booted simulator; never provision or boot competitors.
BOOTED_DEVICES="$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' || true)"
BOOTED_UDID="${SIM_UDID:-}"
if [[ -z "$BOOTED_UDID" ]] && [[ "$BOOTED_DEVICES" != *$'\n'* ]]; then
  BOOTED_UDID="$BOOTED_DEVICES"
fi
if [[ -z "$BOOTED_UDID" ]] || ! grep -Fqx -- "$BOOTED_UDID" <<< "$BOOTED_DEVICES"; then
  echo 'Set SIM_UDID to the authorized, already-booted simulator.' >&2
  exit 1
fi

mkdir -p "$ROOT_DIR/DerivedData/TestResults"
RESULT_DIR="$(mktemp -d "$ROOT_DIR/DerivedData/TestResults/layout.XXXXXX")"
RESULT_BUNDLE="$RESULT_DIR/readerpod-layout-stability.xcresult"

"$ROOT_DIR/scripts/readerpod-xcodebuild.sh" test \
  -scheme ReaderPodApp \
  -testPlan RuntimeAPI \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${BOOTED_UDID}" \
  -parallel-testing-enabled NO \
  -only-testing:ReaderPodUITests/ReaderPodLayoutStabilityUITests \
  -resultBundlePath "$RESULT_BUNDLE" \
  CODE_SIGNING_ALLOWED=NO

echo "PASS: All 4-layer iOS UI & Layout Stability gates passed (xcresult: $RESULT_BUNDLE)"
