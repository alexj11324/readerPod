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
[[ $# == 1 && $1 == --reap-completed ]] || exit 90
printf 'mock wrapper received %s\n' "$1"
EOF
printf 'mock helper\n' > "$p/repo/scripts/readerpod-build-lifecycle.pl"
git -C "$p/repo" add scripts
git -C "$p/repo" -c user.name=fixture -c user.email=fixture@example.test commit -qm fixture
good=$(git -C "$p/repo" rev-parse HEAD)
[[ $(bash "$adapter" "$p/repo" "$good") == 'mock wrapper received --reap-completed' ]]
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
