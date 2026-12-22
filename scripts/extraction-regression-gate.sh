#!/usr/bin/env bash
set -euo pipefail

# L1 Golden Extraction Regression Gate (100% deterministic, offline, < 5s)
# Runs the production Cloudflare Edge DOM/Readability extractor (`infra/workers/extract.ts`)
# against frozen canonical fixtures covering NYT, WeChat, personal blogs, paywall allowlist
# handoff, and L2 Runtime Extraction Quality Contract (`quality_signals` + telemetry).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${REPO_ROOT}/infra"

if ! command -v node >/dev/null 2>&1; then
  echo "ERROR: node is required to run the extraction regression gate." >&2
  exit 1
fi

echo "==> Running L1 Golden Extraction Regression, Markdown-v1 Conformance & Anti-Hardcoding Architecture Guard Suite..."
node --import ./workers/__tests__/ts-loader.mjs \
  --test \
  ./workers/__tests__/golden-extraction-corpus.test.mjs \
  ./workers/__tests__/extract-inline-comments-avatars-cover.test.mjs \
  ./workers/__tests__/markdown-content.test.mjs \
  ./workers/__tests__/table-cell-links.test.mjs \
  ./workers/__tests__/feed-summary-links.test.mjs \
  ./workers/__tests__/url-resolver.test.mjs \
  ./workers/__tests__/import-ssot.test.mjs \
  ./workers/__tests__/architecture-guard.test.mjs
