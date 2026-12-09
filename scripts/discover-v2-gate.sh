#!/usr/bin/env bash
set -euo pipefail

# Discover V2 Permanent Regression Gate (2026-12-09 Issues #1/#5/#7/#8/#9/#11/#14)
# Verifies:
# 1. ADR governance (no legacy contradictions, zero AWS, honest candidate statuses)
# 2. Django Discover V2 models/migrations, TypeSafe Jev SDK engine, $5/mo cap, privacy guard,
#    truth tables, dedup conflict resolution, 24h daily supply, SQL-bounded recall,
#    FxTwitter / Firecrawl Local / CF Browser Run extraction, and 7-day zero-background-AI gate
# 3. Cloudflare Edge Workers: 24h cadence, disabled AI prewarm tombstone (410 Gone),
#    fail-closed paid search/extraction, FxTwitter X Article/Post extraction, and L1 extraction corpus

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "==> [1/4] ADR Governance Check"
bash "${REPO_ROOT}/scripts/adr-governance-check.sh"

echo "==> [2/4] Django Discover V2, Extraction & Provider Governance Suite"
(
  cd "${REPO_ROOT}/backend"
  uv run python manage.py makemigrations --check --dry-run
  uv run pytest -q \
    apps/discovery/tests/test_discover_v2_jev_and_supply.py \
    apps/discovery/tests/test_catalog_supply.py \
    apps/discovery/tests/test_recommendation_pipeline.py \
    apps/discovery/tests/test_discovery.py \
    apps/extraction/tests/test_discover_v2_extraction.py \
    apps/extraction/tests/test_multisource_fixtures.py \
    apps/core/tests/test_provider_governance.py \
    apps/translation/tests/test_translation.py
  uv run ruff check apps/discovery apps/extraction apps/core apps/translation
)

echo "==> [3/4] Cloudflare Edge Worker Discover V2, Prewarm Tombstone & FxTwitter Tests"
(
  cd "${REPO_ROOT}/infra"
  node --import ./workers/__tests__/ts-loader.mjs --test \
    workers/__tests__/discover.test.mjs \
    workers/__tests__/discover-prewarm.test.mjs \
    workers/__tests__/golden-extraction-corpus.test.mjs
)

echo "==> [4/4] L1 Golden HTML Extraction Regression Gate"
bash "${REPO_ROOT}/scripts/extraction-regression-gate.sh"

echo ""
echo "PASS: Discover V2 permanent regression gate passed all checks."
