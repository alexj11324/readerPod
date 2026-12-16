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
  sed -e 's|/usr/bin/xcodebuild|xcodebuild|g' -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' "$homebase/scripts/readerpod-xcodebuild.sh" > "$qa/$w/scripts/readerpod-xcodebuild.sh"
  sed -e "s|'/bin/df'|'df'|g" -e "s|'/bin/ps'|'ps'|g" -e "s|'/usr/bin/xcrun'|'xcrun'|g" \
      -e "s|'/usr/sbin/lsof'|'lsof'|g" -e "s|'/usr/bin/xcodebuild'|'xcodebuild'|g" \
      -e 's|+ 180;|+ 4;|' -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' \
      "$homebase/scripts/readerpod-build-lifecycle.pl" > "$qa/$w/scripts/readerpod-build-lifecycle.pl"
done
export QA="$qa" HOME="$qa/home" PATH="$qa/bin:$PATH"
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
printf '[{"platform":"com.apple.platform.iphonesimulator","available":true,"identifier":"%s","name":"Fixture one","operatingSystemVersion":"27.3"},{"platform":"com.apple.platform.iphonesimulator","available":true,"identifier":"%s","name":"Fixture two","operatingSystemVersion":"27.3"}]' "$ONE" "$TWO"
EOF
cat > "$qa/bin/ps" <<'EOF'
#!/bin/bash
peer="${PEER:-}"
if [[ -n "${RACE:-}" && -e "$RACE" ]]; then peer="${RACE_PEER:-unknown}"; fi
if [[ "$1" == -axo ]]; then
  if [[ "${HANG_PROBE:-no}" == yes ]]; then sleep 15; fi
  printf '0 -1 kernel\n1 0 launchd\n%s 1 perl\n' "$PPID"
  if [[ -n "$peer" ]]; then printf '999999 1 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild\n'; fi
elif [[ "$1" == -ww ]]; then
  case "$peer" in
    distinct|unproven-output|managed-fd|managed-fd-replaced|managed-fd-unlocked) printf '/usr/bin/xcodebuild test -destination "platform=iOS Simulator,name=Fixture two" -derivedDataPath "%s/b/DerivedData"\n' "$QA" ;;
    shared) printf '/usr/bin/xcodebuild test -destination "platform=iOS Simulator,id=%s" -derivedDataPath "%s/a/DerivedData"\n' "$TWO" "$QA" ;;
    wrong) printf '/usr/bin/xcodebuild test -destination "platform=iOS,id=%s" -derivedDataPath "%s/b/DerivedData"\n' "$TWO" "$QA" ;;
    unknown) printf '/usr/bin/xcodebuild test -destination "platform=iOS,name=Unresolved" -derivedDataPath "%s/b/DerivedData"\n' "$QA" ;;
    settings) printf '/usr/bin/xcodebuild -showBuildSettings\n' ;;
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
    interrupt) kill -TERM "$(cat "$QA/scratch-test-supervisor")"; exit 1 ;;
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
cat > "$qa/bin/xcodebuild" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$OUT"
if [[ -n "${RACE:-}" ]]; then
  trap 'exit 85' INT TERM
  : > "$RACE"
fi
if [[ -n "${HOLD:-}" ]]; then
  while [[ ! -e "$HOLD" ]]; do sleep .04; done
fi
if [[ -n "${RECORD_TMP:-}" ]]; then printf '%s' "$TMPDIR" > "$RECORD_TMP"; fi
if [[ "${SCRATCH_PROBE:-}" == interrupt ]]; then printf '%s' "$PPID" > "$QA/scratch-test-supervisor"; fi
if [[ "${KEEP_SCRATCH:-0}" == 1 ]]; then
  mkdir -p "${TMPDIR}nested"
  printf owned > "${TMPDIR}nested/fixture"
fi
if [[ "${SCRATCH_CANARY:-}" == symlink ]]; then
  ln -s "$QA/user-bytes" "${TMPDIR}link"
elif [[ "${SCRATCH_CANARY:-}" == hardlink ]]; then
  ln "$QA/user-bytes" "${TMPDIR}link"
elif [[ "${SCRATCH_CANARY:-}" == evidence ]]; then
  mkdir "${TMPDIR}retained.xcresult"
  printf evidence > "${TMPDIR}retained.xcresult/witness"
elif [[ "${SCRATCH_CANARY:-}" == log ]]; then
  printf log-evidence > "${TMPDIR}build.log"
elif [[ "${SCRATCH_CANARY:-}" == evidence-directory ]]; then
  mkdir "${TMPDIR}evidence"
  printf untyped-evidence > "${TMPDIR}evidence/witness"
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

if [[ "${1-}" == "--ui-entrypoint-integrated" ]]; then
  cp "$homebase/scripts/ios-ui-regression-gate.sh" "$qa/a/scripts/ios-ui-regression-gate.sh"
  printf '#!/bin/bash\nexit 0\n' > "$qa/a/scripts/ios-architecture-guard.sh"
  printf '#!/bin/bash\nexit 0\n' > "$qa/bin/swiftlint"
  chmod +x "$qa/a/scripts/readerpod-xcodebuild.sh" "$qa/bin/swiftlint"
  ui_gate() { SIM_UDID="$ONE" bash "$qa/a/scripts/ios-ui-regression-gate.sh"; }
  OUT="$qa/ui-clean" ui_gate >"$qa/ui-clean.log" 2>&1
  [[ $(grep -Fxc "platform=iOS Simulator,id=$ONE" "$qa/ui-clean") == 1 ]]
  [[ $(grep -Fxc -- '-only-testing:ReaderPodUITests/ReaderPodLayoutStabilityUITests' "$qa/ui-clean") == 1 ]]
  PEER=distinct OUT="$qa/ui-distinct" ui_gate >"$qa/ui-distinct.log" 2>&1
  [[ $(grep -Fxc "platform=iOS Simulator,id=$ONE" "$qa/ui-distinct") == 1 ]]
  SIM_BOOTED=no deny ui-not-booted ui_gate
  grep -Fq 'selected simulator must already be booted' "$qa/ui-not-booted.log"
  PEER=shared deny ui-shared ui_gate
  grep -Fq 'ReaderPod build waiting: shared actual writable output' "$qa/ui-shared.log"
  PEER=unknown deny ui-unknown ui_gate
  grep -Fq 'ReaderPod build waiting: unknown active iOS destination' "$qa/ui-unknown.log"
  printf 'PASS: actual UI entrypoint and lifecycle (five mock toolchain scenarios only)\n'
  exit 0
fi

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
[[ "$(grep -Fc -- '-derivedDataPath' "$qa/managed-paths")" == 1 && -f "$lease" ]]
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
for canary in busy unavailable; do
  OUT="$qa/$canary" KEEP_SCRATCH=1 SCRATCH_PROBE="$canary" RECORD_TMP="$qa/$canary-dir" build
  [[ "$(cat "$(cat "$qa/$canary-dir")nested/fixture")" == owned ]]
done
for canary in symlink hardlink evidence log evidence-directory; do
  OUT="$qa/$canary" KEEP_SCRATCH=1 SCRATCH_CANARY="$canary" RECORD_TMP="$qa/$canary-dir" build
  [[ "$(cat "$(cat "$qa/$canary-dir")nested/fixture")" == owned ]]
done
[[ "$(cat "$qa/user-bytes")" == original-user-bytes ]]
[[ "$(cat "$(cat "$qa/evidence-dir")retained.xcresult/witness")" == evidence ]]
[[ "$(cat "$(cat "$qa/log-dir")build.log")" == log-evidence ]]
[[ "$(cat "$(cat "$qa/evidence-directory-dir")evidence/witness")" == untyped-evidence ]]
status=0
OUT="$qa/interrupted-scratch" KEEP_SCRATCH=1 SCRATCH_PROBE=interrupt RECORD_TMP="$qa/interrupted-dir" build || status=$?
[[ "$status" == 75 ]]
[[ "$(cat "$(cat "$qa/interrupted-dir")nested/fixture")" == owned ]]
[[ -f "$(cat "$qa/interrupted-dir").readerpod-managed-v1" ]]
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
FREE=31457279 deny low-capacity run a "$ONE"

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

status=0
RACE="$qa/foreign-started" HOLD="$qa/not-released" OUT="$qa/race" run a "$ONE" >"$qa/race.log" 2>&1 || status=$?
[[ "$status" == 75 && -f "$qa/foreign-started" ]]
grep -Fq 'protected stop (owned Xcode only): unknown active iOS destination' "$qa/race.log"
printf 'PASS: managed destination and output scheduling (mock toolchain only)\n'
