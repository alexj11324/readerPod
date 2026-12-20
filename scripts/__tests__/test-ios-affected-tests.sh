#!/usr/bin/env bash
set -euo pipefail

# Comprehensive deterministic self-test suite for scripts/ios-affected-tests.sh.
# Exercises real repo --files lookups, isolated temporary git diff scenarios,
# XCTestCase + Swift Testing @Suite + top-level @Test discovery, noise filtering,
# JSON schema validation, and --run invocation + fail-closed behavior.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/../.." && pwd -P)"
RUNNER="$REPO_ROOT/scripts/ios-affected-tests.sh"

[[ -x "$RUNNER" ]] || { echo "FAIL: $RUNNER is missing or not executable" >&2; exit 1; }
bash -n "$RUNNER"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT
TMP_ROOT="$(cd -P "$TMP_ROOT" && pwd -P)"

PASS_COUNT=0
pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS [%d]: %s\n' "$PASS_COUNT" "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Build a lightweight temporary git repo populated with real ReaderPod Swift
# source and test files so git diff tests run fast without touching the real tree.
make_fixture_repo() {
  local dir="$1"
  mkdir -p \
    "$dir/ios/Apps/ReaderPodApp/Features/Reader" \
    "$dir/ios/Apps/ReaderPodApp/DesignSystem" \
    "$dir/ios/Packages/ReaderPodCore/Sources/ReaderPodCore" \
    "$dir/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests" \
    "$dir/ios/Tests"

  cp "$REPO_ROOT/README.md" "$dir/README.md"
  cp "$REPO_ROOT/ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift" \
     "$dir/ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift"
  cp "$REPO_ROOT/ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift" \
     "$dir/ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift"
  cp "$REPO_ROOT/ios/Apps/ReaderPodApp/Features/Reader/ReaderContentBlockView.swift" \
     "$dir/ios/Apps/ReaderPodApp/Features/Reader/ReaderContentBlockView.swift"
  cp "$REPO_ROOT/ios/Apps/ReaderPodApp/DesignSystem/StableSpokenText.swift" \
     "$dir/ios/Apps/ReaderPodApp/DesignSystem/StableSpokenText.swift"
  cp "$REPO_ROOT/ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FeedURLValidator.swift" \
     "$dir/ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FeedURLValidator.swift"

  cp "$REPO_ROOT"/ios/Tests/*.swift "$dir/ios/Tests/"
  cp "$REPO_ROOT"/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/*.swift \
     "$dir/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/"

  git -C "$dir" init -q -b main
  git -C "$dir" config user.name "ReaderPod Test"
  git -C "$dir" config user.email "test@readerpod.invalid"
  git -C "$dir" add .
  git -C "$dir" commit -qm "baseline fixture"
}

# ---------------------------------------------------------------------------
# Scenario 1: Modifying opticalChineseLineSpacing in ReaderModels.swift
#             MUST select ReaderPodSnapshotTests (both real git diff & --files)
# ---------------------------------------------------------------------------
FIX1="$TMP_ROOT/scenario1"
make_fixture_repo "$FIX1"

# Mutate ONLY the formula body line inside opticalChineseLineSpacing (testing
# both enclosing-member extraction and diff-hunk extraction).
python3 - "$FIX1/ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    lines = f.readlines()
found = False
for i, line in enumerate(lines):
    if "var opticalChineseLineSpacing" in line:
        # Modify the body line immediately following the property header
        lines[i + 1] = "        max(CGFloat(lineSpacing) + 3.25, CGFloat(fontSize) * 0.48)\n"
        found = True
        break
assert found, "opticalChineseLineSpacing not found in ReaderModels.swift"
with open(path, "w", encoding="utf-8") as f:
    f.writelines(lines)
PY

JSON1="$(cd "$FIX1" && bash "$RUNNER" --base main --json)"
python3 - "$JSON1" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift" in d["changed_files"], d["changed_files"]
assert "opticalChineseLineSpacing" in d["symbols"], f"missing opticalChineseLineSpacing in {d['symbols']}"
assert "ReaderAppearanceSettings" in d["symbols"], f"missing ReaderAppearanceSettings in {d['symbols']}"
assert "ReaderPodSnapshotTests" in d["app_tests"], f"missing ReaderPodSnapshotTests in {d['app_tests']}"
assert "-only-testing:ReaderPodAppTests/ReaderPodSnapshotTests" in d["xcodebuild_args"], d["xcodebuild_args"]
snap_reasons = d["reasons"]["app"]["ReaderPodSnapshotTests"]
assert "opticalChineseLineSpacing" in snap_reasons, f"expected opticalChineseLineSpacing trigger, got {snap_reasons}"
# Verify diff-hunk trigger is prioritized ahead of unrelated file symbols
assert snap_reasons[0] == "opticalChineseLineSpacing", f"expected top trigger opticalChineseLineSpacing, got {snap_reasons}"
PY

LIST1="$(cd "$FIX1" && bash "$RUNNER" --base main --list)"
grep -Fq "ReaderPodSnapshotTests" <<< "$LIST1" || fail "Scenario 1 --list missing ReaderPodSnapshotTests"
grep -Fq "opticalChineseLineSpacing" <<< "$LIST1" || fail "Scenario 1 --list missing opticalChineseLineSpacing trigger"
grep -Fq -- "-only-testing:ReaderPodAppTests/ReaderPodSnapshotTests" <<< "$LIST1" || fail "Scenario 1 --list missing -only-testing flag"

# Also verify real-repo --files invocation on ReaderModels.swift
JSON1_REAL="$(bash "$RUNNER" --files ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift --json)"
python3 - "$JSON1_REAL" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "ReaderPodSnapshotTests" in d["app_tests"], d["app_tests"]
assert "TextKit2NativeReaderTests" in d["app_tests"], d["app_tests"]
PY
pass "Scenario 1: opticalChineseLineSpacing diff in ReaderModels.swift selects ReaderPodSnapshotTests with trigger provenance"

# ---------------------------------------------------------------------------
# Scenario 2: Modifying TextKit2ParagraphView.swift MUST select TextKit2NativeReaderTests
# ---------------------------------------------------------------------------
FIX2="$TMP_ROOT/scenario2"
make_fixture_repo "$FIX2"

# Modify inside struct TextKit2ParagraphView (NOT inside extension ReaderAppearanceSettings)
# to verify both top-level file symbol + bounded 1-hop caller detection select TextKit2NativeReaderTests.
python3 - "$FIX2/ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()
marker = "func makeCoordinator() -> Coordinator {"
assert marker in text, "makeCoordinator marker not found"
text = text.replace(marker, marker + "\n        let _ = TextKit2LayoutCache.shared", 1)
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY

git -C "$FIX2" commit -am "modify TextKit2ParagraphView" >/dev/null
JSON2="$(cd "$FIX2" && bash "$RUNNER" --base HEAD~1 --json)"
python3 - "$JSON2" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift" in d["changed_files"], d["changed_files"]
assert "TextKit2ParagraphView" in d["symbols"], d["symbols"]
assert "TextKit2NativeReaderTests" in d["app_tests"], f"missing TextKit2NativeReaderTests in {d['app_tests']}"
assert "-only-testing:ReaderPodAppTests/TextKit2NativeReaderTests" in d["xcodebuild_args"], d["xcodebuild_args"]
PY

JSON2_FILES="$(bash "$RUNNER" --files ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift --json)"
python3 - "$JSON2_FILES" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "TextKit2NativeReaderTests" in d["app_tests"], d["app_tests"]
PY
pass "Scenario 2: TextKit2ParagraphView.swift modification selects TextKit2NativeReaderTests (git diff & --files)"

# ---------------------------------------------------------------------------
# Scenario 3: Modifying FeedURLValidator.swift MUST select FeedURLValidatorTests
#             + BugfixInvariantsPropertyTests
# ---------------------------------------------------------------------------
FIX3="$TMP_ROOT/scenario3"
make_fixture_repo "$FIX3"

python3 - "$FIX3/ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FeedURLValidator.swift" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()
marker = "public static func isRssHubScheme(_ raw: String) -> Bool {"
assert marker in text
text = text.replace(marker, marker + "\n        // tweak scheme normalization", 1)
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY

JSON3="$(cd "$FIX3" && bash "$RUNNER" --base main --json)"
python3 - "$JSON3" <<'PY'
import json, re, sys
d = json.loads(sys.argv[1])
assert "FeedURLValidator" in d["symbols"], d["symbols"]
assert "FeedURLValidatorTests" in d["core_tests"], d["core_tests"]
assert "BugfixInvariantsPropertyTests" in d["core_tests"], d["core_tests"]
# Verify generated SwiftPM filter matches both test suites cleanly
flt = re.compile(d["core_filter"])
assert flt.search("ReaderPodCoreTests.FeedURLValidatorTests/validatesStandardHttpFeeds()")
assert flt.search("ReaderPodCoreTests.BugfixInvariantsPropertyTests/feedURLValidatorNormalizationIsIdempotent()")
PY

JSON3_FILES="$(bash "$RUNNER" --files ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FeedURLValidator.swift --json)"
python3 - "$JSON3_FILES" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "FeedURLValidatorTests" in d["core_tests"], d["core_tests"]
assert "BugfixInvariantsPropertyTests" in d["core_tests"], d["core_tests"]
PY
pass "Scenario 3: FeedURLValidator.swift selects FeedURLValidatorTests + BugfixInvariantsPropertyTests"

# ---------------------------------------------------------------------------
# Scenario 4: Modifying a non-iOS file (README.md) selects 0 iOS tests (exit 0)
# ---------------------------------------------------------------------------
FIX4="$TMP_ROOT/scenario4"
make_fixture_repo "$FIX4"
printf '\n<!-- test doc touch -->\n' >> "$FIX4/README.md"

JSON4="$(cd "$FIX4" && bash "$RUNNER" --base main --json)"
python3 - "$JSON4" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["changed_files"] == ["README.md"], d["changed_files"]
assert d["symbols"] == [], d["symbols"]
assert d["core_tests"] == [], d["core_tests"]
assert d["app_tests"] == [], d["app_tests"]
assert d["xcodebuild_args"] == [], d["xcodebuild_args"]
PY

# Also verify --run exits 0 cleanly when 0 tests are affected
RUN4="$(cd "$FIX4" && bash "$RUNNER" --base main --run)"
grep -Fq "No affected iOS tests found" <<< "$RUN4" || fail "Scenario 4 --run did not report clean no-op"
pass "Scenario 4: Non-iOS change (README.md) selects 0 iOS tests and exits 0 cleanly"

# ---------------------------------------------------------------------------
# Scenario 5: --json schema contract validation
# ---------------------------------------------------------------------------
python3 - "$JSON1" "$JSON2" "$JSON3" "$JSON4" "$JSON1_REAL" <<'PY'
import json, sys
required_list_keys = ("changed_files", "symbols", "core_tests", "app_tests", "xcodebuild_args")
for idx, raw in enumerate(sys.argv[1:], 1):
    obj = json.loads(raw)
    assert isinstance(obj, dict), f"payload {idx} is not a JSON object"
    for key in required_list_keys:
        assert key in obj, f"payload {idx} missing required key {key}"
        assert isinstance(obj[key], list), f"payload {idx}.{key} must be a list"
        assert all(isinstance(x, str) for x in obj[key]), f"payload {idx}.{key} must contain only strings"
        assert len(obj[key]) == len(set(obj[key])), f"payload {idx}.{key} contains duplicates"
    expected_flags = [f"-only-testing:ReaderPodAppTests/{t}" for t in obj["app_tests"]]
    assert obj["xcodebuild_args"] == expected_flags, f"payload {idx} xcodebuild_args mismatch"
PY
pass "Scenario 5: --json produces valid deduplicated JSON matching exact required schema"

# ---------------------------------------------------------------------------
# Scenario 6: Direct test-file modification (XCTestCase, @Suite, top-level @Test)
#             + noise-token suppression
# ---------------------------------------------------------------------------
FIX6="$TMP_ROOT/scenario6"
make_fixture_repo "$FIX6"

# 6a. Directly edit Swift Testing @Suite test file
printf '\n// touch suite test file\n' >> "$FIX6/ios/Tests/DiscoverFreshnessAndSignalHygieneTests.swift"
JSON6A="$(cd "$FIX6" && bash "$RUNNER" --base main --json)"
python3 - "$JSON6A" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["app_tests"] == ["DiscoverFreshnessAndSignalHygieneTests"], d["app_tests"]
assert d["core_tests"] == [], d["core_tests"]
PY

# 6b. Directly edit top-level @Test func file in ReaderPodCoreTests
git -C "$FIX6" checkout -- ios/Tests/DiscoverFreshnessAndSignalHygieneTests.swift
printf '\n// touch top-level @Test file\n' >> "$FIX6/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/AccountOnboardingTests.swift"
JSON6B="$(cd "$FIX6" && bash "$RUNNER" --base main --json)"
python3 - "$JSON6B" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert "reinstallAndAccountSwitchUseOnlyTheCurrentCloudOnboardingRecord" in d["core_tests"], d["core_tests"]
assert "returningReaderOpensImmediatelyWhileCloudRefreshesOnlyForTheVerifiedSession" in d["core_tests"], d["core_tests"]
assert "cachedOnboardingCannotMaskAnExplicitAuthorizationRejection" in d["core_tests"], d["core_tests"]
assert d["app_tests"] == [], d["app_tests"]
PY

# 6c. Noise-token suppression on generic Swift identifiers
git -C "$FIX6" checkout -- ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/AccountOnboardingTests.swift
cat > "$FIX6/ios/Apps/ReaderPodApp/Features/Reader/ScratchHelper.swift" <<'SWIFT'
import SwiftUI

private struct InternalBox {
    let body: String = ""
    let view: Int = 0
    let text: String = ""
    let name: String = ""
    let size: CGFloat = 0
    let value: Int = 1
    let state: Bool = false
    let error: String = ""
    let result: Int = 0
    let index: Int = 0
    let count: Int = 0
    let items: [String] = []
    let width: CGFloat = 0
    let height: CGFloat = 0
    let color: Color = .primary
    let style: Int = 0
    let title: String = ""
    let label: String = ""
    let frame: CGRect = .zero
}
SWIFT
JSON6C="$(cd "$FIX6" && bash "$RUNNER" --base main --json)"
python3 - "$JSON6C" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
noisy = {"body", "view", "init", "data", "text", "name", "size", "self", "type", "value",
         "state", "error", "result", "index", "count", "items", "width", "height", "color",
         "style", "title", "label", "frame"}
leaked = noisy & set(d["symbols"])
assert not leaked, f"noisy tokens leaked into symbols: {leaked}"
assert d["core_tests"] == [] and d["app_tests"] == [], f"unexpected test hits from noise-only file: {d}"
PY
pass "Scenario 6: Direct test edits (@Suite & top-level @Test) and noise-token filtering verified"

# ---------------------------------------------------------------------------
# Scenario 7: --run invokes readerpod-xcodebuild.sh with exact flags & fails closed
# ---------------------------------------------------------------------------
FIX7="$TMP_ROOT/scenario7"
make_fixture_repo "$FIX7"
mkdir -p "$FIX7/scripts"
cat > "$FIX7/scripts/readerpod-xcodebuild.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "${MOCK_XCODEBUILD_ARGS_FILE}"
exit "${MOCK_XCODEBUILD_EXIT:-0}"
EOF
chmod +x "$FIX7/scripts/readerpod-xcodebuild.sh"

printf '\n// trigger StarterPackTests\n' >> "$FIX7/ios/Tests/StarterPackTests.swift"
ARGS_LOG="$TMP_ROOT/mock-xcodebuild-args.txt"

MOCK_XCODEBUILD_ARGS_FILE="$ARGS_LOG" MOCK_XCODEBUILD_EXIT=0 \
  bash -c 'cd "$1" && bash "$2" --base main --sim-udid TEST-SIM-UDID-123 --run' _ "$FIX7" "$RUNNER" >/dev/null

python3 - "$ARGS_LOG" <<'PY'
import sys
args = [line.strip() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
expected = [
    "-scheme",
    "ReaderPodApp",
    "-destination",
    "platform=iOS Simulator,id=TEST-SIM-UDID-123",
    "-only-testing:ReaderPodAppTests/StarterPackTests",
    "test",
]
assert args == expected, f"unexpected xcodebuild args: {args}"
PY

# Verify fail-closed when xcodebuild returns non-zero
set +e
MOCK_XCODEBUILD_ARGS_FILE="$ARGS_LOG" MOCK_XCODEBUILD_EXIT=65 \
  bash -c 'cd "$1" && bash "$2" --base main --sim-udid TEST-SIM-UDID-123 --run' _ "$FIX7" "$RUNNER" >/dev/null 2>&1
FAIL_CODE=$?
set -e
[[ "$FAIL_CODE" -eq 65 ]] || fail "Scenario 7 expected exit 65 on xcodebuild failure, got $FAIL_CODE"

# Verify CLI validation fails closed on bad flags / unknown base ref
set +e
bash "$RUNNER" --unknown-flag >/dev/null 2>&1; BAD_FLAG=$?
bash "$RUNNER" --json --run >/dev/null 2>&1; BAD_COMBO=$?
bash "$RUNNER" --base nonexistent-ref-999999 --list >/dev/null 2>&1; BAD_REF=$?
set -e
[[ "$BAD_FLAG" -ne 0 && "$BAD_COMBO" -ne 0 && "$BAD_REF" -ne 0 ]] || fail "CLI validation failed to reject invalid options"
pass "Scenario 7: --run wrapper invocation, fail-closed exit propagation, and CLI validation verified"

printf '\nALL %d SELF-TESTS PASSED.\n' "$PASS_COUNT"
