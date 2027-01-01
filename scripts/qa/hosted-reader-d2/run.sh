#!/usr/bin/env bash
set -euo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { echo "Modern Bash is required for unchanged Apple gates"; exit 2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
qa_root="$(cd "$here/../../.." && pwd)"
target="$qa_root/target"
case "${QA_TARGET:-}:${QA_REVISION:-}" in
  1100:bea2f699024bd55b9e42cca770fcfd366b62d456)
    expected_revision=bea2f699024bd55b9e42cca770fcfd366b62d456
    app_tests=(
      AudioAdmissionPresentationTests/testNoUpgradeForAuthoritativeNoHigherTierOrUnknownAccount
      AudioAdmissionPresentationTests/testExplicitHigherTierDenialRetainsPlanAction
      AudioAdmissionPresentationTests/testStoppedTrialFrontierPreviewIdentifiesTrialAllowance
      AudioAdmissionPresentationTests/testFrontierQuotaOffersExistingStandardChoiceForEligibleTrialAndPro
      AudioAdmissionPresentationTests/testAuthenticationAndMembershipActionsAreNotCheckout
    )
    ;;
  *) echo "Unapproved QA target/revision"; exit 2 ;;
esac

# Never execute this supplemental task on the user's machine or an alternate ref.
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS &&
   "${GITHUB_REPOSITORY:-}" == alexj11324/readerPod &&
   "${GITHUB_REF:-}" == refs/heads/qa/readerpod-audio-d2-bea2f69-20270101 &&
   "${GITHUB_EVENT_NAME:-}" == push ]] || { echo "Hosted QA context required"; exit 2; }
test "$(uname -m)" = arm64
cd "$target"
test "$(git rev-parse HEAD)" = "$expected_revision"
git diff --exit-code HEAD
source_scope=(ios/Apps ios/Tests ios/UITests ios/Packages ios/project.yml ios/TestPlans ios/Config)
test -z "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")"
# Verify the original graph before any test-only file is introduced.
(cd ios && xcodegen generate)
git diff --exit-code HEAD
project=ios/ReaderPod.xcodeproj/project.pbxproj
lock=ios/Packages/ReaderPodCore/Package.resolved
plan=ios/TestPlans/RuntimeAPI.xctestplan
hashfile() { shasum -a 256 "$1" | awk '{print $1}'; }
test "$(hashfile "$project")" = 9f2565b1428d433478ec2aade99b5194daf80827333a9a660bfd32ab3d9212a3
test "$(hashfile "$lock")" = 47403b049bdc144e7fc803f5f6541668c1447aafd19736709083c9ca950f14d8
test "$(hashfile "$plan")" = 248fdb5503694dd607c5aa65b56af96a0acfe75e662c54fab6fcbf192259601e
mkdir -p build
identity="$target/build/HostedReaderD2-identity.txt"
{
  printf 'qa_revision=%s\n' "$(git -C "$qa_root" rev-parse HEAD)"
  printf 'test_target_revision=%s\ntest_target_tree=%s\n' "$(git rev-parse HEAD)" "$(git rev-parse HEAD^{tree})"
  command -v bash
  bash --version
  xcodebuild -version
} | tee "$identity"

# Existing app source/test files stay byte-identical. Add just one independent
# test-only file to the ephemeral hosted unit test target.
proof=ios/Tests/HostedD2RuntimeProofTests.swift
test ! -e "$proof"
cp "$here/HostedD2RuntimeProofTests.swift" "$proof"
git diff --exit-code HEAD
test "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")" = "?? $proof"
shasum -a 256 "$proof" | tee -a "$identity"
app_tests+=(HostedD2RuntimeProofTests/testActualIPadSimplifiedChineseAndAX3 HostedD2RuntimeProofTests/testAudioAdmissionNativeAlertsActualChinese)

# Apple test-plan Application Language/Region are applied when building the
# xctestrun, not only when consuming a bundle whose plan already says en/US.
# Change exactly these two fields on the *ephemeral* checkout, not either PR.
python3 - "$plan" <<'PYPLAN'
from pathlib import Path
import sys
p=Path(sys.argv[1])
raw=p.read_bytes()
for old,new in (
    (b'"language": "en"', b'"language": "zh-Hans"'),
    (b'"region": "US"', b'"region": "CN"'),
):
    assert raw.count(old)==1, "Unexpected original test plan"
    raw=raw.replace(old,new)
p.write_bytes(raw)
PYPLAN
test "$(hashfile "$plan")" = 55e80feecbde9f05e333188c8bd388ffddaeee5d9a61a8faf3f73a9b3d48433d
test "$(git diff --name-only HEAD)" = "$plan"
git diff HEAD -- "$plan" | tee -a "$identity"

bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild
bash scripts/verify-apple-gates.sh --self-test
bash scripts/ios-architecture-guard.sh

# Existing provisioned iPad only: no device creation, no other booted device,
# and no fallback to phone or physical hardware. Verify actual UI settings.
SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json,re,sys
choices=[]
for runtime, rows in json.load(sys.stdin)["devices"].items():
    if "iOS-" not in runtime: continue
    version=tuple(int(x) for x in re.findall(r"[0-9]+", runtime))
    for item in rows:
        if item.get("isAvailable") and item["name"].startswith("iPad"):
            choices.append((version,item["name"],item["udid"]))
if not choices: raise SystemExit("No available iPad Simulator")
print(sorted(choices,reverse=True)[0][2])
')"
xcrun simctl list devices booted -j | python3 -c '
import json,sys
rows=[v for values in json.load(sys.stdin)["devices"].values() for v in values]
if any(v["state"]=="Booted" and v["udid"]!=sys.argv[1] for v in rows):
    raise SystemExit("Unexpected other booted simulator")
' "$SIM_UDID"
if ! xcrun simctl list devices booted -j | python3 -c '
import json,sys
r=[v for vals in json.load(sys.stdin)["devices"].values() for v in vals]
raise SystemExit(0 if any(v["udid"]==sys.argv[1] and v["state"]=="Booted" for v in r) else 1)
' "$SIM_UDID"; then
  xcrun simctl boot "$SIM_UDID"
fi
xcrun simctl bootstatus "$SIM_UDID" -b
xcrun simctl ui "$SIM_UDID" appearance dark
xcrun simctl ui "$SIM_UDID" content_size accessibility-extra-large
test "$(xcrun simctl ui "$SIM_UDID" appearance)" = dark
test "$(xcrun simctl ui "$SIM_UDID" content_size)" = accessibility-extra-large
xcrun simctl list devices booted -j | python3 -c '
import json,sys
for runtime, rows in json.load(sys.stdin)["devices"].items():
    for item in rows:
        if item["udid"]==sys.argv[1] and item["state"]=="Booted" and item["name"].startswith("iPad"):
            print("simulator="+item["name"],"runtime="+runtime,"appearance=dark","contentSize=accessibility-extra-large")
            raise SystemExit(0)
raise SystemExit("Unexpected native destination")
' "$SIM_UDID" | tee -a "$identity"

# Stock CI project generation/Swift 6 checks; build once on the hosted runner.
cd ios
xcodegen generate
# Exact four additions independently generated from frozen #1100 by XcodeGen 2.49.0:
# one proof file reference, one build file, one Tests group entry, and one
# ReaderPodAppTests Sources entry. This full hash includes every project byte.
test "$(hashfile ../"$project")" = e682c32d39c32038955ab0ba7ef6436d8f239387dccbd1912ff3600bcfabd38c
test "$(git diff --name-only HEAD)" = "$(printf '%s\n%s' "$project" "$plan")"
shasum -a 256 ../"$project" | tee -a "$identity"
for plist in Apps/{ReaderPodApp,ShareExtension}/Info.plist; do
  test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = '$(MARKETING_VERSION)'
  test "$(plutil -extract CFBundleVersion raw "$plist")" = '$(CURRENT_PROJECT_VERSION)'
done
tmp_app="$(mktemp)"; tmp_ext="$(mktemp)"; tmp_help="$(mktemp)"
trap 'rm -f "$tmp_app" "$tmp_ext" "$tmp_help"' EXIT
xcodebuild -project ReaderPod.xcodeproj -scheme ReaderPodApp -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$target/.ci-derived-data" \
  -clonedSourcePackagesDirPath .spm-cache -showBuildSettings > "$tmp_app"
grep -Fq 'SWIFT_VERSION = 6.0' "$tmp_app"
grep -Fq 'SWIFT_STRICT_CONCURRENCY = complete' "$tmp_app"
grep -Fq 'SWIFT_TREAT_WARNINGS_AS_ERRORS = YES' "$tmp_app"
xcodebuild -project ReaderPod.xcodeproj -target ShareExtension -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -clonedSourcePackagesDirPath .spm-cache \
  -showBuildSettings > "$tmp_ext"
grep -Fq 'APPLICATION_EXTENSION_API_ONLY = YES' "$tmp_ext"
# The stock build settings command may already resolve the real graph. Do
  # not publish complete build-settings dumps (they can contain environment).
  # Extract only Xcode's bounded dependency graph blocks. If absent, use one
  # normal native resolver invocation before the expensive compilation.
  graph_log="$target/build/HostedReaderD2-prebuild-graph.log"
  extract_app_graph(){
    python3 - "$1" "$2" "$graph_log" <<'PYGRAPH'
from pathlib import Path
import re
import sys
app, ext, out = map(Path,sys.argv[1:])
blocks = []
for path in (app,ext):
    for block in path.read_text(errors="replace").split("Resolved source packages:\n")[1:]:
        rows=[]
        for line in block.splitlines():
            if not line.strip():
                if rows: break
                continue
            if len(line)>500 or len(rows)>=20: raise SystemExit("Unexpected graph shape")
            if not (re.fullmatch(r"  [^:]+: https://github\.com/[^ @]+ @ [0-9.]+", line)
                    or re.fullmatch(r"  ReaderPodCore: /[^\n]+/ios/Packages/ReaderPodCore", line)):
                raise SystemExit("Unexpected graph row")
            rows.append(line)
        if rows: blocks.append("Resolved source packages:\n"+"\n".join(rows)+"\n\n")
out.write_text("".join(blocks))
PYGRAPH
  }
  extract_app_graph "$tmp_app" "$tmp_ext"
  if ! grep -Fq 'Resolved source packages:' "$graph_log"; then
    # Documented native dependency resolver, once; the standard cache and
    # unchanged scheme/project are used. Do not retry failed resolution.
    xcodebuild -resolvePackageDependencies -project ReaderPod.xcodeproj -scheme ReaderPodApp \
      -clonedSourcePackagesDirPath .spm-cache > "$tmp_app" 2>&1 || {
        echo 'Native package resolution failed (raw settings not published)'; exit 1;
      }
    extract_app_graph "$tmp_app" /dev/null
  fi
cd "$target"
expected_lock="$here/expected-app-lock.json"
test "$(hashfile "$expected_lock")" = fb584f2ca71b9e47e751b83b4b7753c078be52ace1baf569dc4dcff36b3b9365
test "$(hashfile "$here/observed-app-lock.json")" = 01cc70e16097de7b07ba69873be2b15a56411a8a6fdc6fbdbab227851bfbe4f5
record_app_inputs() {
  local stage="$1"
  {
    printf 'stage=%s\n' "$stage"
    shasum -a 256 "$project" "$lock" "$plan"
    printf 'tracked_changed_names:\n'
    git diff --name-only HEAD
    printf 'tracked_project_lock_plan_diff:\n'
    git diff HEAD -- "$project" "$lock" "$plan" | python3 -c 'import sys; data=sys.stdin.buffer.read(); sys.stdout.buffer.write(data[:65536]); print("\n[diff truncated; exact guard remains]" if len(data)>65536 else "")'
  } | tee "$target/build/HostedReaderD2-$stage-inputs.txt" | tee -a "$identity"
}
verify_exact_generated_inputs() {
  local stage="$1" actual_lock changed
  record_app_inputs "$stage"
  test "$(hashfile "$project")" = e682c32d39c32038955ab0ba7ef6436d8f239387dccbd1912ff3600bcfabd38c
  test "$(hashfile "$plan")" = 55e80feecbde9f05e333188c8bd388ffddaeee5d9a61a8faf3f73a9b3d48433d
  actual_lock="$(hashfile "$lock")"
  changed="$(git diff --name-only HEAD)"
  if [[ "$stage" == prebuild && "$actual_lock" == 47403b049bdc144e7fc803f5f6541668c1447aafd19736709083c9ca950f14d8 ]]; then
    test "$changed" = "$(printf '%s\n%s' "$project" "$plan")"
  else
    # The only two complete observed normalized results differ in originHash
    # and the GitHub swift-cmark .git suffix; all actual 12 commits still match.
    [[ "$actual_lock" == fb584f2ca71b9e47e751b83b4b7753c078be52ace1baf569dc4dcff36b3b9365 ||
       "$actual_lock" == 01cc70e16097de7b07ba69873be2b15a56411a8a6fdc6fbdbab227851bfbe4f5 ]]
    test "$changed" = "$(printf '%s\n%s\n%s' "$lock" "$project" "$plan")"
  fi
  test "$(git ls-files --others --exclude-standard -- "${source_scope[@]}")" = "$proof"
  cmp "$proof" "$here/HostedD2RuntimeProofTests.swift"
}
record_app_inputs prebuild-observed
python3 "$here/verify-resolved-graph.py" "$expected_lock" "$graph_log" "$target/ios/Packages/ReaderPodCore" "$target/ios/.spm-cache/checkouts" | tee -a "$identity"
verify_exact_generated_inputs prebuild
cd ios
mkdir -p "$target/.ci-xcode-cas"
xcodebuild build-for-testing -project ReaderPod.xcodeproj -scheme ReaderPodApp \
  -testPlan RuntimeAPI -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$target/.ci-derived-data" -clonedSourcePackagesDirPath .spm-cache \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$target/.ci-xcode-cas" COMPILATION_CACHE_LIMIT_SIZE=2G \
  CODE_SIGNING_ALLOWED=NO CLERK_PUBLISHABLE_KEY= REVENUECAT_PUBLIC_API_KEY= \
  POSTHOG_PROJECT_TOKEN= API_BASE_URL= 2>&1 | tee "$target/build/HostedReaderD2-build.log"
cd "$target"
# Fail closed on exact generated input and actual graph after compilation.
record_app_inputs postbuild-observed
python3 "$here/verify-resolved-graph.py" "$expected_lock" "$target/build/HostedReaderD2-build.log" "$target/ios/Packages/ReaderPodCore" "$target/ios/.spm-cache/checkouts" | tee -a "$identity"
verify_exact_generated_inputs postbuild
git diff HEAD -- "$lock" "$project" "$plan" | tee "$target/build/HostedReaderD2-build-input-diff.txt"
# Read the actual generated Xcode FormatVersion2 run and use the very same
# file with Apple's documented test-without-building -xctestrun invocation.
test_run="$(python3 "$here/verify-generated-locale.py" "$target/.ci-derived-data/Build/Products" "$target/build/HostedReaderD2-locale-receipt.json")"
test -f "$test_run"
test_run_hash="$(hashfile "$test_run")"
shasum -a 256 "$test_run" | tee -a "$identity"
cat "$target/build/HostedReaderD2-locale-receipt.json" | tee -a "$identity"
# No retries. Verify actual native host locale in the supplemental proof.
xcodebuild -help > "$tmp_help" 2>&1 || true
grep -Fq -- '-testLanguage' "$tmp_help"
grep -Fq -- '-testRegion' "$tmp_help"
tpc=()
if grep -Fq 'enableThreadPerformanceChecker' "$tmp_help"; then tpc=(-enableThreadPerformanceChecker YES); fi
filters=()
for name in "${app_tests[@]}"; do filters+=("-only-testing:ReaderPodAppTests/$name"); done
test_status=0
xcodebuild test-without-building -xctestrun "$test_run" \
  -destination "platform=iOS Simulator,id=$SIM_UDID" \
  -testLanguage zh-Hans -testRegion CN -parallel-testing-enabled NO \
  "${filters[@]}" "${tpc[@]+"${tpc[@]}"}" \
  -resultBundlePath "$target/build/HostedReaderD2.xcresult" \
  2>&1 | tee "$target/build/HostedReaderD2.log" || test_status=$?
# Audit the real result/log even when XCTest itself returned a failing status.
gate_status=0
bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild \
  --require-xcresult build/HostedReaderD2.xcresult --require-clean-runtime-log build/HostedReaderD2.log || gate_status=$?
printf 'native_test_exit=%s\nposttest_apple_gate_exit=%s\n' "$test_status" "$gate_status" | tee -a "$identity"
verify_exact_generated_inputs posttest
test "$(hashfile "$test_run")" = "$test_run_hash"
test "$gate_status" = 0
test "$test_status" = 0
xcrun xcresulttool get test-results summary --path build/HostedReaderD2.xcresult > build/HostedReaderD2-summary.json
xcrun xcresulttool get test-results tests --path build/HostedReaderD2.xcresult > build/HostedReaderD2-tests.json
python3 scripts/verify-focused-tests.py "${app_tests[@]}" < build/HostedReaderD2-tests.json
grep -Fq 'HostedD2ActualRuntimeIdentity:' build/HostedReaderD2.log
test "$(grep -c 'AudioAdmissionNativeAlertReceipt:' build/HostedReaderD2.log)" = 8

verify_exact_generated_inputs posttest
