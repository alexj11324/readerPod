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
  # Validate each existing ancestor before mkdir can follow a linked path.
  for dir in "$root/ios" "$project" "$workspace" "$workspace/xcuserdata" "$settings_dir"; do
    if [[ -L "$dir" || ( -e "$dir" && ! -d "$dir" ) ]]; then
      echo 'Refusing a linked or non-directory workspace settings path.' >&2
      exit 2
    fi
  done
  if [[ ! -d "$workspace" || -L "$settings" || ( -e "$settings" && ! -f "$settings" ) ]]; then
    echo 'Refusing a linked or non-regular workspace settings file.' >&2
    exit 2
  fi
  local_config="$root/ios/Config/LocalWorktreeCache.xcconfig"
  if [[ -L "$root/ios/Config" || ! -d "$root/ios/Config" || -L "$local_config" ||
        ( -e "$local_config" && ! -f "$local_config" ) ]]; then
    echo 'Refusing a linked or non-regular local cache settings path.' >&2
    exit 2
  fi
  if [[ -f "$local_config" && "$(cat "$local_config")" != 'READERPOD_LOCAL_CACHE = YES' ]]; then
    echo 'Refusing to overwrite existing local cache settings.' >&2
    exit 2
  fi
  mkdir -p "$settings_dir"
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
  if [[ ! -e "$local_config" ]]; then
    (set -o noclobber; printf 'READERPOD_LOCAL_CACHE = YES\n' > "$local_config")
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
    -derivedDataPath|-derivedDataPath=*|-project|-project=*|-workspace|-workspace=*|-xcconfig|-xcconfig=*|-clonedSourcePackagesDirPath|-clonedSourcePackagesDirPath=*|-packageCachePath|-packageCachePath=*|SYMROOT=*|OBJROOT=*|DSTROOT=*|BUILD_DIR=*|BUILD_ROOT=*|CONFIGURATION_BUILD_DIR=*|CONFIGURATION_TEMP_DIR=*|COMPILATION_CACHE_*=*|SWIFT_OTHER_PREFIX_MAPPINGS=*|CLANG_OTHER_PREFIX_MAPPINGS=*|SWIFT_ENABLE_*PREFIX_MAPPING=*|CLANG_ENABLE_*PREFIX_MAPPING=*|READERPOD_WORKTREE_ROOT=*|READERPOD_PREFIX_MAPPING=*|READERPOD_LOCAL_CACHE=*)
      printf 'Build path/cache settings are managed by %s: %s\n' "$0" "$arg" >&2
      exit 2 ;;
  esac
done
case "$mapping" in YES|NO) ;; *) echo 'READERPOD_PREFIX_MAPPING must be YES or NO' >&2; exit 2 ;; esac
mapping_value=""
if [[ "$mapping" == YES ]]; then mapping_value="\"$root=/^readerpod\""; fi

exec xcodebuild -project "$project" -derivedDataPath "$root/DerivedData" "$@" \
  "READERPOD_WORKTREE_ROOT=$root" "READERPOD_PREFIX_MAPPING=$mapping" READERPOD_LOCAL_CACHE=YES \
  COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
  "COMPILATION_CACHE_CAS_PATH=$HOME/Library/Caches/app.readerpod.xcode/CompilationCache.noindex" \
  "SWIFT_ENABLE_PREFIX_MAPPING=$mapping" "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "CLANG_ENABLE_PREFIX_MAPPING=$mapping" "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "SWIFT_OTHER_PREFIX_MAPPINGS=$mapping_value" \
  "CLANG_OTHER_PREFIX_MAPPINGS=$mapping_value"
