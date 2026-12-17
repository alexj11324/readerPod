#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Xcode Cloud post-clone hook.
# 1. Generates ios/ReaderPod.xcodeproj deterministically from ios/project.yml via XcodeGen.
# 2. Fails fast before compilation if Release/TestFlight/App Store Archive workflows are missing
#    required production client key environment variables.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing XcodeGen via Homebrew..."
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install xcodegen
fi

echo "Generating ReaderPod.xcodeproj from ios/project.yml..."
(cd "${IOS_DIR}" && xcodegen generate)

if [ "${CI_XCODE_CLOUD:-}" = "TRUE" ] && [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ]; then
  missing=0
  for var_name in \
    READERPOD_PROD_CLERK_PUBLISHABLE_KEY \
    READERPOD_PROD_POSTHOG_PROJECT_TOKEN \
    READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY; do
    val="${!var_name:-}"
    if [ -z "${val}" ]; then
      echo "::error::Missing Xcode Cloud environment variable ${var_name} required for Release Archive."
      missing=1
    fi
  done
  if [ "${missing}" -ne 0 ]; then
    echo "Configure the missing READERPOD_PROD_* environment variables in App Store Connect -> Xcode Cloud -> Workflow -> Environment."
    exit 1
  fi
  echo "PASS: All required READERPOD_PROD_* Xcode Cloud archive variables are present."
fi
