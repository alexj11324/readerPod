#!/usr/bin/env bash
set -euo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { echo "Modern Bash is required for unchanged Apple gates"; exit 2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
qa_root="$(cd "$here/../../.." && pwd)"
target="$qa_root/target"
expected_revision=64c66ff9f76f2c2bb7bb0256feb8644f0e4a627d
test "${QA_REVISION:-}" = "$expected_revision" || { echo "Unapproved QA revision"; exit 2; }
app_test=HostedPublicPageD2Tests/testActualPublicPageLocalExtractionSaveAndReopen

# Never execute this supplemental task on the user's machine or an alternate ref.
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS &&
   "${GITHUB_REPOSITORY:-}" == alexj11324/readerPod &&
   "${GITHUB_REF:-}" == refs/heads/qa/readerpod-public-web-1102-20270101 &&
   "${GITHUB_EVENT_NAME:-}" == push ]] || { echo "Hosted QA context required"; exit 2; }
test "$(uname -m)" = arm64
cd "$target"
test "$(git rev-parse HEAD)" = "$expected_revision"
git diff --exit-code HEAD
source_scope=(ios/Apps ios/Tests ios/UITests ios/Packages ios/project.yml ios/TestPlans ios/Config)
test -z "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")"
mkdir -p build
identity="$target/build/HostedPublicPageD2-identity.txt"
{
  printf 'qa_revision=%s\n' "$(git -C "$qa_root" rev-parse HEAD)"
  printf 'test_target_revision=%s\ntest_target_tree=%s\n' "$(git rev-parse HEAD)" "$(git rev-parse HEAD^{tree})"
  command -v bash
  bash --version
  xcodebuild -version
} | tee "$identity"

# Existing app source/test files stay byte-identical. Add just one independent
# test-only file to the ephemeral hosted unit test target.
proof=ios/Tests/HostedPublicPageD2Tests.swift
test ! -e "$proof"
cp "$here/HostedPublicPageD2Tests.swift" "$proof"
git diff --exit-code HEAD
test "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")" = "?? $proof"
shasum -a 256 "$proof" | tee -a "$identity"


bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild
bash scripts/verify-apple-gates.sh --self-test
bash scripts/ios-architecture-guard.sh

# Existing provisioned iPhone only: no device creation, no other booted device,
# and no fallback to other devices or physical hardware. Verify actual UI settings.
SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json,re,sys
choices=[]
for runtime, rows in json.load(sys.stdin)["devices"].items():
    if "iOS-" not in runtime: continue
    version=tuple(int(x) for x in re.findall(r"[0-9]+", runtime))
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
' "$SIM_UDID"; then
  xcrun simctl boot "$SIM_UDID"
fi
xcrun simctl bootstatus "$SIM_UDID" -b
xcrun simctl ui "$SIM_UDID" appearance light
xcrun simctl ui "$SIM_UDID" content_size large
test "$(xcrun simctl ui "$SIM_UDID" appearance)" = light
test "$(xcrun simctl ui "$SIM_UDID" content_size)" = large
xcrun simctl list devices booted -j | python3 -c '
import json,sys
for runtime, rows in json.load(sys.stdin)["devices"].items():
    for item in rows:
        if item["udid"]==sys.argv[1] and item["state"]=="Booted" and item["name"].startswith("iPhone"):
            print("simulator="+item["name"],"runtime="+runtime,"appearance=light","contentSize=large")
            raise SystemExit(0)
raise SystemExit("Unexpected native destination")
' "$SIM_UDID" | tee -a "$identity"

# Stock CI project generation/Swift 6 checks; build once on the hosted runner.
cd ios
xcodegen generate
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
mkdir -p "$target/.ci-xcode-cas"
xcodebuild build-for-testing -project ReaderPod.xcodeproj -scheme ReaderPodApp \
  -testPlan RuntimeAPI -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$target/.ci-derived-data" -clonedSourcePackagesDirPath .spm-cache \
  -testProductsPath "$target/build/HostedPublicPageD2.xctestproducts" ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$target/.ci-xcode-cas" COMPILATION_CACHE_LIMIT_SIZE=2G \
  CODE_SIGNING_ALLOWED=NO CLERK_PUBLISHABLE_KEY= REVENUECAT_PUBLIC_API_KEY= \
  POSTHOG_PROJECT_TOKEN= API_BASE_URL=
cd "$target"
git diff --exit-code HEAD
test "$(git status --porcelain --untracked-files=all -- "${source_scope[@]}")" = "?? $proof"
# No retries. Verify actual native host locale in the supplemental proof.
xcodebuild -help > "$tmp_help" 2>&1 || true
grep -Fq -- '-testLanguage' "$tmp_help"
grep -Fq -- '-testRegion' "$tmp_help"
tpc=()
if grep -Fq 'enableThreadPerformanceChecker' "$tmp_help"; then tpc=(-enableThreadPerformanceChecker YES); fi
filters=("-only-testing:ReaderPodAppTests/$app_test")
xcodebuild test-without-building -testProductsPath "$target/build/HostedPublicPageD2.xctestproducts" \
  -testPlan RuntimeAPI -destination "platform=iOS Simulator,id=$SIM_UDID" \
  -testLanguage en -testRegion US -parallel-testing-enabled NO \
  "${filters[@]}" "${tpc[@]+"${tpc[@]}"}" \
  -resultBundlePath "$target/build/HostedPublicPageD2.xcresult" \
  2>&1 | tee "$target/build/HostedPublicPageD2.log"
bash scripts/verify-apple-gates.sh --ci-mode --require-tool xcodebuild \
  --require-xcresult build/HostedPublicPageD2.xcresult --require-clean-runtime-log build/HostedPublicPageD2.log
xcrun xcresulttool get test-results summary --path build/HostedPublicPageD2.xcresult > build/HostedPublicPageD2-summary.json
xcrun xcresulttool get test-results tests --path build/HostedPublicPageD2.xcresult > build/HostedPublicPageD2-tests.json
python3 scripts/verify-focused-tests.py "$app_test" < build/HostedPublicPageD2-tests.json
grep -Fq 'PublicPage_ActualLocalRoundtripReceipt:' build/HostedPublicPageD2.log
