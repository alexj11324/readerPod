#!/usr/bin/env bash
set -euo pipefail

root="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
project="$root/ios/ReaderPod.xcodeproj"

# Xcode GUI user settings can override shared settings. Configure only this
# worktree, preserve other workspace preferences, and never use Xcode defaults.
if [[ "${1:-}" == --configure-xcode ]]; then
  [[ "$#" == 1 ]] || { echo 'Usage: readerpod-xcodebuild.sh --configure-xcode' >&2; exit 2; }
  workspace="$project/project.xcworkspace"
  settings_dir="$workspace/xcuserdata/$(id -un).xcuserdatad"
  settings="$settings_dir/WorkspaceSettings.xcsettings"
  mkdir -p "$settings_dir"
  [[ "$(cd -P "$settings_dir" && pwd -P)" == "$settings_dir" && ! -L "$settings" ]] || {
    echo 'Refusing workspace settings outside this worktree.' >&2
    exit 2
  }
  if [[ ! -e "$settings" ]]; then
    cp "$workspace/xcshareddata/WorkspaceSettings.xcsettings" "$settings"
  else
    plutil -lint "$settings" >/dev/null
    for key in DerivedDataLocationStyle DerivedDataCustomLocation; do
      value="$(plutil -extract "$key" raw "$workspace/xcshareddata/WorkspaceSettings.xcsettings")"
      plutil -replace "$key" -string "$value" "$settings" 2>/dev/null ||
        plutil -insert "$key" -string "$value" "$settings"
    done
  fi
  printf 'Xcode workspace DerivedData: %s/DerivedData\n' "$root"
  exit 0
fi

# Command-line settings reach SwiftPM build nodes as well as the app.
# Use the same native switches and CAS as the project's xcconfig.
mapping="${READERPOD_PREFIX_MAPPING:-YES}"
coverage_flag=0
for arg in "$@"; do
  if [[ "$coverage_flag" == 1 && "$arg" == YES ]]; then mapping=NO; fi
  coverage_flag=0
  case "$arg" in
    -enableCodeCoverage) coverage_flag=1 ;;
    -derivedDataPath|-derivedDataPath=*|-project|-project=*|-workspace|-workspace=*|-xcconfig|-xcconfig=*|COMPILATION_CACHE_*=*|SWIFT_OTHER_PREFIX_MAPPINGS=*|CLANG_OTHER_PREFIX_MAPPINGS=*|SWIFT_ENABLE_*PREFIX_MAPPING=*|CLANG_ENABLE_*PREFIX_MAPPING=*|READERPOD_WORKTREE_ROOT=*|READERPOD_PREFIX_MAPPING=*)
      printf 'Build path/cache settings are managed by %s: %s\n' "$0" "$arg" >&2
      exit 2 ;;
  esac
done
case "$mapping" in YES|NO) ;; *) echo 'READERPOD_PREFIX_MAPPING must be YES or NO' >&2; exit 2 ;; esac

exec xcodebuild -project "$project" -derivedDataPath "$root/DerivedData" "$@" \
  "READERPOD_WORKTREE_ROOT=$root" "READERPOD_PREFIX_MAPPING=$mapping" \
  COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
  "COMPILATION_CACHE_CAS_PATH=$HOME/Library/Caches/app.readerpod.xcode/CompilationCache.noindex" \
  "SWIFT_ENABLE_PREFIX_MAPPING=$mapping" "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "CLANG_ENABLE_PREFIX_MAPPING=$mapping" "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "SWIFT_OTHER_PREFIX_MAPPINGS=\"$root=/^readerpod\"" \
  "CLANG_OTHER_PREFIX_MAPPINGS=\"$root=/^readerpod\""
