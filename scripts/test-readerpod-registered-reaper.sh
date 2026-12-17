#!/usr/bin/env bash
set -euo pipefail
adapter="$(cd "$(dirname "$0")" && pwd -P)/readerpod-reap-registered.sh"
p=$(mktemp -d)
trap 'rm -rf -- "$p"' EXIT
p=$(cd "$p" && pwd -P)
mkdir -p "$p/repo/scripts" "$p/elsewhere"
bash -n "$adapter"
git init -q "$p/repo"
cat > "$p/repo/scripts/readerpod-xcodebuild.sh" <<'EOF'
#!/usr/bin/env bash
[[ $# == 2 && $1 == --reap-completed && $2 == $'print "verified helper\\n";\n' ]] || exit 90
/usr/bin/perl -e "$2"
printf 'mock wrapper received %s\n' "$1"
EOF
printf '%s\n' 'print "verified helper\n";' > "$p/repo/scripts/readerpod-build-lifecycle.pl"
git -C "$p/repo" add scripts
git -C "$p/repo" -c user.name=fixture -c user.email=fixture@example.test commit -qm fixture
good=$(git -C "$p/repo" rev-parse HEAD)
[[ $(bash "$adapter" "$p/repo" "$good") == $'verified helper\nmock wrapper received --reap-completed' ]]
# Swap both synthetic mutable scripts after the final live-path hash.
# The immutable executable bytes must still print the original markers.
mkdir "$p/bin"
export REAL_GIT="$(command -v git)" FAKE_REPO="$p/repo"
cat > "$p/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ " $* " == *" cat-file blob "* ]]; then
  [[ "${GIT_NO_REPLACE_OBJECTS:-}" == 1 && "${!#}" =~ ^[0-9a-f]{40}$ ]] || exit 97
  exec "$REAL_GIT" "$@"
fi
if [[ " $* " == *" hash-object "* && "${!#}" == "$FAKE_REPO/scripts/readerpod-build-lifecycle.pl" ]]; then
  result="$("$REAL_GIT" "$@")"
  printf '%s\n' 'echo MUTABLE_WRAPPER_RAN; exit 95' > "$FAKE_REPO/scripts/readerpod-xcodebuild.sh"
  printf '%s\n' 'print "MUTABLE_HELPER_RAN"; exit 96;' > "$FAKE_REPO/scripts/readerpod-build-lifecycle.pl"
  printf '%s\n' "$result"
else
  exec "$REAL_GIT" "$@"
fi
EOF
chmod +x "$p/bin/git"
race="$(PATH="$p/bin:$PATH" bash "$adapter" "$p/repo" "$good")"
[[ "$race" == $'verified helper\nmock wrapper received --reap-completed' ]]
grep -q MUTABLE_WRAPPER "$p/repo/scripts/readerpod-xcodebuild.sh"
grep -q MUTABLE_HELPER "$p/repo/scripts/readerpod-build-lifecycle.pl"
git -C "$p/repo" checkout -- scripts
denied() {
  local code=0
  bash "$adapter" "$@" > "$p/check.log" 2>&1 || code=$?
  [[ $code == 75 ]] && ! grep -q 'mock wrapper received' "$p/check.log"
}
denied "$p/repo" 0000000000000000000000000000000000000000
ln -s "$p/repo" "$p/alias"
denied "$p/alias" "$good"
denied "$p/repo/scripts" "$good"
printf 'changed helper\n' >> "$p/repo/scripts/readerpod-build-lifecycle.pl"
denied "$p/repo" "$good"
git -C "$p/repo" checkout -- scripts/readerpod-build-lifecycle.pl
cp "$p/repo/scripts/readerpod-xcodebuild.sh" "$p/elsewhere/wrapper"
rm "$p/repo/scripts/readerpod-xcodebuild.sh"
ln -s "$p/elsewhere/wrapper" "$p/repo/scripts/readerpod-xcodebuild.sh"
denied "$p/repo" "$good"
printf 'PASS: registered mocked call and 5 refusal paths; no real cleanup\n'
