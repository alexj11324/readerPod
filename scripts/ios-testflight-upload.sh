#!/usr/bin/env bash
set -euo pipefail

# ReaderPod End-to-End Automated TestFlight Release & Verification Script
#
# Builds a clean Release .xcarchive from a detached temporary git worktree,
# runs a 14-point fail-closed Release Archive Safety Audit BEFORE uploading a
# single byte, uploads via xcodebuild -exportArchive, waits for Apple
# processing until processingState == VALID, verifies internal TestFlight
# distribution state == IN_BETA_TESTING (auto-attaching internal group(s) if
# needed), and prints a structured release summary.
#
# Never mutates the caller's working tree and never prints secret values.

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]:-$0}")"
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"

# Defaults (ReaderPod production App Store Connect identifiers)
GIT_REF="origin/main"
APP_ID="6844244508"
TEAM_ID="72UN4PF4BL"
VERSION_OVERRIDE=""
BUILD_NUMBER_OVERRIDE=""
INTERNAL_GROUP_ID=""
VERIFY_ARCHIVE_PATH=""
VERIFY_UPLOAD_ONLY=0
DRY_RUN=0
SKIP_WAIT=0
NO_FETCH=0
HOSTED_SIGNING=0
ARCHIVE_JOBS=""
ARCHIVE_PATH_OVERRIDE=""
WAIT_TIMEOUT="20m"
POLL_INTERVAL="15s"
VERIFY_RETRY_COUNT="${READERPOD_TF_VERIFY_RETRY_COUNT:-4}"
VERIFY_RETRY_DELAY="${READERPOD_TF_VERIFY_RETRY_DELAY:-5}"

# Cleanup state
REPO_ROOT=""
TMP_RUN_DIR=""
WORKTREE_DIR=""

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Automated, fail-closed TestFlight archive, audit, upload, and distribution
verification for ReaderPod iOS.

Options:
  --ref <git-ref>            Git ref to archive (default: origin/main)
  --app-id <id>              App Store Connect app ID (default: 6844244508)
  --team-id <id>             Apple Developer Team ID (default: 72UN4PF4BL)
  --version <marketing-ver>  Override MARKETING_VERSION (default: parsed from ios/project.yml)
  --build-number <n>         Override CFBundleVersion (default: queried via asc builds next-build-number)
  --internal-group-id <id>   Explicit internal TestFlight beta group ID to attach if not auto-distributed
  --verify-archive <path>    Run ONLY the 14-point Release Archive Safety Audit on an existing .xcarchive
  --verify-upload            Run ONLY the post-upload wait & IN_BETA_TESTING verification loop
  --archive-path <path>      Override output .xcarchive path
  --jobs <1|2>              Limit local archive concurrent build operations (default: Xcode)
  --wait-timeout <duration>  Timeout for asc builds wait (default: 20m)
  --poll-interval <duration> Poll interval for asc builds wait (default: 15s)
  --no-fetch                 Do not fetch origin before resolving --ref
  --hosted-signing           Trusted owner-only hosted release with approved ASC team-key provisioning
  --dry-run                  Print the resolved release plan without archiving or uploading
  --skip-wait                Skip post-upload processing wait & TestFlight verification (escape hatch)
  -h, --help                 Show this help message
EOF
}

log_info() {
  printf '[testflight] %s\n' "$*" >&2
}

log_warn() {
  printf '[testflight] WARN: %s\n' "$*" >&2
}

die() {
  printf '[testflight] ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  local exit_code=$?
  if [[ -n "$WORKTREE_DIR" && -d "$WORKTREE_DIR" ]]; then
    rm -f "$WORKTREE_DIR/ios/Config/Local.Release.xcconfig" >/dev/null 2>&1 || true
    if [[ -n "$REPO_ROOT" && -d "$REPO_ROOT" ]]; then
      git -C "$REPO_ROOT" worktree remove --force "$WORKTREE_DIR" >/dev/null 2>&1 || true
      git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    fi
  fi
  if [[ -n "$TMP_RUN_DIR" && -d "$TMP_RUN_DIR" ]]; then
    rm -rf -- "$TMP_RUN_DIR" >/dev/null 2>&1 || true
  fi
  exit "$exit_code"
}
trap cleanup EXIT

require_option_value() {
  local flag="$1"
  local remaining="$2"
  if (( remaining < 2 )); then
    die "Option ${flag} requires a value."
  fi
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --ref)
        require_option_value "$1" "$#"
        GIT_REF="$2"
        shift 2
        ;;
      --app-id)
        require_option_value "$1" "$#"
        APP_ID="$2"
        shift 2
        ;;
      --team-id)
        require_option_value "$1" "$#"
        TEAM_ID="$2"
        shift 2
        ;;
      --version)
        require_option_value "$1" "$#"
        VERSION_OVERRIDE="$2"
        shift 2
        ;;
      --build-number)
        require_option_value "$1" "$#"
        BUILD_NUMBER_OVERRIDE="$2"
        shift 2
        ;;
      --internal-group-id)
        require_option_value "$1" "$#"
        INTERNAL_GROUP_ID="$2"
        shift 2
        ;;
      --verify-archive)
        require_option_value "$1" "$#"
        VERIFY_ARCHIVE_PATH="$2"
        shift 2
        ;;
      --verify-upload)
        VERIFY_UPLOAD_ONLY=1
        shift
        ;;
      --archive-path)
        require_option_value "$1" "$#"
        ARCHIVE_PATH_OVERRIDE="$2"
        shift 2
        ;;
      --jobs)
        require_option_value "$1" "$#"
        [[ -z "$ARCHIVE_JOBS" ]] || die "--jobs can only be specified once."
        [[ "$2" == 1 || "$2" == 2 ]] || die "--jobs requires 1 or 2."
        ARCHIVE_JOBS="$2"
        shift 2
        ;;
      --wait-timeout)
        require_option_value "$1" "$#"
        WAIT_TIMEOUT="$2"
        shift 2
        ;;
      --poll-interval)
        require_option_value "$1" "$#"
        POLL_INTERVAL="$2"
        shift 2
        ;;
      --no-fetch)
        NO_FETCH=1
        shift
        ;;
      --hosted-signing)
        HOSTED_SIGNING=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --skip-wait)
        SKIP_WAIT=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument: $1 (use --help for usage)"
        ;;
    esac
  done
}

require_cmd() {
  local cmd="$1"
  local hint="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$hint" ]]; then
      die "Required command '${cmd}' not found in PATH. ${hint}"
    fi
    die "Required command '${cmd}' not found in PATH."
  fi
}

validate_inputs() {
  if [[ -n "$ARCHIVE_JOBS" && ( "$HOSTED_SIGNING" -eq 1 || -n "$VERIFY_ARCHIVE_PATH" || "$VERIFY_UPLOAD_ONLY" -eq 1 ) ]]; then
    die "--jobs is only supported for local archive (or its dry-run)."
  fi
  if [[ -n "$VERIFY_ARCHIVE_PATH" && "$VERIFY_UPLOAD_ONLY" -eq 1 ]]; then
    die "--verify-archive and --verify-upload cannot be combined."
  fi
  if [[ ! "$APP_ID" =~ ^[0-9]+$ ]]; then
    die "Invalid --app-id '${APP_ID}': expected numeric App Store Connect app ID."
  fi
  if [[ ! "$TEAM_ID" =~ ^[A-Za-z0-9]+$ ]]; then
    die "Invalid --team-id '${TEAM_ID}': expected alphanumeric Apple Team ID."
  fi
  if [[ -n "$VERSION_OVERRIDE" && ! "$VERSION_OVERRIDE" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    die "Invalid --version '${VERSION_OVERRIDE}': expected numeric marketing version (e.g. 1.0.1)."
  fi
  if [[ -n "$BUILD_NUMBER_OVERRIDE" && ! "$BUILD_NUMBER_OVERRIDE" =~ ^[1-9][0-9]*$ ]]; then
    die "Invalid --build-number '${BUILD_NUMBER_OVERRIDE}': expected positive integer (no quotes or whitespace)."
  fi
  if [[ ! "$VERIFY_RETRY_COUNT" =~ ^[1-9][0-9]*$ ]]; then
    die "Invalid READERPOD_TF_VERIFY_RETRY_COUNT '${VERIFY_RETRY_COUNT}': expected positive integer."
  fi
  if [[ ! "$VERIFY_RETRY_DELAY" =~ ^[0-9]+$ ]]; then
    die "Invalid READERPOD_TF_VERIFY_RETRY_DELAY '${VERIFY_RETRY_DELAY}': expected non-negative integer seconds."
  fi
}

resolve_repo_root() {
  local detected=""
  detected="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -n "$detected" && -d "$detected" ]]; then
    REPO_ROOT="$(cd -P "$detected" && pwd -P)"
    return 0
  fi
  if [[ -f "$SCRIPT_DIR/../ios/project.yml" ]]; then
    REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"
    return 0
  fi
  REPO_ROOT=""
}

parse_marketing_version_from_stream() {
  python3 -c '
import re, sys

text = sys.stdin.read()
versions = []
for raw_line in text.splitlines():
    line = raw_line.split("#", 1)[0]
    m = re.match(r"^\s*MARKETING_VERSION\s*:\s*(.+?)\s*$", line)
    if not m:
        continue
    val = m.group(1).strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("\"", "\x27"):
        val = val[1:-1]
    versions.append(val)

if not versions:
    sys.stderr.write("No MARKETING_VERSION found in ios/project.yml\n")
    sys.exit(1)

unique = sorted(set(versions))
if len(unique) != 1:
    sys.stderr.write(f"Conflicting MARKETING_VERSION entries in ios/project.yml: {unique}\n")
    sys.exit(1)

ver = unique[0]
if not re.match(r"^[0-9]+(\.[0-9]+){1,2}$", ver):
    sys.stderr.write(f"Invalid MARKETING_VERSION format in ios/project.yml: {ver!r}\n")
    sys.exit(1)

print(ver)
'
}

resolve_marketing_version() {
  local commit_sha="${1:-}"
  if [[ -n "$VERSION_OVERRIDE" ]]; then
    printf '%s\n' "$VERSION_OVERRIDE"
    return 0
  fi
  if [[ -n "$commit_sha" && -n "$REPO_ROOT" ]]; then
    git -C "$REPO_ROOT" show "${commit_sha}:ios/project.yml" | parse_marketing_version_from_stream
    return 0
  fi
  if [[ -n "$REPO_ROOT" && -f "$REPO_ROOT/ios/project.yml" ]]; then
    parse_marketing_version_from_stream < "$REPO_ROOT/ios/project.yml"
    return 0
  fi
  die "Unable to determine MARKETING_VERSION: pass --version explicitly or run inside the ReaderPod repository."
}

resolve_git_commit() {
  [[ -n "$REPO_ROOT" ]] || die "Must run inside a git repository to resolve --ref '${GIT_REF}'."
  if [[ "$NO_FETCH" -eq 0 && "$GIT_REF" == origin/* ]]; then
    if git -C "$REPO_ROOT" remote get-url origin >/dev/null 2>&1; then
      local remote_branch="${GIT_REF#origin/}"
      if [[ "$DRY_RUN" -eq 0 ]] || ! git -C "$REPO_ROOT" rev-parse --verify "${GIT_REF}^{commit}" >/dev/null 2>&1; then
        log_info "Fetching origin/${remote_branch}..."
        git -C "$REPO_ROOT" fetch --no-tags origin "$remote_branch" >/dev/null
      fi
    fi
  fi
  local sha=""
  sha="$(git -C "$REPO_ROOT" rev-parse --verify "${GIT_REF}^{commit}" 2>/dev/null || true)"
  [[ -n "$sha" ]] || die "Cannot resolve git ref '${GIT_REF}' to a commit."
  printf '%s\n' "$sha"
}

resolve_host_release_xcconfig_path() {
  local config_base=""
  if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
    config_base="$XDG_CONFIG_HOME"
    [[ "$config_base" == /* ]] || die "Refusing non-absolute XDG_CONFIG_HOME."
    while [[ "$config_base" != "/" && "$config_base" == */ ]]; do
      config_base="${config_base%/}"
    done
  else
    [[ -n "${HOME:-}" && "$HOME" == /* ]] || die "HOME is unset or non-absolute."
    config_base="${HOME%/}/.config"
  fi
  if [[ -L "$config_base" || ( -e "$config_base" && ! -d "$config_base" ) ]]; then
    die "Refusing symlinked or non-directory config root."
  fi
  local host_dir="${config_base}/readerpod"
  if [[ -L "$host_dir" || ( -e "$host_dir" && ! -d "$host_dir" ) ]]; then
    die "Refusing symlinked or non-directory readerpod config directory."
  fi
  local src="${host_dir}/Local.Release.xcconfig"
  if [[ -L "$src" || ( -e "$src" && ! -f "$src" ) ]]; then
    die "Refusing symlinked or non-regular host Local.Release.xcconfig."
  fi
  printf '%s\n' "$src"
}

has_env_prod_keys() {
  [[ -n "${READERPOD_PROD_CLERK_PUBLISHABLE_KEY:-}" ]] \
    && [[ -n "${READERPOD_PROD_POSTHOG_PROJECT_TOKEN:-}" ]] \
    && [[ -n "${READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY:-}" ]]
}

hydrate_release_xcconfig() {
  local worktree="$1"
  local src="$2"
  local dst_dir="${worktree}/ios/Config"
  local dst="${dst_dir}/Local.Release.xcconfig"

  if [[ ! -f "$src" ]]; then
    if has_env_prod_keys; then
      log_info "Host Local.Release.xcconfig absent; using READERPOD_PROD_* environment variables (redacted)."
      return 0
    fi
    die "Missing host Release config (${src}) and READERPOD_PROD_* environment variables are not all set."
  fi

  if [[ -L "${worktree}/ios" || ! -d "${worktree}/ios" || -L "$dst_dir" || ! -d "$dst_dir" ]]; then
    die "Refusing symlinked or missing worktree ios/Config directory."
  fi
  if [[ -L "$dst" || ( -e "$dst" && ! -f "$dst" ) ]]; then
    die "Refusing symlinked or non-regular destination Local.Release.xcconfig."
  fi
  if ! git -C "$worktree" check-ignore -q -- "ios/Config/Local.Release.xcconfig"; then
    die "Refusing to hydrate non-gitignored ios/Config/Local.Release.xcconfig."
  fi
  if git -C "$worktree" ls-files --error-unmatch -- "ios/Config/Local.Release.xcconfig" >/dev/null 2>&1; then
    die "Refusing to overwrite git-tracked ios/Config/Local.Release.xcconfig."
  fi

  python3 - "$src" "$dst" <<'PY'
import os
import stat
import sys
import tempfile

src, dst = sys.argv[1], sys.argv[2]
flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(src, flags)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        raise RuntimeError("Host Local.Release.xcconfig is not a regular file")
    fin_fd, fd = fd, None
    with os.fdopen(fin_fd, "rb") as fin:
        data = fin.read()
finally:
    if fd is not None:
        os.close(fd)

dst_dir = os.path.dirname(dst)
tmp_fd, tmp_path = tempfile.mkstemp(prefix=".Local.Release.xcconfig.", dir=dst_dir)
try:
    os.fchmod(tmp_fd, 0o600)
    with os.fdopen(tmp_fd, "wb") as fout:
        fout.write(data)
    os.replace(tmp_path, dst)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
  log_info "Hydrated Local.Release.xcconfig into detached worktree (mode 0600, contents redacted)."
}

query_next_build_number() {
  local app_id="$1"
  local version="$2"
  require_cmd asc "Install App Store Connect CLI ('brew install asc') or pass --build-number explicitly."

  local raw_json=""
  if ! raw_json="$(asc builds next-build-number --app "$app_id" --version "$version" --platform IOS --output json)"; then
    die "Failed to query next build number via 'asc builds next-build-number'."
  fi

  local next_num=""
  next_num="$(python3 - "$raw_json" <<'PY'
import json, re, sys

try:
    doc = json.loads(sys.argv[1])
except Exception as exc:
    sys.stderr.write(f"Malformed JSON from asc builds next-build-number: {exc}\n")
    sys.exit(1)

val = doc.get("nextBuildNumber")
if val is None and isinstance(doc.get("data"), dict):
    val = doc["data"].get("nextBuildNumber")
if isinstance(val, int) and not isinstance(val, bool):
    val = str(val)
if not isinstance(val, str) or not re.match(r"^[1-9][0-9]*$", val):
    sys.stderr.write(f"Invalid or missing nextBuildNumber in asc response: {val!r}\n")
    sys.exit(1)
print(val)
PY
)" || die "Could not parse nextBuildNumber from 'asc builds next-build-number'."

  printf '%s\n' "$next_num"
}

fetch_internal_groups_json() {
  local app_id="$1"
  require_cmd asc "Install App Store Connect CLI ('brew install asc')."
  local raw_json=""
  if ! raw_json="$(asc testflight groups list --app "$app_id" --internal --output json)"; then
    die "Failed to list internal TestFlight groups via 'asc testflight groups list'."
  fi
  printf '%s\n' "$raw_json"
}

inspect_internal_groups() {
  local groups_json="$1"
  local explicit_group_id="$2"
  python3 - "$groups_json" "$explicit_group_id" <<'PY'
import json, sys

raw_json, explicit_id = sys.argv[1], sys.argv[2]
try:
    doc = json.loads(raw_json)
except Exception as exc:
    sys.stderr.write(f"Malformed JSON from asc testflight groups list: {exc}\n")
    sys.exit(1)

items = doc.get("data")
if items is None:
    items = doc.get("groups")
if not isinstance(items, list):
    sys.stderr.write("Unexpected JSON schema from asc testflight groups list (missing data/groups list)\n")
    sys.exit(1)

internal_groups = []
for item in items:
    if not isinstance(item, dict):
        continue
    attrs = item.get("attributes") if isinstance(item.get("attributes"), dict) else item
    is_internal = attrs.get("isInternalGroup")
    group_type = attrs.get("type")
    if is_internal is False or (isinstance(group_type, str) and group_type.lower() == "external"):
        continue
    gid = item.get("id")
    if not isinstance(gid, str) or not gid.strip():
        continue
    name = attrs.get("name") or gid
    all_builds = bool(attrs.get("hasAccessToAllBuilds", False))
    internal_groups.append({
        "id": gid.strip(),
        "name": str(name),
        "hasAccessToAllBuilds": all_builds,
    })

if not internal_groups:
    sys.stderr.write("No internal TestFlight beta groups found for this app.\n")
    sys.exit(1)

if explicit_id:
    matched = [g for g in internal_groups if g["id"] == explicit_id]
    if not matched:
        valid_ids = ", ".join(f"{g['name']}={g['id']}" for g in internal_groups)
        sys.stderr.write(
            f"Explicit --internal-group-id '{explicit_id}' is not an internal group for this app "
            f"(available internal groups: {valid_ids}).\n"
        )
        sys.exit(1)

auto_groups = [g for g in internal_groups if g["hasAccessToAllBuilds"]]
manual_groups = [g for g in internal_groups if not g["hasAccessToAllBuilds"]]

if explicit_id:
    attach_ids = [explicit_id]
elif manual_groups:
    attach_ids = [g["id"] for g in manual_groups]
else:
    attach_ids = [g["id"] for g in internal_groups]

summary = "; ".join(
    f"{g['name']} ({g['id']}, hasAccessToAllBuilds={'true' if g['hasAccessToAllBuilds'] else 'false'})"
    for g in internal_groups
)

print(json.dumps({
    "count": len(internal_groups),
    "autoCount": len(auto_groups),
    "manualCount": len(manual_groups),
    "hasAutoGroup": len(auto_groups) > 0,
    "attachGroupIds": ",".join(attach_ids),
    "summary": summary,
}))
PY
}

# 14-Point Fail-Closed Release Archive Safety Audit.
# NEVER prints secret values (CLERK_PUBLISHABLE_KEY, REVENUECAT_PUBLIC_API_KEY, POSTHOG_PROJECT_TOKEN).
audit_release_archive() {
  local archive_path="$1"
  local expected_version="$2"
  local expected_build_number="$3"

  log_info "Running 14-point Release Archive Safety Audit on: ${archive_path}"

  python3 - "$archive_path" "$expected_version" "$expected_build_number" <<'PY'
import os
import plistlib
import re
import sys

archive_path = sys.argv[1]
expected_version = sys.argv[2]
expected_build = sys.argv[3]

if not os.path.isdir(archive_path):
    sys.stderr.write(f"[audit] ERROR: Archive directory does not exist: {archive_path}\n")
    sys.exit(1)

products_dir = os.path.join(archive_path, "Products")
apps_dir = os.path.join(products_dir, "Applications")
app_bundle = os.path.join(apps_dir, "ReaderPod.app")
app_plist_path = os.path.join(app_bundle, "Info.plist")
share_bundle = os.path.join(app_bundle, "PlugIns", "ShareExtension.appex")
share_plist_path = os.path.join(share_bundle, "Info.plist")
dsym_path = os.path.join(archive_path, "dSYMs", "ReaderPod.app.dSYM")

def load_plist(path):
    if not os.path.isfile(path):
        return None, f"missing Info.plist at {path}"
    try:
        with open(path, "rb") as fh:
            data = plistlib.load(fh)
        if not isinstance(data, dict):
            return None, f"Info.plist root is not a dictionary: {path}"
        return data, None
    except Exception as exc:
        return None, f"failed to parse Info.plist ({path}): {exc}"

app_plist, app_err = load_plist(app_plist_path)
share_plist, share_err = load_plist(share_plist_path)

failures = 0

def record(idx, ok, detail):
    global failures
    status = "PASS" if ok else "FAIL"
    stream = sys.stdout if ok else sys.stderr
    stream.write(f"[audit] {status} [{idx:02d}/14]: {detail}\n")
    if not ok:
        failures += 1

def contains_forbidden_marker(val, markers):
    low = val.lower()
    return any(m in low for m in markers)

# 1. CFBundleIdentifier == "app.readerpod.ios"
if app_plist is None:
    record(1, False, f"ReaderPod.app Info.plist unreadable ({app_err})")
else:
    bid = app_plist.get("CFBundleIdentifier")
    ok = isinstance(bid, str) and bid == "app.readerpod.ios"
    record(1, ok, f"CFBundleIdentifier == 'app.readerpod.ios' (actual: {bid!r})")

# 2. CFBundleShortVersionString == expected marketing version
if app_plist is None:
    record(2, False, f"Cannot verify CFBundleShortVersionString ({app_err})")
else:
    short_ver = app_plist.get("CFBundleShortVersionString")
    ok = isinstance(short_ver, str) and short_ver == expected_version and "$(" not in short_ver
    record(2, ok, f"CFBundleShortVersionString == {expected_version!r} (actual: {short_ver!r})")

# 3. CFBundleVersion == expected build number (strict numeric string, rejects quoted \"7\" etc.)
resolved_app_build = None
if app_plist is None:
    record(3, False, f"Cannot verify CFBundleVersion ({app_err})")
else:
    build_ver = app_plist.get("CFBundleVersion")
    is_clean_numeric = isinstance(build_ver, str) and bool(re.match(r"^[1-9][0-9]*$", build_ver))
    if expected_build:
        ok = is_clean_numeric and build_ver == expected_build
        record(3, ok, f"CFBundleVersion == {expected_build!r} and strictly numeric (actual: {build_ver!r})")
    else:
        ok = is_clean_numeric
        record(3, ok, f"CFBundleVersion is strictly numeric positive integer (actual: {build_ver!r})")
    if is_clean_numeric:
        resolved_app_build = build_ver

# 4. ShareExtension CFBundleIdentifier == "app.readerpod.ios.share"
if share_plist is None:
    record(4, False, f"ShareExtension Info.plist unreadable ({share_err})")
else:
    share_bid = share_plist.get("CFBundleIdentifier")
    ok = isinstance(share_bid, str) and share_bid == "app.readerpod.ios.share"
    record(4, ok, f"ShareExtension CFBundleIdentifier == 'app.readerpod.ios.share' (actual: {share_bid!r})")

# 5. ShareExtension CFBundleVersion & CFBundleShortVersionString match expected version & build number
if share_plist is None:
    record(5, False, f"Cannot verify ShareExtension versions ({share_err})")
else:
    share_short = share_plist.get("CFBundleShortVersionString")
    share_build = share_plist.get("CFBundleVersion")
    target_build = expected_build or resolved_app_build
    share_build_clean = isinstance(share_build, str) and bool(re.match(r"^[1-9][0-9]*$", share_build))
    ok = (
        isinstance(share_short, str)
        and share_short == expected_version
        and share_build_clean
        and target_build is not None
        and share_build == target_build
    )
    record(
        5,
        ok,
        f"ShareExtension version/build == {expected_version!r} ({target_build!r}) "
        f"(actual: {share_short!r} ({share_build!r}))",
    )

# 6. API_BASE_URL == "https://getreaderpod.app/v1"
if app_plist is None:
    record(6, False, f"Cannot verify API_BASE_URL ({app_err})")
else:
    api_url = app_plist.get("API_BASE_URL")
    forbidden_hosts = ("preview.workers.dev", "orvilo-preview", "localhost", "127.0.0.1")
    ok = (
        isinstance(api_url, str)
        and api_url == "https://getreaderpod.app/v1"
        and not contains_forbidden_marker(api_url, forbidden_hosts)
    )
    record(6, ok, f"API_BASE_URL == 'https://getreaderpod.app/v1' (actual: {api_url!r})")

# 7. READERPOD_ENVIRONMENT == "production"
if app_plist is None:
    record(7, False, f"Cannot verify READERPOD_ENVIRONMENT ({app_err})")
else:
    env_val = app_plist.get("READERPOD_ENVIRONMENT")
    ok = isinstance(env_val, str) and env_val == "production"
    record(7, ok, f"READERPOD_ENVIRONMENT == 'production' (actual: {env_val!r})")

# 8. CLERK_PUBLISHABLE_KEY starts with pk_live_ (NEVER print secret value!)
if app_plist is None:
    record(8, False, f"Cannot verify CLERK_PUBLISHABLE_KEY ({app_err})")
else:
    clerk_key = app_plist.get("CLERK_PUBLISHABLE_KEY")
    if not isinstance(clerk_key, str) or not clerk_key.strip():
        record(8, False, "CLERK_PUBLISHABLE_KEY is missing or empty (value redacted)")
    elif "$(" in clerk_key:
        record(8, False, "CLERK_PUBLISHABLE_KEY contains unresolved Xcode build variable (value redacted)")
    elif contains_forbidden_marker(clerk_key, ("pk_test_", "sk_live_", "sk_test_", "whsec_", "placeholder", "example", "dummy")):
        record(8, False, "CLERK_PUBLISHABLE_KEY contains forbidden dev/secret/placeholder marker (value redacted)")
    elif not clerk_key.startswith("pk_live_") or len(clerk_key) <= len("pk_live_"):
        record(8, False, "CLERK_PUBLISHABLE_KEY does not start with 'pk_live_' (value redacted)")
    else:
        record(8, True, "CLERK_PUBLISHABLE_KEY has valid production prefix (pk_live_***, redacted)")

# 9. REVENUECAT_PUBLIC_API_KEY starts with appl_ (NEVER print secret value!)
if app_plist is None:
    record(9, False, f"Cannot verify REVENUECAT_PUBLIC_API_KEY ({app_err})")
else:
    rc_key = app_plist.get("REVENUECAT_PUBLIC_API_KEY")
    if not isinstance(rc_key, str) or not rc_key.strip():
        record(9, False, "REVENUECAT_PUBLIC_API_KEY is missing or empty (value redacted)")
    elif "$(" in rc_key:
        record(9, False, "REVENUECAT_PUBLIC_API_KEY contains unresolved Xcode build variable (value redacted)")
    elif contains_forbidden_marker(rc_key, ("test_", "sk_live_", "sk_test_", "placeholder", "example", "dummy")):
        record(9, False, "REVENUECAT_PUBLIC_API_KEY contains forbidden test/secret/placeholder marker (value redacted)")
    elif not rc_key.startswith("appl_") or len(rc_key) <= len("appl_"):
        record(9, False, "REVENUECAT_PUBLIC_API_KEY does not start with 'appl_' (value redacted)")
    else:
        record(9, True, "REVENUECAT_PUBLIC_API_KEY has valid production prefix (appl_***, redacted)")

# 10. POSTHOG_PROJECT_TOKEN non-empty and not containing placeholder (NEVER print secret value!)
if app_plist is None:
    record(10, False, f"Cannot verify POSTHOG_PROJECT_TOKEN ({app_err})")
else:
    ph_key = app_plist.get("POSTHOG_PROJECT_TOKEN")
    if not isinstance(ph_key, str) or not ph_key.strip():
        record(10, False, "POSTHOG_PROJECT_TOKEN is missing or empty (value redacted)")
    elif "$(" in ph_key:
        record(10, False, "POSTHOG_PROJECT_TOKEN contains unresolved Xcode build variable (value redacted)")
    elif contains_forbidden_marker(ph_key, ("placeholder", "example", "dummy", "sk_live_", "sk_test_")):
        record(10, False, "POSTHOG_PROJECT_TOKEN contains forbidden placeholder/secret marker (value redacted)")
    else:
        record(10, True, "POSTHOG_PROJECT_TOKEN is non-empty and free of placeholder markers (redacted)")

# 11. ITSAppUsesNonExemptEncryption == false (strict boolean False)
if app_plist is None:
    record(11, False, f"Cannot verify ITSAppUsesNonExemptEncryption ({app_err})")
else:
    enc = app_plist.get("ITSAppUsesNonExemptEncryption")
    ok = isinstance(enc, bool) and enc is False
    record(11, ok, f"ITSAppUsesNonExemptEncryption is boolean false (actual: {enc!r}, type={type(enc).__name__})")

# 12. >= 7 .lproj localization bundles present inside ReaderPod.app
if not os.path.isdir(app_bundle):
    record(12, False, f"ReaderPod.app directory missing at {app_bundle}")
else:
    lprojs = sorted(
        entry for entry in os.listdir(app_bundle)
        if entry.endswith(".lproj") and os.path.isdir(os.path.join(app_bundle, entry))
    )
    ok = len(lprojs) >= 7
    record(12, ok, f"Top-level .lproj bundles in ReaderPod.app >= 7 (found {len(lprojs)}: {', '.join(lprojs)})")

# 13. Zero bundled feed-directory-v1.json anywhere under Products/
if not os.path.isdir(products_dir):
    record(13, False, f"Products directory missing at {products_dir}")
else:
    found_feed_dirs = []
    for root, dirs, files in os.walk(products_dir):
        for name in files + dirs:
            if name.lower() == "feed-directory-v1.json":
                found_feed_dirs.append(os.path.relpath(os.path.join(root, name), archive_path))
    ok = len(found_feed_dirs) == 0
    if ok:
        record(13, True, "Zero bundled feed-directory-v1.json files under Products/")
    else:
        record(13, False, f"Forbidden bundled feed-directory-v1.json found: {', '.join(found_feed_dirs)}")

# 14. dSYMs/ReaderPod.app.dSYM exists AND zero .dSYM inside Products/Applications/ (TN3110)
has_archive_dsym = os.path.isdir(dsym_path)
misplaced_dsyms = []
if os.path.isdir(apps_dir):
    for root, dirs, files in os.walk(apps_dir):
        for d in list(dirs):
            if d.lower().endswith(".dsym"):
                misplaced_dsyms.append(os.path.relpath(os.path.join(root, d), archive_path))
        for f in files:
            if f.lower().endswith(".dsym"):
                misplaced_dsyms.append(os.path.relpath(os.path.join(root, f), archive_path))
ok_14 = has_archive_dsym and len(misplaced_dsyms) == 0
if ok_14:
    record(14, True, "dSYMs/ReaderPod.app.dSYM present and zero .dSYM inside Products/Applications/ (TN3110)")
else:
    reasons = []
    if not has_archive_dsym:
        reasons.append("missing dSYMs/ReaderPod.app.dSYM")
    if misplaced_dsyms:
        reasons.append(f"misplaced .dSYM in Products/Applications/: {', '.join(misplaced_dsyms)}")
    record(14, False, "; ".join(reasons))

if failures > 0:
    sys.stderr.write(f"[audit] FAILED: {failures} of 14 Release Archive Safety checks failed. Aborting before upload.\n")
    sys.exit(1)

sys.stdout.write("[audit] PASS: All 14 Release Archive Safety Audit checks passed.\n")
PY
}

write_export_options_plist() {
  local plist_path="$1"
  local team_id="$2"
  cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key>
	<string>upload</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>method</key>
	<string>app-store-connect</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>teamID</key>
	<string>${team_id}</string>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
EOF
}

parse_wait_result() {
  local raw_json="$1"
  python3 - "$raw_json" <<'PY'
import json, sys

try:
    doc = json.loads(sys.argv[1])
except Exception as exc:
    sys.stderr.write(f"Malformed JSON from asc builds wait: {exc}\n")
    sys.exit(1)

data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
attrs = data.get("attributes") if isinstance(data.get("attributes"), dict) else {}

build_id = doc.get("buildId") or data.get("id") or ""
processing_state = doc.get("processingState") or attrs.get("processingState") or ""

if not isinstance(build_id, str) or not build_id.strip():
    sys.stderr.write("Missing buildId in asc builds wait JSON output\n")
    sys.exit(1)
if not isinstance(processing_state, str) or not processing_state.strip():
    sys.stderr.write("Missing processingState in asc builds wait JSON output\n")
    sys.exit(1)

print(f"{build_id.strip()}\t{processing_state.strip()}")
PY
}

query_internal_build_state() {
  local build_id="$1"
  local raw_json=""
  if ! raw_json="$(asc builds build-beta-detail view --build-id "$build_id" --output json)"; then
    die "Failed to query build beta detail for build ${build_id}."
  fi
  python3 - "$raw_json" <<'PY'
import json, sys

try:
    doc = json.loads(sys.argv[1])
except Exception as exc:
    sys.stderr.write(f"Malformed JSON from asc builds build-beta-detail view: {exc}\n")
    sys.exit(1)

data = doc.get("data") if isinstance(doc.get("data"), dict) else doc
attrs = data.get("attributes") if isinstance(data.get("attributes"), dict) else data
state = attrs.get("internalBuildState")
if not isinstance(state, str) or not state.strip():
    sys.stderr.write(f"Missing internalBuildState in build-beta-detail response: {doc!r}\n")
    sys.exit(1)
print(state.strip())
PY
}

format_active_internal_groups() {
  local build_id="$1"
  local fallback_summary="$2"
  local raw_json=""
  if raw_json="$(asc testflight groups list --build-id "$build_id" --internal --output json 2>/dev/null)"; then
    local formatted=""
    formatted="$(python3 - "$raw_json" <<'PY'
import json, sys

try:
    doc = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)

groups = doc.get("groups")
if groups is None:
    groups = doc.get("data")
if not isinstance(groups, list) or not groups:
    sys.exit(1)

parts = []
for g in groups:
    if not isinstance(g, dict):
        continue
    attrs = g.get("attributes") if isinstance(g.get("attributes"), dict) else g
    gid = g.get("id") or ""
    name = attrs.get("name") or gid
    all_builds = bool(attrs.get("hasAccessToAllBuilds", False))
    membership = attrs.get("membership")
    extra = f"hasAccessToAllBuilds={'true' if all_builds else 'false'}"
    if membership:
        extra = f"{extra}, membership={membership}"
    parts.append(f"{name} ({gid}, {extra})")

if not parts:
    sys.exit(1)
print("; ".join(parts))
PY
)" || true
    if [[ -n "$formatted" ]]; then
      printf '%s\n' "$formatted"
      return 0
    fi
  fi
  printf '%s\n' "$fallback_summary"
}

verify_post_upload_distribution() {
  local app_id="$1"
  local version="$2"
  local build_number="$3"
  local commit_sha="$4"
  local archive_path="$5"
  local group_meta_json="$6"

  require_cmd asc "Install App Store Connect CLI ('brew install asc')."

  log_info "Waiting for App Store Connect processing (app=${app_id}, version=${version}, build=${build_number}, platform=IOS)..."
  local wait_stdout=""
  if ! wait_stdout="$(asc builds wait \
    --app "$app_id" \
    --version "$version" \
    --build-number "$build_number" \
    --platform IOS \
    --fail-on-invalid \
    --timeout "$WAIT_TIMEOUT" \
    --poll-interval "$POLL_INTERVAL" \
    --output json)"; then
    die "asc builds wait failed for ${version} (${build_number}). Build did not reach VALID."
  fi

  local parsed=""
  parsed="$(parse_wait_result "$wait_stdout")" || die "Unable to parse asc builds wait response."
  local build_id="${parsed%%$'\t'*}"
  local processing_state="${parsed#*$'\t'}"

  if [[ "$processing_state" != "VALID" ]]; then
    die "Build ${version} (${build_number}) [id=${build_id}] reached terminal/non-VALID processingState='${processing_state}'. Failing closed."
  fi
  log_info "Build processing verified: buildId=${build_id}, processingState=${processing_state}"

  local internal_state=""
  internal_state="$(query_internal_build_state "$build_id")"
  log_info "Initial internalBuildState=${internal_state}"

  local attach_group_ids=""
  local fallback_group_summary=""
  attach_group_ids="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["attachGroupIds"])' "$group_meta_json")"
  fallback_group_summary="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"])' "$group_meta_json")"

  if [[ "$internal_state" != "IN_BETA_TESTING" ]]; then
    if [[ -z "$attach_group_ids" ]]; then
      die "internalBuildState='${internal_state}' and no internal TestFlight group IDs available to attach."
    fi
    log_info "internalBuildState is '${internal_state}' (expected IN_BETA_TESTING); attaching internal group(s): ${attach_group_ids}"
    if ! asc builds add-groups --build-id "$build_id" --group "$attach_group_ids" --output json >/dev/null; then
      die "Failed to attach internal TestFlight group(s) '${attach_group_ids}' to build ${build_id}."
    fi

    local attempt=1
    while (( attempt <= VERIFY_RETRY_COUNT )); do
      internal_state="$(query_internal_build_state "$build_id")"
      log_info "Post-attach verification attempt ${attempt}/${VERIFY_RETRY_COUNT}: internalBuildState=${internal_state}"
      if [[ "$internal_state" == "IN_BETA_TESTING" ]]; then
        break
      fi
      if (( attempt < VERIFY_RETRY_COUNT && VERIFY_RETRY_DELAY > 0 )); then
        sleep "$VERIFY_RETRY_DELAY"
      fi
      attempt=$((attempt + 1))
    done
  fi

  if [[ "$internal_state" != "IN_BETA_TESTING" ]]; then
    die "Build ${version} (${build_number}) [id=${build_id}] failed TestFlight distribution check: internalBuildState='${internal_state}' (expected IN_BETA_TESTING)."
  fi

  local active_groups=""
  active_groups="$(format_active_internal_groups "$build_id" "$fallback_group_summary")"

  printf '\n'
  printf '================================================================\n'
  printf 'ReaderPod TestFlight Release Summary\n'
  printf '================================================================\n'
  printf 'Commit SHA           : %s\n' "$commit_sha"
  printf 'Version (Build)      : %s (%s)\n' "$version" "$build_number"
  printf 'App Store Connect ID : %s\n' "$app_id"
  printf 'ASC Build ID         : %s\n' "$build_id"
  printf 'Processing State     : %s\n' "$processing_state"
  printf 'Internal Build State : %s\n' "$internal_state"
  printf 'Active Internal Group: %s\n' "$active_groups"
  printf 'Archive Path         : %s\n' "$archive_path"
  printf '================================================================\n'
}

# Hosted signing is an explicit, isolated mode of the same archive owner.
# The standard local signing path and all 14 archive checks remain unchanged.
validate_hosted_signing() {
  [[ "$GIT_REF" == "${RELEASE_SHA:-}" && "$NO_FETCH" -eq 1 && "$SKIP_WAIT" -eq 0 \
    && "$DRY_RUN" -eq 0 && "$VERIFY_UPLOAD_ONLY" -eq 0 && -z "$VERIFY_ARCHIVE_PATH" \
    && -n "$VERSION_OVERRIDE" && "$VERSION_OVERRIDE" == "${RELEASE_MARKETING_VERSION:-}" \
    && -n "$BUILD_NUMBER_OVERRIDE" && "$BUILD_NUMBER_OVERRIDE" == "${RELEASE_BUILD_NUMBER:-}" && -z "$INTERNAL_GROUP_ID" \
    && "$APP_ID" == "6844244508" && "$TEAM_ID" == "72UN4PF4BL" ]] \
    || die "Hosted signing requires the exact trusted-main full release with default app/team and verification."
  [[ "${ASC_KEY_TYPE:-}" == team && "${ASC_KEY_ID:-}" =~ ^[A-Z0-9]{10}$ \
    && "${ASC_ISSUER_ID:-}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ \
    && "${ASC_PRIVATE_KEY_PATH:-}" == /* && -f "$ASC_PRIVATE_KEY_PATH" && ! -L "$ASC_PRIVATE_KEY_PATH" ]] \
    || die "Hosted ASC team signing configuration missing or invalid (values redacted)."
  python3 - "$ASC_PRIVATE_KEY_PATH" <<'PYKEY'
import os, stat, sys
s = os.stat(sys.argv[1])
if not stat.S_ISREG(s.st_mode) or stat.S_IMODE(s.st_mode) != 0o600 or s.st_uid != os.getuid():
    sys.exit("Hosted key file must be private, regular and runner-owned.")
PYKEY
  # The wrapper removed GH_TOKEN from its exported environment before handling
  # the team key. Read a private FD, close it, and never export the token to Xcode/ASC.
  unset HOSTED_AUTHORITY_TOKEN GH_TOKEN GITHUB_TOKEN
  IFS= read -r HOSTED_AUTHORITY_TOKEN <&3 || die "Hosted GitHub authority token unavailable."
  exec 3<&-
  [[ -n "$HOSTED_AUTHORITY_TOKEN" ]] || die "Hosted GitHub authority token empty."
  hosted_authority_check
}

hosted_authority_check() (
  unset ASC_PRIVATE_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_TEAM_PRIVATE_KEY_P8 \
    READERPOD_PROD_CLERK_PUBLISHABLE_KEY READERPOD_PROD_POSTHOG_PROJECT_TOKEN READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY
  GH_TOKEN="$HOSTED_AUTHORITY_TOKEN" python3 -B "$SCRIPT_DIR/ios-hosted-release-gate.py"
)

xcodebuild_with_release_auth() {
  if [[ "$HOSTED_SIGNING" -eq 1 ]]; then
    xcodebuild -authenticationKeyPath "$ASC_PRIVATE_KEY_PATH" \
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID" "$@"
  elif [[ "$1" == archive && -n "$ARCHIVE_JOBS" ]]; then
    xcodebuild "$1" -jobs "$ARCHIVE_JOBS" "${@:2}"
  else
    xcodebuild "$@"
  fi
}

main() {
  parse_args "$@"
  validate_inputs
  require_cmd python3 "Python 3 is required for plist and JSON inspection."
  resolve_repo_root
  if [[ "$HOSTED_SIGNING" -eq 1 ]]; then
    validate_hosted_signing
  fi

  # Mode 1: Archive-only 14-point safety audit
  if [[ -n "$VERIFY_ARCHIVE_PATH" ]]; then
    local expected_version=""
    expected_version="$(resolve_marketing_version "")"
    audit_release_archive "$VERIFY_ARCHIVE_PATH" "$expected_version" "$BUILD_NUMBER_OVERRIDE"
    exit 0
  fi

  # Mode 2: Post-upload verification only
  if [[ "$VERIFY_UPLOAD_ONLY" -eq 1 ]]; then
    [[ -n "$BUILD_NUMBER_OVERRIDE" ]] || die "--verify-upload requires --build-number <n>."
    local verify_version=""
    verify_version="$(resolve_marketing_version "")"
    local groups_json=""
    groups_json="$(fetch_internal_groups_json "$APP_ID")"
    local group_meta=""
    group_meta="$(inspect_internal_groups "$groups_json" "$INTERNAL_GROUP_ID")" || exit 1
    verify_post_upload_distribution "$APP_ID" "$verify_version" "$BUILD_NUMBER_OVERRIDE" "N/A (--verify-upload)" "N/A (--verify-upload)" "$group_meta"
    exit 0
  fi

  # Mode 3 / 4: Dry-run or full end-to-end release
  require_cmd git
  local commit_sha=""
  commit_sha="$(resolve_git_commit)"
  local short_sha="${commit_sha:0:8}"

  local version=""
  version="$(resolve_marketing_version "$commit_sha")"

  local build_number=""
  local build_number_source=""
  if [[ -n "$BUILD_NUMBER_OVERRIDE" ]]; then
    build_number="$BUILD_NUMBER_OVERRIDE"
    build_number_source="override (--build-number)"
    if [[ "$HOSTED_SIGNING" -eq 1 ]]; then
      [[ "$(query_next_build_number "$APP_ID" "$version")" == "$build_number" ]] \
        || die "Hosted requested build is not the available next build number for this version; no auto-increment."
    fi
  else
    build_number="$(query_next_build_number "$APP_ID" "$version")"
    build_number_source="asc builds next-build-number"
  fi

  local host_xcconfig=""
  host_xcconfig="$(resolve_host_release_xcconfig_path)"
  local release_config_status=""
  if [[ -f "$host_xcconfig" ]]; then
    release_config_status="host Local.Release.xcconfig present (redacted)"
  elif has_env_prod_keys; then
    release_config_status="READERPOD_PROD_* environment variables set (redacted)"
  else
    release_config_status="MISSING (will fail closed before archiving)"
  fi

  local group_meta=""
  local group_summary="skipped (--skip-wait)"
  local has_auto_group="unknown"
  if [[ "$SKIP_WAIT" -eq 0 ]]; then
    local groups_json=""
    groups_json="$(fetch_internal_groups_json "$APP_ID")"
    group_meta="$(inspect_internal_groups "$groups_json" "$INTERNAL_GROUP_ID")" || exit 1
    group_summary="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"])' "$group_meta")"
    has_auto_group="$(python3 -c 'import json,sys; print("true" if json.loads(sys.argv[1])["hasAutoGroup"] else "false")' "$group_meta")"
  fi

  local archive_path=""
  if [[ -n "$ARCHIVE_PATH_OVERRIDE" ]]; then
    archive_path="$ARCHIVE_PATH_OVERRIDE"
  else
    local date_dir=""
    date_dir="$(date +%Y-%m-%d)"
    archive_path="${HOME%/}/Library/Developer/Xcode/Archives/${date_dir}/ReaderPod-${version}-${build_number}-${short_sha}.xcarchive"
    if [[ -e "$archive_path" ]]; then
      archive_path="${HOME%/}/Library/Developer/Xcode/Archives/${date_dir}/ReaderPod-${version}-${build_number}-${short_sha}-$(date +%H%M%S).xcarchive"
    fi
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '================================================================\n'
    printf 'ReaderPod TestFlight Release Plan (DRY RUN)\n'
    printf '================================================================\n'
    printf 'Git Ref              : %s\n' "$GIT_REF"
    printf 'Commit SHA           : %s\n' "$commit_sha"
    printf 'App Store Connect ID : %s\n' "$APP_ID"
    printf 'Apple Team ID        : %s\n' "$TEAM_ID"
    printf 'Marketing Version    : %s\n' "$version"
    printf 'Build Number         : %s (%s)\n' "$build_number" "$build_number_source"
    printf 'Archive Output Path  : %s\n' "$archive_path"
    if [[ -n "$ARCHIVE_JOBS" ]]; then
      printf 'Archive Jobs         : %s\n' "$ARCHIVE_JOBS"
    fi
    printf 'Release Secrets Src  : %s\n' "$release_config_status"
    printf 'Internal Groups      : %s\n' "$group_summary"
    printf 'Auto-Distribute Group: %s\n' "$has_auto_group"
    if [[ -n "$INTERNAL_GROUP_ID" ]]; then
      printf 'Explicit Group ID    : %s\n' "$INTERNAL_GROUP_ID"
    fi
    if [[ "$SKIP_WAIT" -eq 1 ]]; then
      printf 'Post-Upload Verify   : SKIPPED (--skip-wait)\n'
    else
      printf 'Post-Upload Verify   : asc builds wait (timeout=%s, poll=%s) -> IN_BETA_TESTING\n' "$WAIT_TIMEOUT" "$POLL_INTERVAL"
    fi
    printf '================================================================\n'
    exit 0
  fi

  # Pre-flight tool and secret checks before creating a worktree
  require_cmd xcodegen "Install XcodeGen ('brew install xcodegen')."
  require_cmd xcodebuild "Install Xcode command-line tools."
  if [[ ! -f "$host_xcconfig" ]] && ! has_env_prod_keys; then
    die "Missing host Release config (${host_xcconfig}) and READERPOD_PROD_* environment variables are not all set."
  fi

  # Create detached temporary git worktree (caller's working tree is never touched)
  TMP_RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/readerpod-testflight.XXXXXX")"
  TMP_RUN_DIR="$(cd -P "$TMP_RUN_DIR" && pwd -P)"
  WORKTREE_DIR="${TMP_RUN_DIR}/worktree"
  log_info "Creating detached temporary worktree at ${commit_sha} (${short_sha})..."
  git -C "$REPO_ROOT" worktree add --detach "$WORKTREE_DIR" "$commit_sha" >/dev/null

  hydrate_release_xcconfig "$WORKTREE_DIR" "$host_xcconfig"

  log_info "Generating Xcode project via xcodegen..."
  (
    cd "${WORKTREE_DIR}/ios"
    xcodegen generate
  )

  mkdir -p "$(dirname "$archive_path")"
  local derived_data="${TMP_RUN_DIR}/DerivedData"

  log_info "Archiving ReaderPod ${version} (${build_number}) [Release, generic/platform=iOS]..."
  xcodebuild_with_release_auth archive \
    -project "${WORKTREE_DIR}/ios/ReaderPod.xcodeproj" \
    -scheme ReaderPodApp \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$derived_data" \
    -archivePath "$archive_path" \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY="Apple Development" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    MARKETING_VERSION="$version" \
    CURRENT_PROJECT_VERSION="$build_number"

  # Fail-closed 14-point safety audit MUST pass before uploading a single byte!
  audit_release_archive "$archive_path" "$version" "$build_number"

  local export_plist="${TMP_RUN_DIR}/ExportOptions.plist"
  local export_dir="${TMP_RUN_DIR}/export"
  mkdir -p "$export_dir"
  write_export_options_plist "$export_plist" "$TEAM_ID"

  log_info "Uploading verified Release archive to App Store Connect..."
  if [[ "$HOSTED_SIGNING" -eq 1 ]]; then
    # Main or crash evidence may have changed while building. Never upload stale work.
    [[ "$(query_next_build_number "$APP_ID" "$version")" == "$build_number" ]] \
      || die "Hosted requested build is no longer available; no auto-increment."
    hosted_authority_check
    unset HOSTED_AUTHORITY_TOKEN
  fi
  xcodebuild_with_release_auth -exportArchive \
    -archivePath "$archive_path" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$export_plist" \
    -allowProvisioningUpdates

  if [[ "$SKIP_WAIT" -eq 1 ]]; then
    log_warn "Upload succeeded, but post-processing wait and IN_BETA_TESTING verification were skipped (--skip-wait)."
    printf '\n'
    printf '================================================================\n'
    printf 'ReaderPod TestFlight Upload Summary (WAIT SKIPPED)\n'
    printf '================================================================\n'
    printf 'Commit SHA           : %s\n' "$commit_sha"
    printf 'Version (Build)      : %s (%s)\n' "$version" "$build_number"
    printf 'App Store Connect ID : %s\n' "$APP_ID"
    printf 'Processing State     : UNVERIFIED (--skip-wait)\n'
    printf 'Internal Build State : UNVERIFIED (--skip-wait)\n'
    printf 'Archive Path         : %s\n' "$archive_path"
    printf 'Resume Verify Cmd    : scripts/%s --verify-upload --app-id %s --version %s --build-number %s\n' \
      "$SCRIPT_NAME" "$APP_ID" "$version" "$build_number"
    printf '================================================================\n'
    exit 0
  fi

  verify_post_upload_distribution "$APP_ID" "$version" "$build_number" "$commit_sha" "$archive_path" "$group_meta"
}

main "$@"
