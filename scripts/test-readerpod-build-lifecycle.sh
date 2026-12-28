#!/usr/bin/env bash
set -euo pipefail
homebase="$(cd "$(dirname "$0")/.." && pwd -P)"
qa="$(mktemp -d)"
qa="$(cd "$qa" && pwd -P)"
trap 'rm -rf -- "$qa"' EXIT
test_ui_entrypoint() {
  local fixture="$qa/ui-entrypoint" valid=11111111-1111-1111-1111-111111111111 status
  mkdir -p "$fixture"/{scripts,bin}
  cp "$homebase/scripts/ios-ui-regression-gate.sh" "$fixture/scripts/ios-ui-regression-gate.sh"
  cat > "$fixture/scripts/ios-architecture-guard.sh" <<'EOF'
#!/bin/bash
printf 'architecture\n' >> "$TRACE"
EOF
  cat > "$fixture/bin/swiftlint" <<'EOF'
#!/bin/bash
printf 'swiftlint\n' >> "$TRACE"
EOF
  cat > "$fixture/bin/xcrun" <<'EOF'
#!/bin/bash
printf 'unmanaged xcrun\n' >> "$TRACE"
exit 3
EOF
  cat > "$fixture/scripts/readerpod-xcodebuild.sh" <<'EOF'
#!/bin/bash
printf 'managed\n' >> "$TRACE"
printf '%s\n' "$@" > "$ARGS"
exit "${MANAGED_STATUS:-0}"
EOF
  chmod +x "$fixture/bin/"* "$fixture/scripts/readerpod-xcodebuild.sh"

  for id in "" "iPhone 18 Pro" "11111111-1111-1111-1111-11111111111Z"; do
    status=0
    PATH="$fixture/bin:$PATH" SIM_UDID="$id" TRACE="$fixture/trace" ARGS="$fixture/args" \
      bash "$fixture/scripts/ios-ui-regression-gate.sh" >"$fixture/run.log" 2>&1 || status=$?
    [[ "$status" == 1 && ! -e "$fixture/trace" ]]
    grep -Fq 'Set SIM_UDID to the authorized, already-booted simulator.' "$fixture/run.log"
  done

  PATH="$fixture/bin:$PATH" SIM_UDID="$valid" TRACE="$fixture/trace" ARGS="$fixture/args" \
    bash "$fixture/scripts/ios-ui-regression-gate.sh" >"$fixture/run.log" 2>&1
  printf 'swiftlint\narchitecture\nmanaged\n' | cmp - "$fixture/trace"
  grep -Fqx -- "platform=iOS Simulator,id=$valid" "$fixture/args"
  grep -Fqx -- '-parallel-testing-enabled' "$fixture/args"
  grep -Fqx -- 'NO' "$fixture/args"

  status=0
  PATH="$fixture/bin:$PATH" SIM_UDID="$valid" TRACE="$fixture/denied-trace" ARGS="$fixture/args" MANAGED_STATUS=75 \
    bash "$fixture/scripts/ios-ui-regression-gate.sh" >"$fixture/run.log" 2>&1 || status=$?
  [[ "$status" == 75 ]]
  if grep -Fq 'PASS:' "$fixture/run.log"; then return 1; fi
  printf 'swiftlint\narchitecture\nmanaged\n' | cmp - "$fixture/denied-trace"
  printf 'PASS: UI entrypoint delegates explicit destination and preserves managed refusal (mock only)\n'
}

test_ui_entrypoint
if [[ "${1-}" == "--ui-entrypoint-only" ]]; then exit 0; fi
mkdir -p "$qa"/{a,b}/{scripts,ios} "$qa"/{bin,home}
for w in a b; do
  sed -e 's|/usr/bin/xcodebuild|mock-rp-build|g' -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' "$homebase/scripts/readerpod-xcodebuild.sh" > "$qa/$w/scripts/readerpod-xcodebuild.sh"
  sed -e "s|'/bin/df'|'df'|g" -e "s|'/bin/ps'|'ps'|g" -e "s|'/usr/bin/xcrun'|'xcrun'|g" \
      -e "s|'/usr/sbin/lsof'|'lsof'|g" -e "s|'/usr/bin/xcodebuild'|'mock-rp-build'|g" \
      -e 's|+ 180;|+ 4;|' -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' \
      "$homebase/scripts/readerpod-build-lifecycle.pl" > "$qa/$w/scripts/readerpod-build-lifecycle.pl"
done
export QA="$qa" HOME="$qa/home" PATH="$qa/bin:$PATH"
unset XDG_CONFIG_HOME READERPOD_CAS_LIMIT_SIZE
export ONE=11111111-1111-1111-1111-111111111111 TWO=22222222-2222-2222-2222-222222222222
cat > "$qa/bin/df" <<'EOF'
#!/bin/bash
printf 'Filesystem Blocks Used Available Capacity Mounted on\nfixture 1 0 %s 0%% /\n' "${FREE:-41943040}"
EOF
cat > "$qa/bin/xcrun" <<'EOF'
#!/bin/bash
if [[ "$*" == 'simctl list devices booted --json' ]]; then
  if [[ "${SIM_BOOTED:-yes}" != yes ]]; then echo '{"devices":{}}'; exit 0; fi
  printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-3":[{"udid":"%s","isAvailable":true,"state":"Booted"},{"udid":"%s","isAvailable":true,"state":"Booted"}]}}' "$ONE" "$TWO"
  exit 0
fi
[[ "$*" == 'xcdevice list --timeout 2' ]] || exit 3
case "${DEVICE_INVENTORY:-normal}" in
  timeout) sleep 15; exit 8 ;;
  failed) printf 'private-fixture-canary'; exit 9 ;;
  malformed) printf '{private-fixture-canary'; exit 0 ;;
  non-array) printf '{"name":"private-fixture-canary"}'; exit 0 ;;
  ambiguous) TWO="$ONE" ;;
esac
printf '[{"platform":"com.apple.platform.iphonesimulator","available":true,"identifier":"%s","name":"Fixture one","operatingSystemVersion":"27.3"},{"platform":"com.apple.platform.iphonesimulator","available":true,"identifier":"%s","name":"Fixture two","operatingSystemVersion":"27.3"}]' "$ONE" "$TWO"
EOF
cat > "$qa/bin/ps" <<'EOF'
#!/bin/bash
peer="${PEER:-}"
if [[ -n "${RACE:-}" && -e "$RACE" ]]; then peer="${RACE_PEER:-unknown}"; fi
if [[ "$1" == -axo ]]; then
  if [[ "${HANG_PROBE:-no}" == yes ]]; then sleep 15; fi
  if [[ -n "${EXIT_GATE:-}" && -s "$RECORD_TMP" ]]; then
    printf ready > "$EXIT_GATE.ready"
    while [[ ! -e "$EXIT_GATE.release" ]]; do sleep .04; done
  fi
  if [[ -z "${PROCESS_TABLE_AFTER:-}" || -e "$PROCESS_TABLE_AFTER" ]] &&
     [[ -z "${PROCESS_TABLE_RECHECK:-}" || -e "$PROCESS_TABLE_RECHECK" ]]; then
    case "${PROCESS_TABLE_MODE:-}" in
      timeout) sleep 15; exit 8 ;;
      failed) printf 'private-process-canary'; exit 9 ;;
      malformed) printf 'private-process-canary\n'; exit 0 ;;
      duplicate) printf '%s 1 perl\n%s 1 private-process-canary\n' "$PPID" "$PPID"; exit 0 ;;
      missing) printf '0 -1 kernel\n1 0 private-process-canary\n'; exit 0 ;;
    esac
  fi
  printf '0 -1 kernel\n1 0 launchd\n%s 1 perl\n' "$PPID"
  if [[ -n "$peer" && ( -z "${PROCESS_TABLE_RECHECK:-}" || ! -e "$PROCESS_TABLE_RECHECK" ) ]]; then
    printf '999999 1 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild\n'
  fi
elif [[ "$1" == -ww ]]; then
  case "$peer" in
    distinct|unproven-output|managed-fd|managed-fd-replaced|managed-fd-unlocked) printf '/usr/bin/xcodebuild test -destination "platform=iOS Simulator,name=Fixture two" -derivedDataPath "%s/b/DerivedData"\n' "$QA" ;;
    shared) printf '/usr/bin/xcodebuild test -destination "platform=iOS Simulator,id=%s" -derivedDataPath "%s/a/DerivedData"\n' "$TWO" "$QA" ;;
    wrong) printf '/usr/bin/xcodebuild test -destination "platform=iOS,id=%s" -derivedDataPath "%s/b/DerivedData"\n' "$TWO" "$QA" ;;
    unknown) printf '/usr/bin/xcodebuild test -destination "platform=iOS,name=Unresolved" -derivedDataPath "%s/b/DerivedData"\n' "$QA" ;;
    settings) printf '/usr/bin/xcodebuild -showBuildSettings\n' ;;
    recheck) : > "${PROCESS_TABLE_RECHECK:?}"; exit 1 ;;
    *) exit 1 ;;
  esac
else
  exit 2
fi
EOF
cat > "$qa/bin/lsof" <<'EOF'
#!/bin/bash
if [[ "$*" == -nP\ -t\ +D\ * ]]; then
  case "${SCRATCH_PROBE:-quiet}" in
    busy) printf '12345\n'; exit 0 ;;
    unavailable) printf 'observation failed\n' >&2; exit 1 ;;
    wait_interrupt)
      printf ready > "$SCRATCH_READY"
      while [[ ! -e "$SCRATCH_RELEASE" ]]; do sleep .04; done
      exit 1 ;;
    quiet) exit 1 ;;
  esac
fi
peer="${PEER:-}"
if [[ -n "${RACE:-}" && -e "$RACE" ]]; then peer="${RACE_PEER:-unknown}"; fi
case "$peer" in
  shared) path=a ;;
  distinct|wrong|unknown) path=b ;;
  managed-fd|managed-fd-replaced|managed-fd-unlocked)
    /usr/bin/perl -e '
      my ($path, $kind) = @ARGV; my @st = stat($path);
      $st[1]++ if $kind eq "managed-fd-replaced";
      printf "p999999\nf7\nar\nD0x%x\ni%s\nn%s\n", $st[0], $st[1], $path;
    ' "$PEER_LEASE" "$peer"
    exit 0 ;;
  *) exit 1 ;;
esac
printf 'p999999\nf7\naw\nn%s/%s/DerivedData/Build/Products/proof\n' "$QA" "$path"
EOF
cat > "$qa/bin/mock-rp-build" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$OUT"
if [[ "${KEEP_SCRATCH:-0}" == 1 ]]; then
  mkdir -p "${TMPDIR}nested"
  printf owned > "${TMPDIR}nested/fixture"
fi
if [[ -n "${HOLD:-}" ]]; then
  trap 'printf "%s" "${XCODE_EXIT:-85}" > "$OUT.stopped"; exit "${XCODE_EXIT:-85}"' INT TERM
fi
if [[ -n "${RECORD_TMP:-}" ]]; then printf '%s' "$TMPDIR" > "$RECORD_TMP"; fi
if [[ -n "${RACE:-}" ]]; then : > "$RACE"; fi
if [[ -n "${HOLD:-}" ]]; then
  while [[ ! -e "$HOLD" ]]; do sleep .04; done
fi
if [[ -n "${EXIT_GATE:-}" ]]; then exec > "$EXIT_GATE"; fi
if [[ "${SCRATCH_CANARY:-}" == symlink ]]; then
  ln -s "$QA/user-bytes" "${TMPDIR}link"
elif [[ "${SCRATCH_CANARY:-}" == hardlink ]]; then
  ln "$QA/user-bytes" "${TMPDIR}link"
elif [[ "${SCRATCH_CANARY:-}" == evidence ]]; then
  mkdir "${TMPDIR}retained.xcresult"
  printf evidence > "${TMPDIR}retained.xcresult/witness"
fi
exit "${XCODE_EXIT:-0}"
EOF
chmod +x "$qa/bin/"*
run() { local w="$1" id="$2"; shift 2; bash "$qa/$w/scripts/readerpod-xcodebuild.sh" test -destination "platform=iOS Simulator,id=$id" "$@"; }
wait_for_write() {
  local f="$1" n
  for n in $(seq 1 100); do
    if [[ -s "$f" ]]; then return 0; fi
    sleep .04
  done
  return 1
}
deny() {
  local name="$1"; shift
  if OUT="$qa/$name" "$@" >"$qa/$name.log" 2>&1; then printf 'unexpected admission: %s\n' "$name" >&2; exit 1; fi
  [[ ! -e "$qa/$name" ]]
}

build() { bash "$qa/a/scripts/readerpod-xcodebuild.sh" build "$@"; }
base="$qa/a/DerivedData"
pin="$base/TestResults/layout.fixture/readerpod-layout-stability.xcresult"
lease="$HOME/Library/Caches/app.readerpod.xcode/managed-build-v1.lock"
FREE=31457279 deny initial-low-capacity run a "$ONE" -resultBundlePath "$pin"
[[ ! -e "$base" && ! -e "$lease" ]]
XCODE_XCCONFIG_FILE="$qa/external.xcconfig" deny inherited-config build
[[ ! -e "$base" && ! -e "$lease" ]]
deny outside-result run a "$ONE" -resultBundlePath "$qa/out.xcresult"
deny traversal-result run a "$ONE" -resultBundlePath "$base/TestResults/../private.xcresult"
deny missing-result run a "$ONE" -resultBundlePath
deny output-override build -derivedDataPath "$qa/override"
deny module-cache build CLANG_MODULE_CACHE_PATH="$qa/override"
CLANG_MODULE_CACHE_PATH="$qa/override" deny inherited-module-cache build
deny output-setting build BUILD_PRODUCTS_DIR="$qa/override"
deny test-products build -testProductsPath "$qa/override"
[[ ! -e "$base" && ! -e "$lease" && ! -e "$qa/override" ]]

mkdir -p "$base/TestResults" "$qa/unmanaged"
ln -s "$qa/unmanaged" "$base/TestResults/linked"
deny linked-result run a "$ONE" -resultBundlePath "$base/TestResults/linked/rejected.xcresult"
[[ ! -e "$qa/unmanaged/rejected.xcresult" ]]
scratch="$base/.readerpod-scratch-v1"
mkdir -p -m 700 "$scratch"/{run-DeadX12345,run-LiveX12345,run-KeepX12345,run-OopsX12345,run-Mount12345}
chmod 700 "$scratch"
stamp() {
  /usr/bin/perl -e '
    my ($scratch, $run, $pid, $mode) = @ARGV;
    my @s = stat($scratch); my @r = stat("$scratch/run-$run");
    $r[0]++ if $mode eq "wrong-device";
    print "readerpod-v1 $run $s[0]:$s[1] $r[0]:$r[1] $pid\n";
  ' "$scratch" "$@"
}
stamp DeadX12345 999999999 correct > "$scratch/run-DeadX12345/.readerpod-managed-v1"
cp "$scratch/run-DeadX12345/.readerpod-managed-v1" "$scratch/run-DeadX12345/.readerpod-completed-v1"
stamp OopsX12345 999999999 correct > "$scratch/run-OopsX12345/.readerpod-managed-v1"
stamp LiveX12345 $$ correct > "$scratch/run-LiveX12345/.readerpod-managed-v1"
cp "$scratch/run-LiveX12345/.readerpod-managed-v1" "$scratch/run-LiveX12345/.readerpod-completed-v1"
stamp Mount12345 999999999 wrong-device > "$scratch/run-Mount12345/.readerpod-managed-v1"
cp "$scratch/run-Mount12345/.readerpod-managed-v1" "$scratch/run-Mount12345/.readerpod-completed-v1"
mkdir -p "$base/ArchiveFixture.xcarchive"
touch "$base/ArchiveFixture.xcarchive/keep" "$scratch/run-KeepX12345/keep"
OUT="$qa/managed-paths" run a "$ONE" -resultBundlePath "$pin"
[[ -d "$scratch/run-DeadX12345" && -d "$scratch/run-LiveX12345" ]]
[[ -f "$scratch/run-KeepX12345/keep" && -f "$base/ArchiveFixture.xcarchive/keep" ]]
scratch_dirs=("$scratch"/run-*)
[[ "${#scratch_dirs[@]}" == 5 && -d "$scratch/run-OopsX12345" && -d "$scratch/run-Mount12345" ]]
grep -Fx -- "$base" "$qa/managed-paths" >/dev/null
grep -Fx -- "$pin" "$qa/managed-paths" >/dev/null
grep -Fx -- "$base/SourcePackages" "$qa/managed-paths" >/dev/null
grep -Fx -- "$base/PackageCache" "$qa/managed-paths" >/dev/null
grep -Fx -- 'COMPILATION_CACHE_LIMIT_SIZE=15G' "$qa/managed-paths" >/dev/null
[[ "$(grep -Fc -- '-clonedSourcePackagesDirPath' "$qa/managed-paths")" == 1 ]]
[[ "$(grep -Fc -- '-packageCachePath' "$qa/managed-paths")" == 1 ]]
[[ "$(grep -Fc -- '-derivedDataPath' "$qa/managed-paths")" == 1 && -f "$lease" ]]
READERPOD_CAS_LIMIT_SIZE=8G OUT="$qa/cas-limit-8g" build
grep -Fx -- 'COMPILATION_CACHE_LIMIT_SIZE=8G' "$qa/cas-limit-8g" >/dev/null
READERPOD_CAS_LIMIT_SIZE=512M OUT="$qa/cas-limit-512m" build
grep -Fx -- 'COMPILATION_CACHE_LIMIT_SIZE=512M' "$qa/cas-limit-512m" >/dev/null
for bad_limit in 0G 15 15GB 15g -5G unlimited 15T 1.5G; do
  READERPOD_CAS_LIMIT_SIZE="$bad_limit" deny "bad-cas-limit-${bad_limit}" build
done
deny cli-cas-limit build COMPILATION_CACHE_LIMIT_SIZE=99G
deny cli-readerpod-cas-limit build READERPOD_CAS_LIMIT_SIZE=99G
grep -Fx -- 'READERPOD_CAS_LIMIT_SIZE_YES = 15G' "$homebase/ios/Config/WorktreeCache.xcconfig" >/dev/null
grep -Fx -- 'COMPILATION_CACHE_LIMIT_SIZE = $(READERPOD_CAS_LIMIT_SIZE_$(READERPOD_LOCAL_CACHE))' "$homebase/ios/Config/WorktreeCache.xcconfig" >/dev/null
mkdir "$pin"
deny existing-result run a "$ONE" -resultBundlePath "$pin"
[[ -d "$pin" ]]
status=0
OUT="$qa/native-exit" XCODE_EXIT=61 build || status=$?
scratch_dirs=("$scratch"/run-*)
[[ "$status" == 61 && "${#scratch_dirs[@]}" == 6 ]]
OUT="$qa/nonempty" KEEP_SCRATCH=1 RECORD_TMP="$qa/nonempty-dir" build
[[ ! -e "$(cat "$qa/nonempty-dir")" ]]
printf 'original-user-bytes' > "$qa/user-bytes"
fallback() { bash "$qa/a/scripts/readerpod-xcodebuild.sh" --reap-completed; }
OUT="$qa/deferred-xcode" KEEP_SCRATCH=1 SCRATCH_PROBE=busy RECORD_TMP="$qa/deferred-dir" build
deferred="$(cat "$qa/deferred-dir")"
[[ -f "${deferred}nested/fixture" ]]
[[ "$(fallback)" == *'reclaimed 0 completed runs' ]]
/usr/bin/perl -e 'utime(time-3700, time-3700, $ARGV[0]) == 1 or die $!' "${deferred}.readerpod-drained-v1"
[[ "$(SCRATCH_PROBE=unavailable fallback)" == *'reclaimed 0 completed runs' ]]
[[ -f "${deferred}nested/fixture" ]]
[[ "$(fallback)" == *'reclaimed 1 completed runs' ]]
[[ ! -e "$deferred" && -d "$scratch/run-DeadX12345" && -d "$scratch/run-OopsX12345" ]]
[[ -d "$pin" && -f "$base/ArchiveFixture.xcarchive/keep" && "$(cat "$qa/user-bytes")" == original-user-bytes ]]
OUT="$qa/interrupted-xcode" KEEP_SCRATCH=1 RECORD_TMP="$qa/interrupted-dir" \
  SCRATCH_PROBE=wait_interrupt SCRATCH_READY="$qa/interrupt-ready" SCRATCH_RELEASE="$qa/interrupt-release" \
  bash "$qa/a/scripts/readerpod-xcodebuild.sh" build &
interrupt_pid=$!
wait_for_write "$qa/interrupt-ready"
kill -TERM "$interrupt_pid"
touch "$qa/interrupt-release"
wait "$interrupt_pid"
interrupted="$(cat "$qa/interrupted-dir")"
[[ -f "${interrupted}nested/fixture" && -f "${interrupted}.readerpod-drained-v1" ]]
for canary in busy unavailable; do
  OUT="$qa/$canary" KEEP_SCRATCH=1 SCRATCH_PROBE="$canary" RECORD_TMP="$qa/$canary-dir" build
  [[ "$(cat "$(cat "$qa/$canary-dir")nested/fixture")" == owned ]]
done
for canary in symlink hardlink evidence; do
  OUT="$qa/$canary" KEEP_SCRATCH=1 SCRATCH_CANARY="$canary" RECORD_TMP="$qa/$canary-dir" build
  [[ "$(cat "$(cat "$qa/$canary-dir")nested/fixture")" == owned ]]
done
[[ "$(cat "$qa/user-bytes")" == original-user-bytes ]]
[[ "$(cat "$(cat "$qa/evidence-dir")retained.xcresult/witness")" == evidence ]]
PEER=distinct OUT="$qa/known-separate" run a "$ONE"
PEER=shared deny shared-output run a "$ONE"
PEER=wrong deny wrong-platform run a "$ONE"
PEER=unknown deny unverified-name run a "$ONE"
PEER=unproven-output deny missing-actual-output-proof run a "$ONE"
PEER=settings deny settings-not-read-only run a "$ONE"
PEER=settings deny settings-blocks-performance run a "$ONE" -testPlan ReleasePerformance
export PEER_LEASE="$(/usr/bin/perl -MDigest::SHA=sha256_hex -e '
  my ($root,$home) = @ARGV;
  my @st = stat($root);
  printf "%s/Library/Caches/app.readerpod.xcode/output-%s.lock", $home, sha256_hex("$st[0]:$st[1]");
' "$qa/b" "$HOME")"
/usr/bin/perl -MFcntl=:DEFAULT,:flock -e '
  my ($path,$ready,$release) = @ARGV;
  sysopen(my $fd,$path,O_CREAT|O_RDWR,0600) or die $!;
  flock($fd, LOCK_EX) or die $!;
  open(my $mark, ">", $ready) or die $!; print {$mark} "ready\\n"; close $mark;
  select undef,undef,undef,0.03 until -e $release;
' "$PEER_LEASE" "$qa/fd-ready" "$qa/fd-release" &
lease_mock=$!
wait_for_write "$qa/fd-ready"
PEER=managed-fd OUT="$qa/verified-fd" run a "$ONE"
PEER=managed-fd-replaced deny replaced-inode-is-not-proof run a "$ONE"
touch "$qa/fd-release"
wait "$lease_mock"
PEER=managed-fd-unlocked deny unlocked-inode-is-not-proof run a "$ONE"
t=${SECONDS}
HANG_PROBE=yes deny hanging-probe run a "$ONE"
(( SECONDS - t < 12 ))
deny requested-clones run a "$ONE" -parallel-testing-enabled YES
SIM_BOOTED=no deny shutdown-simulator run a "$ONE"

destination_denial() {
  local mode="$1" target="$2" reason="$3" status=0
  local marker="$qa/device-$reason" log="$qa/device-$reason.log"
  DEVICE_INVENTORY="$mode" OUT="$marker" run a "$target" >"$log" 2>&1 || status=$?
  [[ "$status" != 0 && ! -e "$marker" ]]
  grep -Fq 'ReaderPod build refused: test destination did not resolve to one available device; use an exact ID' "$log"
  grep -Fq "[reason=$reason]" "$log"
  if grep -Eq 'private-fixture-canary|Fixture one|Fixture two|[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}' "$log"; then
    printf 'destination refusal leaked fixture inventory or selector\n' >&2
    return 1
  fi
  printf 'PASS: destination %s refused before mock Xcode (exit %s)\n' "$mode:$reason" "$status"
}
t=$SECONDS
destination_denial timeout "$ONE" inventory_timeout
(( SECONDS - t < 12 ))
destination_denial failed "$ONE" inventory_failed
destination_denial malformed "$ONE" inventory_invalid
destination_denial non-array "$ONE" inventory_invalid
destination_denial normal '' destination_invalid
destination_denial normal 33333333-3333-3333-3333-333333333333 destination_no_match
destination_denial ambiguous "$ONE" destination_ambiguous
OUT="$qa/device-exact" run a "$ONE" >"$qa/device-exact.log" 2>&1
[[ -s "$qa/device-exact" ]]
if grep -Fq '[reason=' "$qa/device-exact.log"; then exit 1; fi
printf 'PASS: one exact destination reached mock Xcode\n'

FREE=31457279 deny low-capacity run a "$ONE"

process_table_denial() {
  local phase="$1" mode="$2" reason="$3" status=0
  local out="$qa/snapshot-$phase-$mode"
  if [[ "$phase" == waiting ]]; then
    PROCESS_TABLE_MODE="$mode" OUT="$out" run a "$ONE" >"$out.log" 2>&1 || status=$?
    [[ "$status" != 0 && ! -e "$out" ]]
    grep -Fq 'ReaderPod build waiting: unverified local process table' "$out.log"
  else
    local recheck='' peer=unknown
    if [[ "$phase" == recheck ]]; then recheck="$out.recheck"; peer=recheck; fi
    PROCESS_TABLE_MODE="$mode" PROCESS_TABLE_AFTER="$out.started" PROCESS_TABLE_RECHECK="$recheck" \
      OUT="$out" HOLD="$out.hold" RACE="$out.started" RACE_PEER="$peer" run a "$ONE" >"$out.log" 2>&1 || status=$?
    [[ "$status" == 75 && -s "$out" && "$(cat "$out.stopped")" == 85 ]]
    [[ "$phase" != recheck || -e "$recheck" ]]
    grep -Fq 'ReaderPod protected stop (owned Xcode only): unverified local process table' "$out.log"
  fi
  grep -Fq "[reason=$reason]" "$out.log"
  if grep -Eq 'private-process-canary|999999|/Applications/Xcode.app' "$out.log"; then
    printf 'process-table diagnostic leaked synthetic process data\n' >&2
    return 1
  fi
  printf 'PASS: process table %s %s enforced (exit %s)\n' "$phase" "$mode" "$status"
}
for phase in waiting running; do
  process_table_denial "$phase" failed process_probe_failed
  process_table_denial "$phase" timeout process_probe_timeout
  process_table_denial "$phase" malformed process_invalid_row
  process_table_denial "$phase" duplicate process_duplicate_pid
  process_table_denial "$phase" missing process_guard_missing
done
process_table_denial recheck malformed process_invalid_row
PEER=recheck PROCESS_TABLE_RECHECK="$qa/disappeared-peer.recheck" OUT="$qa/disappeared-peer" \
  run a "$ONE" >"$qa/disappeared-peer.log" 2>&1
[[ -e "$qa/disappeared-peer.recheck" && -s "$qa/disappeared-peer" && ! -e "$qa/disappeared-peer.stopped" ]]
if grep -Fq '[reason=' "$qa/disappeared-peer.log"; then exit 1; fi
printf 'PASS: valid recheck for a vanished peer still admits mock Xcode\n'

# Real lease contention around mock Xcode only, on two test-owned checkout roots.
OUT="$qa/first" HOLD="$qa/release" run a "$ONE" &
first_job=$!
wait_for_write "$qa/first"
OUT="$qa/same-device" run b "$ONE" &
same_job=$!
OUT="$qa/other-device" run b "$TWO" &
other_job=$!
# The queued same-device contender in b must not reserve b's output lock.
wait_for_write "$qa/other-device"
wait "$other_job"
[[ ! -e "$qa/same-device" ]]
touch "$qa/release"
wait "$first_job"
wait "$same_job"
[[ -s "$qa/same-device" ]]

OUT="$qa/output-first" HOLD="$qa/release-output" run a "$ONE" &
output_first=$!
wait_for_write "$qa/output-first"
OUT="$qa/output-second" run a "$TWO" &
output_second=$!
sleep .3
[[ ! -e "$qa/output-second" ]]
touch "$qa/release-output"
wait "$output_first"
wait "$output_second"
[[ -s "$qa/output-second" ]]

OUT="$qa/perf" HOLD="$qa/finish-perf" run a "$ONE" -testPlan ReleasePerformance &
perf_job=$!
wait_for_write "$qa/perf"
OUT="$qa/during-perf" run b "$TWO" &
parallel_job=$!
sleep .30
[[ ! -e "$qa/during-perf" ]]
touch "$qa/finish-perf"
wait "$perf_job"
wait "$parallel_job"
[[ -s "$qa/during-perf" ]]

RACE="$qa/compatible-started" RACE_PEER=distinct HOLD="$qa/finish-compatible" OUT="$qa/compatible" run a "$ONE" &
compatible_job=$!
wait_for_write "$qa/compatible"
sleep .8
kill -0 "$compatible_job"
touch "$qa/finish-compatible"
wait "$compatible_job"
[[ -f "$qa/compatible-started" ]]

test_interrupted_builds() {
  local mode child_exit out race hold gate supervisor status dir
  for mode in conflict caller finishing; do
    for child_exit in 0 85; do
      out="$qa/$mode-$child_exit"
      race="" hold="$out.hold" gate="" status=0
      if [[ "$mode" == conflict ]]; then race="$out.started"; fi
      if [[ "$mode" == finishing ]]; then
        hold="" gate="$out.gate"
        mkfifo "$gate"
      fi
      OUT="$out" RACE="$race" HOLD="$hold" EXIT_GATE="$gate" XCODE_EXIT="$child_exit" \
        KEEP_SCRATCH=1 RECORD_TMP="$out.dir" bash "$qa/a/scripts/readerpod-xcodebuild.sh" \
        test -destination "platform=iOS Simulator,id=$ONE" >"$out.log" 2>&1 &
      supervisor=$!
      wait_for_write "$out.dir"
      dir="$(cat "$out.dir")"
      [[ "$dir" == "$scratch"/run-*/ && "$(cat "${dir}nested/fixture")" == owned ]]
      if [[ "$mode" == finishing ]]; then
        # EOF lets the child finish while the supervisor is still probing peers.
        wait_for_write "$gate.ready"
        cat "$gate"
        kill -TERM "$supervisor"
        touch "$gate.release"
      elif [[ "$mode" == caller ]]; then
        kill -TERM "$supervisor"
      fi
      wait "$supervisor" || status=$?
      if [[ "$mode" == finishing ]]; then
        [[ "$status" == "$child_exit" ]]
      else
        [[ "$status" == 75 && "$(cat "$out.stopped")" == "$child_exit" ]]
      fi
      if [[ "$mode" == conflict ]]; then
        [[ -f "$race" ]]
        grep -Fq 'protected stop (owned Xcode only): unknown active iOS destination' "$out.log"
      fi
      [[ -f "${dir}.readerpod-managed-v1" && ! -e "${dir}.readerpod-completed-v1" && ! -e "${dir}.readerpod-drained-v1" ]] || {
        printf 'Unexpected scratch receipts after %s with child exit %s\n' "$mode" "$child_exit" >&2
        return 1
      }
      /usr/bin/perl -e 'utime(time-3700, time-3700, @ARGV) == @ARGV or die $!' "$dir" "${dir}.readerpod-managed-v1"
      [[ "$(fallback)" == *'reclaimed 0 completed runs' && "$(cat "${dir}nested/fixture")" == owned ]]
    done
  done
  printf 'PASS: interrupted builds retain scratch across child exits and delayed cleanup (mock only)\n'
}
test_interrupted_builds

test_host_local_xcconfig_hydration() {
  local repo="$qa/hydrate" xdg="$qa/xdg" non_git="$qa/hydrate-nongit"
  mkdir -p "$repo"/{scripts,ios/Config,ios/ReaderPod.xcodeproj/project.xcworkspace/xcshareddata} \
           "$non_git"/{scripts,ios/Config} "$xdg/readerpod"
  cp "$qa/a/scripts/readerpod-xcodebuild.sh" "$repo/scripts/readerpod-xcodebuild.sh"
  cp "$qa/a/scripts/readerpod-build-lifecycle.pl" "$repo/scripts/readerpod-build-lifecycle.pl"
  cp "$qa/a/scripts/readerpod-xcodebuild.sh" "$non_git/scripts/readerpod-xcodebuild.sh"
  cp "$qa/a/scripts/readerpod-build-lifecycle.pl" "$non_git/scripts/readerpod-build-lifecycle.pl"
  cp "$homebase/ios/ReaderPod.xcodeproj/project.xcworkspace/xcshareddata/WorkspaceSettings.xcsettings" \
     "$repo/ios/ReaderPod.xcodeproj/project.xcworkspace/xcshareddata/WorkspaceSettings.xcsettings"

  git init -q "$repo"
  cat > "$repo/.gitignore" <<'EOF'
DerivedData/
ios/Config/Local.Development.xcconfig
ios/Config/Local.Release.xcconfig
/ios/Config/LocalWorktreeCache.xcconfig
EOF
  git -C "$repo" add .gitignore
  git -C "$repo" -c user.name=fixture -c user.email=fixture@example.test commit -qm init

  printf 'DEVELOPMENT_TEAM = FIXTUREDEV\n' > "$xdg/readerpod/Local.Development.xcconfig"
  printf 'READERPOD_PROD_CLERK_PUBLISHABLE_KEY = pk_fixture_only\n' > "$xdg/readerpod/Local.Release.xcconfig"
  chmod 644 "$xdg/readerpod/Local.Development.xcconfig" "$xdg/readerpod/Local.Release.xcconfig"

  assert_mode_0600() {
    /usr/bin/perl -e '
      my ($p) = @ARGV;
      my @st = lstat($p);
      die "missing or symlink: $p\n" unless @st && !-l $p && -f _;
      my $mode = $st[2] & 07777;
      die sprintf("expected 0600, got %04o for %s\n", $mode, $p) unless $mode == 0600;
    ' "$1"
  }

  # Maintenance mode must never hydrate config files.
  XDG_CONFIG_HOME="$xdg" bash "$repo/scripts/readerpod-xcodebuild.sh" --reap-completed >/dev/null
  [[ ! -e "$repo/ios/Config/Local.Development.xcconfig" && ! -e "$repo/ios/Config/Local.Release.xcconfig" ]]

  # Happy path: hydrates both gitignored files with 0600 permissions.
  XDG_CONFIG_HOME="$xdg" OUT="$qa/hydrate-ok" bash "$repo/scripts/readerpod-xcodebuild.sh" build
  cmp -s "$xdg/readerpod/Local.Development.xcconfig" "$repo/ios/Config/Local.Development.xcconfig"
  cmp -s "$xdg/readerpod/Local.Release.xcconfig" "$repo/ios/Config/Local.Release.xcconfig"
  assert_mode_0600 "$repo/ios/Config/Local.Development.xcconfig"
  assert_mode_0600 "$repo/ios/Config/Local.Release.xcconfig"
  [[ -z "$(git -C "$repo" status --porcelain -- ios/Config/Local.Development.xcconfig ios/Config/Local.Release.xcconfig)" ]]
  grep -Fx -- 'COMPILATION_CACHE_LIMIT_SIZE=15G' "$qa/hydrate-ok" >/dev/null

  # Preserves existing regular worktree-local file without overwriting.
  printf 'DEVELOPMENT_TEAM = WORKTREELOCAL\n' > "$repo/ios/Config/Local.Development.xcconfig"
  XDG_CONFIG_HOME="$xdg" OUT="$qa/hydrate-preserve" bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ "$(cat "$repo/ios/Config/Local.Development.xcconfig")" == 'DEVELOPMENT_TEAM = WORKTREELOCAL' ]]

  # --configure-xcode hydrates missing host configs too.
  rm -f "$repo/ios/Config/Local.Development.xcconfig" "$repo/ios/Config/Local.Release.xcconfig"
  XDG_CONFIG_HOME="$xdg" bash "$repo/scripts/readerpod-xcodebuild.sh" --configure-xcode >/dev/null
  assert_mode_0600 "$repo/ios/Config/Local.Development.xcconfig"
  assert_mode_0600 "$repo/ios/Config/Local.Release.xcconfig"
  [[ "$(cat "$repo/ios/Config/LocalWorktreeCache.xcconfig")" == 'READERPOD_LOCAL_CACHE = YES' ]]

  # Fail-closed when target is not gitignored.
  rm -f "$repo/ios/Config/Local.Development.xcconfig" "$repo/ios/Config/Local.Release.xcconfig"
  printf 'DerivedData/\nios/Config/Local.Release.xcconfig\n' > "$repo/.gitignore"
  XDG_CONFIG_HOME="$xdg" deny hydrate-not-ignored bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ ! -e "$repo/ios/Config/Local.Development.xcconfig" && ! -e "$repo/ios/Config/Local.Release.xcconfig" ]]
  git -C "$repo" checkout -- .gitignore

  # Fail-closed when target is tracked in git index despite matching .gitignore.
  printf 'TRACKED_STUB = 1\n' > "$repo/ios/Config/Local.Development.xcconfig"
  git -C "$repo" add -f ios/Config/Local.Development.xcconfig
  rm -f "$repo/ios/Config/Local.Development.xcconfig"
  XDG_CONFIG_HOME="$xdg" deny hydrate-tracked bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ ! -e "$repo/ios/Config/Local.Development.xcconfig" ]]
  git -C "$repo" rm -q --cached ios/Config/Local.Development.xcconfig

  # Fail-closed when checkout is not a git repository and host config exists.
  XDG_CONFIG_HOME="$xdg" deny hydrate-non-git bash "$non_git/scripts/readerpod-xcodebuild.sh" build
  [[ ! -e "$non_git/ios/Config/Local.Development.xcconfig" ]]

  # Fail-closed when a host config file is a symlink (and no partial hydration of sibling file).
  printf 'SYMLINK_SOURCE = 1\n' > "$qa/symlink-source.xcconfig"
  rm -f "$xdg/readerpod/Local.Release.xcconfig"
  ln -s "$qa/symlink-source.xcconfig" "$xdg/readerpod/Local.Release.xcconfig"
  XDG_CONFIG_HOME="$xdg" deny hydrate-host-file-symlink bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ ! -e "$repo/ios/Config/Local.Development.xcconfig" && ! -e "$repo/ios/Config/Local.Release.xcconfig" ]]
  rm -f "$xdg/readerpod/Local.Release.xcconfig"
  printf 'READERPOD_PROD_CLERK_PUBLISHABLE_KEY = pk_fixture_only\n' > "$xdg/readerpod/Local.Release.xcconfig"

  # Fail-closed when host config dir or XDG_CONFIG_HOME is a symlink or relative path.
  mkdir -p "$qa/xdg-linked-dir"
  ln -s "$xdg/readerpod" "$qa/xdg-linked-dir/readerpod"
  XDG_CONFIG_HOME="$qa/xdg-linked-dir" deny hydrate-host-dir-symlink bash "$repo/scripts/readerpod-xcodebuild.sh" build
  ln -s "$xdg" "$qa/xdg-root-link"
  XDG_CONFIG_HOME="$qa/xdg-root-link" deny hydrate-xdg-root-symlink bash "$repo/scripts/readerpod-xcodebuild.sh" build
  XDG_CONFIG_HOME="$qa/xdg-root-link/" deny hydrate-xdg-root-symlink-slash bash "$repo/scripts/readerpod-xcodebuild.sh" build
  XDG_CONFIG_HOME="relative/xdg" deny hydrate-xdg-relative bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ ! -e "$repo/ios/Config/Local.Development.xcconfig" ]]

  # Fail-closed when worktree target file or ios/Config directory is a symlink.
  printf 'PROTECTED_TARGET = 1\n' > "$qa/protected-target.xcconfig"
  ln -s "$qa/protected-target.xcconfig" "$repo/ios/Config/Local.Development.xcconfig"
  XDG_CONFIG_HOME="$xdg" deny hydrate-worktree-file-symlink bash "$repo/scripts/readerpod-xcodebuild.sh" build
  [[ "$(cat "$qa/protected-target.xcconfig")" == 'PROTECTED_TARGET = 1' ]]
  rm -f "$repo/ios/Config/Local.Development.xcconfig"
  mv "$repo/ios/Config" "$repo/ios/Config.real"
  ln -s "$repo/ios/Config.real" "$repo/ios/Config"
  XDG_CONFIG_HOME="$xdg" deny hydrate-worktree-dir-symlink bash "$repo/scripts/readerpod-xcodebuild.sh" build
  rm -f "$repo/ios/Config"
  mv "$repo/ios/Config.real" "$repo/ios/Config"

  # Fallback to $HOME/.config/readerpod when XDG_CONFIG_HOME is unset.
  mkdir -p -m 700 "$HOME/.config/readerpod"
  cp "$xdg/readerpod/Local.Development.xcconfig" "$HOME/.config/readerpod/Local.Development.xcconfig"
  OUT="$qa/hydrate-home-fallback" bash "$repo/scripts/readerpod-xcodebuild.sh" build
  cmp -s "$HOME/.config/readerpod/Local.Development.xcconfig" "$repo/ios/Config/Local.Development.xcconfig"
  assert_mode_0600 "$repo/ios/Config/Local.Development.xcconfig"
  rm -rf "$HOME/.config"

  printf 'PASS: CAS size cap and host local xcconfig hydration (mock toolchain only)\n'
}

test_host_local_xcconfig_hydration
printf 'PASS: managed destination and output scheduling (mock toolchain only)\n'
