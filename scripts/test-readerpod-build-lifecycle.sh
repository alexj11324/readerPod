#!/usr/bin/env bash
set -euo pipefail

src="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/scripts/readerpod-xcodebuild.sh"
fixture="$(mktemp -d)"
fixture="$(cd -P "$fixture" && pwd -P)"
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture"/{work/scripts,work/ios,bin,home}
# Rewrite executable names only in the disposable fixture copies. The
# production launcher takes no PATH/env override for these binaries.
sed -e 's|/usr/bin/xcodebuild|xcodebuild|g' -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' "$src" > "$fixture/work/scripts/readerpod-xcodebuild.sh"
sed -e "s|'/bin/df'|'df'|g" -e "s|'/usr/bin/pgrep'|'pgrep'|g" \
  -e "s|'/usr/bin/xcodebuild'|'xcodebuild'|g" \
  -e 's|(getpwuid($>))\[7\]|$ENV{HOME}|' \
  "${src%/*}/readerpod-build-lifecycle.pl" > "$fixture/work/scripts/readerpod-build-lifecycle.pl"
grep -F 'result_path" xcodebuild -project' "$fixture/work/scripts/readerpod-xcodebuild.sh" >/dev/null
grep -F "'-|', 'df'" "$fixture/work/scripts/readerpod-build-lifecycle.pl" >/dev/null
grep -F "system('pgrep'" "$fixture/work/scripts/readerpod-build-lifecycle.pl" >/dev/null
export HOME="$fixture/home" PATH="$fixture/bin:$PATH"
export STUB_OUTPUT="$fixture/arguments" STUB_FREE=41943040 STUB_PROCESS=1 STUB_EXIT=0
export STUB_WRAPPER="$fixture/work/scripts/readerpod-xcodebuild.sh"
export STUB_BUILD=bash
base="$fixture/work/DerivedData"
pin="$base/TestResults/layout.fixture/readerpod-layout-stability.xcresult"
lease="$HOME/Library/Caches/app.readerpod.xcode/managed-build-v1.lock"
cat > "$fixture/bin/df" <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem Blocks Used Available Capacity Mounted on\nfixture 1 0 %s 0%% /\n' "$STUB_FREE"
EOF
cat > "$fixture/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
exit "$STUB_PROCESS"
EOF
cat > "$fixture/bin/xcodebuild" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$STUB_OUTPUT"
if [[ "${STUB_EXTRA:-0}" == 1 ]]; then printf 'owned fixture\n' > "${TMPDIR}leftover"; fi
if [[ "${STUB_NESTED:-0}" == 1 ]]; then
  STUB_NESTED=0 "$STUB_BUILD" "$STUB_WRAPPER" build && exit 75
fi
exit "$STUB_EXIT"
EOF
chmod +x "$fixture/bin/"*
run() { bash "$STUB_WRAPPER" "$@"; }
deny_no_build() {
  : > "$STUB_OUTPUT"
  if run "$@" > /dev/null 2>&1; then
    echo 'Expected managed wrapper to refuse the fixture.' >&2
    exit 1
  fi
  [[ ! -s "$STUB_OUTPUT" ]]
}

READERPOD_MIN_FREE_GIB=1 STUB_FREE=31457279 deny_no_build test -resultBundlePath "$pin"
[[ ! -e "$base" && ! -e "$lease" ]]
XCODE_XCCONFIG_FILE="$fixture/external.xcconfig" deny_no_build build
[[ ! -e "$base" && ! -e "$lease" ]]
STUB_PROCESS=0 deny_no_build build
STUB_PROCESS=2 deny_no_build build
[[ ! -e "$lease" ]]
deny_no_build test -resultBundlePath "$fixture/out.xcresult"
deny_no_build test -resultBundlePath "$base/TestResults/../outside.xcresult"
deny_no_build test -resultBundlePath
deny_no_build build -derivedDataPath "$fixture/override"
deny_no_build clean
mkdir -p "$base/TestResults" "$fixture/unmanaged"
ln -s "$fixture/unmanaged" "$base/TestResults/linked"
deny_no_build test -resultBundlePath "$base/TestResults/linked/rejected.xcresult"
[[ ! -e "$fixture/unmanaged/rejected.xcresult" ]]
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
STUB_NESTED=1 run test -resultBundlePath "$pin"
[[ -d "$scratch/run-DeadX12345" && -d "$scratch/run-LiveX12345" ]]
[[ -f "$scratch/run-KeepX12345/keep" && -f "$base/ArchiveFixture.xcarchive/keep" ]]
scratch_dirs=("$scratch"/run-*)
[[ "${#scratch_dirs[@]}" == 5 && -d "$scratch/run-OopsX12345" && -d "$scratch/run-Mount12345" ]]
grep -Fx -- "$base" "$STUB_OUTPUT" >/dev/null
grep -Fx -- "$pin" "$STUB_OUTPUT" >/dev/null
[[ "$(grep -Fc -- '-derivedDataPath' "$STUB_OUTPUT")" == 1 && -f "$lease" ]]
mkdir "$pin"
deny_no_build test -resultBundlePath "$pin"
[[ -d "$pin" ]]
status=0
STUB_EXIT=61 run build || status=$?
scratch_dirs=("$scratch"/run-*)
[[ "$status" == 61 && -f "$lease" && -d "$pin" && "${#scratch_dirs[@]}" == 6 ]]
STUB_EXTRA=1 run build
scratch_dirs=("$scratch"/run-*)
[[ "${#scratch_dirs[@]}" == 7 ]]
echo 'PASS: local ReaderPod build lifecycle fixtures (fake Xcode only).'
