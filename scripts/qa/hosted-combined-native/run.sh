#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == preflight ]] || (( BASH_VERSINFO[0] >= 4 )) || { echo 'Modern Bash required'; exit 2; }
root="$(git rev-parse --show-toplevel)"
cd "$root"
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS &&
   "${GITHUB_REPOSITORY:-}" == alexj11324/readerPod &&
   "${GITHUB_REF:-}" == refs/heads/qa/readerpod-combined-correction-inputs-20270101 &&
   "${GITHUB_EVENT_NAME:-}" == push && "$(uname -m)" == arm64 ]] || exit 2
# This fast-forward QA-only revision retains both previously reviewed
# QA parent and the original immutable business/source parent.
source_revision=77607fe98633d32095d14d591496abc69a35acf5
test "$(git rev-parse HEAD^)" = e5cbb8c1014e3d7c830e40a0b612c096a8d33642
test "$(git rev-parse HEAD^^)" = "$source_revision"
test "$(git rev-parse "$source_revision^{tree}")" = a171e504f75885c42b65babcd5bbc1e68f015d01
git diff --exit-code HEAD
source_scope=(ios/Apps ios/Tests ios/UITests ios/Packages ios/project.yml ios/TestPlans ios/Config)
if [[ "${1:-}" == preflight ]]; then
  test -z "$(git status --porcelain --untracked-files=all)"
elif [[ "${1:-}" == app ]]; then
  # Only the exact restore-only cache root is allowed before building.
  # Normal status collapses that one directory; tracked diff is already
  # checked globally, and all source paths must still be wholly pristine.
  state="$(git status --porcelain --untracked-files=normal)"
  [[ -z "$state" || "$state" == '?? ios/.spm-cache/' ]] || {
    printf 'Unexpected checkout status: %s\n' "$state"; exit 1;
  }
  test -z "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")"
  printf 'Verified checkout before build; restored cache root=%s\n' "${state:-none}"
else
  exit 2
fi
expected_qa="$(printf '%s\n' .github/workflows/readerpod-hosted-combined-native-qa.yml scripts/qa/hosted-combined-native/{README.md,expected-app-lock.json,observed-app-lock.json,run.sh,verify-app-graph.py,verify-core-graph.py})"
test "$(git diff --name-only "$source_revision" HEAD)" = "$expected_qa"
hashfile(){ shasum -a 256 "$1" | awk '{print $1}'; }
project=ios/ReaderPod.xcodeproj/project.pbxproj
lock=ios/Packages/ReaderPodCore/Package.resolved
test "$(hashfile "$project")" = 9f2565b1428d433478ec2aade99b5194daf80827333a9a660bfd32ab3d9212a3
test "$(hashfile "$lock")" = 47403b049bdc144e7fc803f5f6541668c1447aafd19736709083c9ca950f14d8
test "$(hashfile ios/Packages/ReaderPodCore/Package.swift)" = b573d653d46cc35a50141b102990568a85e57380e131c63eea573b27c4380f44
if [[ "${1:-}" == preflight ]]; then
  printf 'Exact source checkout pristine before cache restore: %s\n' "$(git rev-parse HEAD)"
  exit 0
fi
mkdir -p build
identity="$root/build/CombinedNative-${1:-invalid}-identity.txt"
{
  git show --no-patch --format='qa_revision=%H%nqa_tree=%T'
  git show --no-patch --format='combined_source=%H%ncombined_tree=%T' "$source_revision"
  swift --version
  xcodebuild -version
  shasum -a 256 "$project" "$lock"
} | tee "$identity"
bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild
bash scripts/verify-apple-gates.sh --self-test
bash scripts/ios-architecture-guard.sh

case "${1:-}" in
core)
  cd ios/Packages/ReaderPodCore
  # Exact existing required full Core TSan commands (no filter/retries).
  swift build --build-tests --sanitize=thread 2>&1 | tee "$root/build/CombinedNative-core-build.log"
  BUNDLE="$(swift build --show-bin-path --sanitize=thread)/ReaderPodCore_ReaderPodCore.bundle"
  if [ -f "$BUNDLE/Localizable.xcstrings" ]; then
    xcrun xcstringstool compile Sources/ReaderPodCore/Resources/Localizable.xcstrings --output-directory "$BUNDLE"
  fi
  swift test --sanitize=thread --skip-build 2>&1 | tee "$root/build/CombinedNative-core-test.log"
  cd "$root"
  git show HEAD:"$lock" >build/CombinedNative-core-original-lock.json
  python3 scripts/qa/hosted-combined-native/verify-core-graph.py build/CombinedNative-core-original-lock.json "$lock" ios/Packages/ReaderPodCore/.build/checkouts | tee -a "$identity"
  test "$(hashfile "$project")" = 9f2565b1428d433478ec2aade99b5194daf80827333a9a660bfd32ab3d9212a3
  changed="$(git diff --name-only HEAD)"
  [[ -z "$changed" || "$changed" == "$lock" ]]
  git diff HEAD -- "$lock" >build/CombinedNative-core-lock-diff.txt
  grep -Eq 'Test run with [1-9][0-9]* tests.*passed|Executed [1-9][0-9]* tests, with 0 failures' build/CombinedNative-core-test.log
  if grep -Eiq 'WARNING: ThreadSanitizer|SUMMARY: ThreadSanitizer|Test run with .*failed|Executed [0-9]+ tests, with [1-9][0-9]* failures' build/CombinedNative-core-test.log; then exit 1; fi
  ;;
app)
  (cd ios && xcodegen generate)
  git diff --exit-code HEAD
  # Only the standard existing native graph output may differ after build.
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json,re,sys
choices=[]
for runtime, rows in json.load(sys.stdin)["devices"].items():
    if "iOS-" not in runtime: continue
    version=tuple(int(x) for x in re.findall(r"[0-9]+",runtime))
    for item in rows:
        if item.get("isAvailable") and item["name"].startswith("iPhone"):
            choices.append((version,item["name"],item["udid"]))
if not choices: raise SystemExit("No available iPhone Simulator")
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
' "$SIM_UDID"; then xcrun simctl boot "$SIM_UDID"; fi
  xcrun simctl bootstatus "$SIM_UDID" -b
  xcrun simctl list devices booted -j | python3 -c '
import json,sys
for runtime, rows in json.load(sys.stdin)["devices"].items():
    for row in rows:
        if row["udid"]==sys.argv[1] and row["state"]=="Booted" and row["name"].startswith("iPhone"):
            print("simulator="+row["name"],"runtime="+runtime)
            raise SystemExit(0)
raise SystemExit("Unexpected native destination")
' "$SIM_UDID" | tee -a "$identity"
  cd ios
  for plist in Apps/{ReaderPodApp,ShareExtension}/Info.plist; do
    test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = '$(MARKETING_VERSION)'
    test "$(plutil -extract CFBundleVersion raw "$plist")" = '$(CURRENT_PROJECT_VERSION)'
  done
  tmp_app="$(mktemp)"; tmp_ext="$(mktemp)"; tmp_help="$(mktemp)"
  trap 'rm -f "$tmp_app" "$tmp_ext" "$tmp_help"' EXIT
  xcodebuild -project ReaderPod.xcodeproj -scheme ReaderPodApp -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$root/.ci-derived-data" \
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
  graph_log="$root/build/CombinedNative-app-prebuild-graph.log"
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
  cd "$root"
  expected_lock="$root/scripts/qa/hosted-combined-native/expected-app-lock.json"
  observed_lock="$root/scripts/qa/hosted-combined-native/observed-app-lock.json"
  expected_hash=fb584f2ca71b9e47e751b83b4b7753c078be52ace1baf569dc4dcff36b3b9365
  observed_hash=01cc70e16097de7b07ba69873be2b15a56411a8a6fdc6fbdbab227851bfbe4f5
  test "$(hashfile "$expected_lock")" = "$expected_hash"
  test "$(hashfile "$observed_lock")" = "$observed_hash"
  # Select the corresponding whole-file pinned observation. If an unknown
  # actual state occurs, retain diagnostics against the known baseline graph;
  # the strict hash guard still rejects that unrecognized lock.
  graph_lock(){
    if [[ "$(hashfile "$lock")" == "$observed_hash" ]]; then
      printf '%s\n' "$observed_lock"
    else
      printf '%s\n' "$expected_lock"
    fi
  }
  # Always retain the limited, exact input evidence BEFORE any assertion.
  record_app_inputs(){
    local stage="$1"
    {
      printf 'stage=%s\n' "$stage"
      shasum -a 256 "$project" "$lock"
      printf 'tracked_changed_names:\n'
      git diff --name-only HEAD
      printf 'tracked_project_and_lock_diff:\n'
      # Bound diagnostic output, even if an unexpected generated file changed.
      git diff HEAD -- "$project" "$lock" | python3 -c 'import sys; data=sys.stdin.buffer.read(); sys.stdout.buffer.write(data[:65536]); print("\n[diff truncated; exact guard remains]" if len(data)>65536 else "")'
    } | tee "$root/build/CombinedNative-app-$stage-inputs.txt" | tee -a "$identity"
  }
  verify_app_inputs(){
    local stage="$1" actual_lock changed
    record_app_inputs "$stage"
    test "$(hashfile "$project")" = 9f2565b1428d433478ec2aade99b5194daf80827333a9a660bfd32ab3d9212a3 || {
      echo "input_guard_failed: project_hash ($stage)"; return 1;
    }
    actual_lock="$(hashfile "$lock")"
    changed="$(git diff --name-only HEAD)"
    if [[ "$stage" == prebuild && "$actual_lock" == 47403b049bdc144e7fc803f5f6541668c1447aafd19736709083c9ca950f14d8 ]]; then
      # A showBuildSettings/resolver may not yet rewrite the tracked lock.
      # Allow ONLY byte-identical original as a transitional prebuild state.
      test -z "$changed" || { echo 'input_guard_failed: prebuild original lock but tracked diff'; return 1; }
    else
      [[ "$actual_lock" == "$expected_hash" || "$actual_lock" == "$observed_hash" ]] || {
        echo "input_guard_failed: generated_lock_hash ($stage)"; return 1;
      }
      test "$changed" = "$lock" || {
        echo "input_guard_failed: tracked_changed_names ($stage)"; return 1;
      }
    fi
  }
  # Record actual graph versions AND checkouts even when a lock assertion
  # will fail, against the exact prior reviewed generated app graph.
  record_app_inputs prebuild-observed
  python3 scripts/qa/hosted-combined-native/verify-app-graph.py "$(graph_lock)" "$graph_log" "$root/ios/Packages/ReaderPodCore" "$root/ios/.spm-cache/checkouts" | tee -a "$identity"
  verify_app_inputs prebuild
  cd ios
  mkdir -p "$root/.ci-xcode-cas"
  xcodebuild build-for-testing -project ReaderPod.xcodeproj -scheme ReaderPodApp -testPlan RuntimeAPI \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$root/.ci-derived-data" -clonedSourcePackagesDirPath .spm-cache \
    -testProductsPath "$root/build/CombinedNative-app.xctestproducts" ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES COMPILATION_CACHE_ENABLE_CACHING=YES \
    COMPILATION_CACHE_CAS_PATH="$root/.ci-xcode-cas" COMPILATION_CACHE_LIMIT_SIZE=2G \
    CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$root/build/CombinedNative-app-build.log"
  cd "$root"
  record_app_inputs postbuild-observed
  python3 scripts/qa/hosted-combined-native/verify-app-graph.py "$(graph_lock)" "$root/build/CombinedNative-app-build.log" "$root/ios/Packages/ReaderPodCore" "$root/ios/.spm-cache/checkouts" | tee -a "$identity"
  verify_app_inputs postbuild
  git diff HEAD -- "$lock" | tee build/CombinedNative-app-lock-diff.txt
  tests=(
    FeedReaderReliabilityTests/testApprovedCorrectionReplaysAcrossLegacyCursorAndWaitsForClosedReaderAndStoredBody
    FeedReaderReliabilityTests/testSyncPullCursorColdStartBootstrapMultiPageHasMoreDrainAndResyncRecovery
    FeedReaderReliabilityTests/testSyncFeedsFromCloudDetailedReportsFailureAndNeverAdvancesLastSyncedAtOnInboxFailure
    FeedReaderReliabilityTests/testSyncFeedsFromCloudMakesZeroFeedsFetchCallsUpdatesServerHealthAndFailsClosedOfflineAndSignedOut
    AudioAdmissionPresentationTests/testNoUpgradeForAuthoritativeNoHigherTierOrUnknownAccount
    AudioAdmissionPresentationTests/testExplicitHigherTierDenialRetainsPlanAction
    AudioAdmissionPresentationTests/testStoppedTrialFrontierPreviewIdentifiesTrialAllowance
    AudioAdmissionPresentationTests/testFrontierQuotaOffersExistingStandardChoiceForEligibleTrialAndPro
    AudioAdmissionPresentationTests/testAuthenticationAndMembershipActionsAreNotCheckout
    ReaderToastAndBackgroundSyncStabilityTests/importSaveKeepsRetainedBodyEdition\(\)
  )
  filters=()
  for name in "${tests[@]}"; do filters+=("-only-testing:ReaderPodAppTests/$name"); done
  xcodebuild -help > "$tmp_help" 2>&1 || true
  tpc=()
  if grep -Fq 'enableThreadPerformanceChecker' "$tmp_help"; then tpc=(-enableThreadPerformanceChecker YES); fi
  xcodebuild test-without-building -testProductsPath "$root/build/CombinedNative-app.xctestproducts" \
    -testPlan RuntimeAPI -destination "platform=iOS Simulator,id=$SIM_UDID" -parallel-testing-enabled NO \
    "${filters[@]}" "${tpc[@]+"${tpc[@]}"}" \
    -resultBundlePath "$root/build/CombinedNative-app.xcresult" 2>&1 | tee "$root/build/CombinedNative-app-test.log"
  bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild \
    --require-xcresult build/CombinedNative-app.xcresult --require-clean-runtime-log build/CombinedNative-app-test.log
  xcrun xcresulttool get test-results summary --path build/CombinedNative-app.xcresult >build/CombinedNative-app-summary.json
  xcrun xcresulttool get test-results tests --path build/CombinedNative-app.xcresult >build/CombinedNative-app-tests.json
  python3 scripts/verify-focused-tests.py "${tests[@]}" <build/CombinedNative-app-tests.json
  verify_app_inputs posttest
  python3 scripts/qa/hosted-combined-native/verify-app-graph.py "$(graph_lock)" "$root/build/CombinedNative-app-build.log" "$root/ios/Packages/ReaderPodCore" "$root/ios/.spm-cache/checkouts" | tee -a "$identity"
  ;;
*) exit 2 ;;
esac
# No additional tracked files or unexpected app source appeared.
test -z "$(git ls-files --others --exclude-standard -- ios/Apps ios/Tests ios/UITests ios/Packages ios/project.yml ios/TestPlans ios/Config)"
