#!/usr/bin/env bash
set -euo pipefail

# Big-Tech 4-Layer iOS UI & Layout Stability Regression Gate
# 1. SwiftLint strict gate
# 2. 46-rule iOS Architecture, HIG & Anti-Scroll-Jump Guard
# 3. Deterministic XCUITest Layout Stability, Tab Bar Isolation & Scroll-Anchor CLS Suite
# 4. Non-blank visual screenshot attachments saved into xcresult

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [1/3] SwiftLint Strict Gate ==="
swiftlint lint --strict

echo "=== [2/3] 46-Rule iOS Architecture & Anti-Scroll-Jump Guard ==="
bash scripts/ios-architecture-guard.sh

echo "=== [3/3] XCUITest Layout Stability, Tab Bar Isolation & Scroll CLS Suite ==="
BOOTED_UDID="${SIM_UDID:-$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -n 1 || true)}"
if [[ -z "$BOOTED_UDID" ]]; then
  BOOTED_UDID="$(xcrun simctl list devices available | grep -E "iPhone 16 Pro|iPhone 16|iPhone 17" | grep -oE '[0-9A-F-]{36}' | head -n 1)"
  xcrun simctl boot "$BOOTED_UDID" || true
fi

RESULT_BUNDLE="/tmp/readerpod-layout-stability.xcresult"
rm -rf "$RESULT_BUNDLE"

xcodebuild test \
  -project ios/ReaderPod.xcodeproj \
  -scheme ReaderPodApp \
  -testPlan RuntimeAPI \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${BOOTED_UDID}" \
  -derivedDataPath /tmp/readerpod-sim-dd \
  -only-testing:ReaderPodUITests/ReaderPodLayoutStabilityUITests \
  -resultBundlePath "$RESULT_BUNDLE" \
  CODE_SIGNING_ALLOWED=NO

echo "PASS: All 4-layer iOS UI & Layout Stability gates passed (xcresult: $RESULT_BUNDLE)"
