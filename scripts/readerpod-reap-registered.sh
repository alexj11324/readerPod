#!/usr/bin/env bash
# One invocation for one externally registered worktree. No scan or scheduling.
set -euo pipefail
if [[ $# != 2 || "$1" != /* || ! "$2" =~ ^[0-9a-f]{40}$ ]]; then
  echo 'Usage: readerpod-reap-registered.sh ABSOLUTE_REGISTERED_WORKTREE EXPECTED_HEAD' >&2
  exit 2
fi
registered="$1"; expected="$2"
refuse() { echo 'ReaderPod maintenance refused: registration or wrapper identity could not be verified.' >&2; exit 75; }
# The supplied values come only from trusted existing maintenance configuration.
# Git-selected paths are not allowed to override the registered checkout.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
export GIT_NO_REPLACE_OBJECTS=1
root="$(cd -P -- "$registered" && pwd -P)" || refuse
[[ "$root" == "$registered" ]] || refuse
top="$(git -C "$root" rev-parse --show-toplevel)" || refuse
[[ "$top" == "$root" && "$(git -C "$root" rev-parse --verify HEAD)" == "$expected" ]] || refuse
wrapper=scripts/readerpod-xcodebuild.sh
helper=scripts/readerpod-build-lifecycle.pl
[[ -d "$root/scripts" && ! -L "$root/scripts" && -f "$root/$wrapper" && ! -L "$root/$wrapper" && -f "$root/$helper" && ! -L "$root/$helper" ]] || refuse
for rel in "$wrapper" "$helper"; do
  pinned="$(git -C "$root" rev-parse "${expected}:$rel")" || refuse
  actual="$(git -C "$root" hash-object --no-filters -- "$root/$rel")" || refuse
  [[ "$actual" == "$pinned" ]] || refuse
  if [[ "$rel" == "$wrapper" ]]; then
    wrapper_blob="$pinned"
  else
    helper_blob="$pinned"
  fi
done
# Keep the existing wrapper as the exclusive cleanup authority.
# The committed blobs, not mutable worktree pathnames, are what execute.
read_verified_blob() {
  local blob="$1" bytes actual
  # Keep the trailing newlines that shell command substitution normally strips.
  bytes="$(git -C "$root" cat-file blob "$blob" && printf x)" || return 1
  bytes="${bytes%x}"
  actual="$(printf '%s' "$bytes" | git -C "$root" hash-object --stdin)" || return 1
  [[ "$actual" == "$blob" ]] || return 1
  printf '%sx' "$bytes"
}
wrapper_code="$(read_verified_blob "$wrapper_blob")" || refuse
helper_code="$(read_verified_blob "$helper_blob")" || refuse
wrapper_code="${wrapper_code%x}"
helper_code="${helper_code%x}"
[[ -n "$wrapper_code" && -n "$helper_code" ]] || refuse
exec /bin/bash -c "$wrapper_code" "$root/$wrapper" --reap-completed "$helper_code"
