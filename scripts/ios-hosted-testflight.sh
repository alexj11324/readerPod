#!/usr/bin/env bash
# Owner-approved hosted entry only; existing upload script remains the archive owner.
set -euo pipefail
umask 077
ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"
(
  unset ASC_TEAM_PRIVATE_KEY_P8 ASC_KEY_ID ASC_ISSUER_ID READERPOD_PROD_CLERK_PUBLISHABLE_KEY READERPOD_PROD_POSTHOG_PROJECT_TOKEN READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY
  python3 -B scripts/ios-hosted-release-gate.py
)
# Keep the read-only GitHub token out of key materialization, ASC and Xcode.
# Only the existing owner receives it on a closed-after-read private FD, then
# temporarily scopes it to authority rechecks. It is never an argument or log.
[[ -n "${GH_TOKEN:-}" ]] || { echo 'HOLD: missing GitHub authority token.'; exit 1; }
unset authority_token
authority_token="$GH_TOKEN"
unset GH_TOKEN GITHUB_TOKEN
[[ "${HOSTED_RELEASE_ENV_READY:-}" == true ]] || { echo 'HOLD: dedicated release environment has not been approved and configured.'; exit 1; }
private_dir="$(mktemp -d "${RUNNER_TEMP:?missing runner temp}/readerpod-signed.XXXXXX")"
cleanup() { rm -rf -- "$private_dir"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# The only raw team key is an environment field from the dedicated environment;
# materialize it into one runner-owned mode-0600 file, never CLI arguments or output.
export ASC_PRIVATE_KEY_PATH="$private_dir/AuthKey.p8"
python3 -B - "$ASC_PRIVATE_KEY_PATH" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("hosted_release_gate", "scripts/ios-hosted-release-gate.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
try:
    key = mod.credential_input(os.environ)
    fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as out:
        out.write(key)
except mod.Hold as exc:
    sys.exit("HOLD: " + str(exc))
PY
unset ASC_TEAM_PRIVATE_KEY_P8 ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_BEARER_TOKEN ASC_PROFILE ASC_CONFIG_PATH
openssl pkey -in "$ASC_PRIVATE_KEY_PATH" -check -noout > /dev/null 2>&1 || { echo 'HOLD: invalid ASC private key file (redacted).'; exit 1; }
export ASC_KEY_TYPE=team ASC_BYPASS_KEYCHAIN=1 ASC_STRICT_AUTH=true DO_NOT_TRACK=1
# The pinned ASC CLI explicitly supports a non-existent absolute config path
# to disable ancestor/global config lookup, even when its keychain is bypassed.
export ASC_CONFIG_PATH="$private_dir/asc-unused-config.json"
# Fresh hosted storage; do not use ambient stored CLI or Xcode release config.
export XDG_CONFIG_HOME="$private_dir/config" TMPDIR="$private_dir"
mkdir -m 700 "$XDG_CONFIG_HOME"
[[ ! -e "$ASC_CONFIG_PATH" && ! -L "$ASC_CONFIG_PATH" ]] || { echo 'HOLD: isolated ASC config path unexpectedly exists.'; exit 1; }
# Do not publish raw Xcode/ASC logs or a signed archive in this public repository.
# Do not retry on failure: export might already have uploaded an ASC build.
log="$private_dir/release.log"
if ! bash scripts/ios-testflight-upload.sh --hosted-signing --no-fetch --ref "$RELEASE_SHA" --version "$RELEASE_MARKETING_VERSION" --build-number "$RELEASE_BUILD_NUMBER" --archive-path "$private_dir/ReaderPod.xcarchive" 3<<<"$authority_token" >"$log" 2>&1; then
  if grep -Fq 'Uploading verified Release archive' "$log"; then
    echo 'HOLD: export or ASC verification failed; upload may have occurred. Inspect ASC before any fresh dispatch.'
  elif grep -Fq 'Running 14-point Release Archive Safety Audit' "$log"; then
    echo 'HOLD: archive audit or pre-upload authority failed; no verified upload.'
  elif grep -Fq 'Archiving ReaderPod' "$log"; then
    echo 'HOLD: archive/signing failed; verify Apple team key role and signing resources. No upload.'
  else
    echo 'HOLD: release preflight or ASC access failed; no upload.'
  fi
  exit 1
fi
unset authority_token
# Emit only fixed, verified release metadata (no group labels, paths, keys or log artifacts).
python3 -B - "$log" "$RELEASE_SHA" "$RELEASE_MARKETING_VERSION" "$RELEASE_BUILD_NUMBER" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("hosted_release_gate", "scripts/ios-hosted-release-gate.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sha, version, build = sys.argv[2:]
try:
    app, asc_build = mod.validated_summary(Path(sys.argv[1]).read_text(errors="replace"), sha, version, build)
except mod.Hold as exc:
    sys.exit("HOLD: " + str(exc))
print(f"PASS: {sha} ReaderPod {version} ({build}), ASC app {app}, build {asc_build}, archive audit 14/14, VALID, IN_BETA_TESTING. App Review not submitted.")
PY
