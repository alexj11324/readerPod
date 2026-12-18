#!/usr/bin/env bash
set -euo pipefail

root="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd -P)"
cd "$root"
project="$root/ios/ReaderPod.xcodeproj"
maintenance=0
pinned_helper=""
if [[ "${1:-}" == --reap-completed ]]; then
  if [[ "$#" == 2 && -z "${BASH_SOURCE[0]:-}" ]]; then
    # Only the in-memory reviewed adapter branch uses the second parameter.
    pinned_helper="$2"
    [[ -n "$pinned_helper" ]] || exit 2
  elif [[ "$#" != 1 ]]; then
    echo 'Usage: readerpod-xcodebuild.sh --reap-completed' >&2
    exit 2
  fi
  maintenance=1
  shift "$#"
fi
if [[ "$#" == 1 && ( "$1" == -version || "$1" == -showsdks ) ]]; then
  exec /usr/bin/xcodebuild "$1"
fi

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

# This environment override has higher precedence than individual Xcode settings.
if [[ -n "${XCODE_XCCONFIG_FILE:-}" ]]; then
  echo 'Managed Xcode build refuses an inherited XCODE_XCCONFIG_FILE.' >&2
  exit 2
fi
for key in DERIVED_DATA_DIR BUILD_DIR BUILD_ROOT BUILD_PRODUCTS_DIR CONFIGURATION_BUILD_DIR \
           CONFIGURATION_TEMP_DIR SYMROOT OBJROOT DSTROOT CLANG_MODULE_CACHE_PATH SWIFT_MODULE_CACHE_PATH; do
  if [[ -n "${!key-}" ]]; then
    printf 'Managed build refuses inherited output setting: %s\n' "$key" >&2
    exit 2
  fi
done

# Command-line settings reach SwiftPM build nodes as well as the app.
# Use the same native switches and CAS as the project's xcconfig.
mapping="${READERPOD_PREFIX_MAPPING:-YES}"
coverage_flag=0
for arg in "$@"; do
  if [[ "$coverage_flag" == 1 && "$arg" == YES ]]; then mapping=NO; fi
  coverage_flag=0
  case "$arg" in
    -enableCodeCoverage) coverage_flag=1 ;;
    CODE_SIGNING_ALLOWED=*|CODE_SIGN_IDENTITY=*|DEVELOPMENT_TEAM=*) ;;
    [A-Z]*=*)
      if [[ "${arg%%=*}" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
        printf 'Managed build setting override refused: %s\n' "${arg%%=*}" >&2
        exit 2
      fi ;;
    -derivedDataPath|-derivedDataPath=*|-project|-project=*|-workspace|-workspace=*|-xcconfig|-xcconfig=*|-clonedSourcePackagesDirPath|-clonedSourcePackagesDirPath=*|-packageCachePath|-packageCachePath=*|SYMROOT=*|OBJROOT=*|DSTROOT=*|BUILD_DIR=*|BUILD_ROOT=*|CONFIGURATION_BUILD_DIR=*|CONFIGURATION_TEMP_DIR=*|COMPILATION_CACHE_*=*|SWIFT_OTHER_PREFIX_MAPPINGS=*|CLANG_OTHER_PREFIX_MAPPINGS=*|SWIFT_ENABLE_*PREFIX_MAPPING=*|CLANG_ENABLE_*PREFIX_MAPPING=*|READERPOD_WORKTREE_ROOT=*|READERPOD_PREFIX_MAPPING=*|READERPOD_LOCAL_CACHE=*)
      printf 'Build path/cache settings are managed by %s: %s\n' "$0" "$arg" >&2
      exit 2 ;;
  esac
done
case "$mapping" in YES|NO) ;; *) echo 'READERPOD_PREFIX_MAPPING must be YES or NO' >&2; exit 2 ;; esac
mapping_value=""
if [[ "$mapping" == YES ]]; then mapping_value="\"$root=/^readerpod\""; fi

result_path=""
wants_result=0
for arg in "$@"; do
  if (( wants_result )); then
    [[ -n "$arg" ]] || { echo 'Missing result path.' >&2; exit 2; }
    result_path="$arg"
    wants_result=0
    continue
  fi
  case "$arg" in
    -resultBundlePath)
      [[ -z "$result_path" ]] || { echo 'Duplicate result path.' >&2; exit 2; }
      wants_result=1 ;;
    -resultBundlePath=*|-resultStreamPath*|-testProductsPath*|-xctestrun*|-archivePath*|-exportPath*|-exportArchive|archive|clean|-exportNotarizedApp|-create-xcframework|-downloadPlatform|-downloadAllPlatforms|-importPlatform|-exportPlatform)
      echo 'This local test/build wrapper does not manage that output or release action.' >&2
      exit 2 ;;
  esac
done
(( wants_result == 0 )) || { echo 'Missing result path.' >&2; exit 2; }

derived="$root/DerivedData"
if [[ -L "$derived" || ( -e "$derived" && ! -d "$derived" ) ]]; then
  echo 'Refusing a linked or non-directory DerivedData path.' >&2
  exit 2
fi
account_home="$(/usr/bin/perl -e 'print((getpwuid($>))[7] // "")')"
[[ "$account_home" == /* && -d "$account_home" ]] || { echo 'Cannot identify the effective user home.' >&2; exit 2; }
account_home="$(cd -P "$account_home" && pwd -P)"
cache="$account_home/Library/Caches/app.readerpod.xcode"
for dir in "$account_home/Library" "$account_home/Library/Caches" "$cache" "$cache/CompilationCache.noindex"; do
  if [[ -L "$dir" || ( -e "$dir" && ! -d "$dir" ) ]]; then
    echo 'Refusing a linked or non-directory cache/lease path.' >&2
    exit 2
  fi
done
if (( maintenance )); then
  if [[ -n "$pinned_helper" ]]; then
    exec /usr/bin/perl -e "$pinned_helper" -- "$root" "$cache" '' --reap-completed
  fi
  exec /usr/bin/perl "$root/scripts/readerpod-build-lifecycle.pl" "$root" "$cache" '' --reap-completed
fi

# The platform Perl runtime supplies flock; no additional tool or service.
# The helper repeats capacity/process checks while holding the local lease.
exec /usr/bin/perl "$root/scripts/readerpod-build-lifecycle.pl" \
  "$root" "$cache" "$result_path" /usr/bin/xcodebuild -project "$project" -derivedDataPath "$derived" \
  -clonedSourcePackagesDirPath "$derived/SourcePackages" -packageCachePath "$derived/PackageCache" "$@" \
  "READERPOD_WORKTREE_ROOT=$root" "READERPOD_PREFIX_MAPPING=$mapping" READERPOD_LOCAL_CACHE=YES \
  COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
  "COMPILATION_CACHE_CAS_PATH=$cache/CompilationCache.noindex" \
  "SWIFT_ENABLE_PREFIX_MAPPING=$mapping" "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "CLANG_ENABLE_PREFIX_MAPPING=$mapping" "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=$mapping" \
  "SWIFT_OTHER_PREFIX_MAPPINGS=$mapping_value" \
  "CLANG_OTHER_PREFIX_MAPPINGS=$mapping_value"
