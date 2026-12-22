# Verification Plan: Root-Cause Performance Architecture & 6-Pillar Mechanical Governance

**Traceability**: [Issue #930](https://github.com/alexj11324/readerPod/issues/930) · [ADR-0930](../../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md) · [spec.md](spec.md) · [plan.md](plan.md) · [tasks.md](tasks.md)

---

## 1. Requirement-to-Verification Matrix

| Requirement / Pillar | Automated / Hermetic Verification | Pass Criteria |
| --- | --- | --- |
| **Phase 0 Governance (AC-01, FR-015)** | `bash scripts/adr-governance-check.sh`, Spec Kit directory/hygiene checks (`.github/workflows/sdd-governance-check.yml`), `bash scripts/contract-check.sh` | Exit `0`: 0 ADR collisions, `ADR-0930` bound 1:1 to `#930` & indexed in `docs/adr/README.md`, `specs/010-*` contains `spec.md`/`plan.md`/`tasks.md`/`verification-plan.md` with zero unresolved clarification markers, zero hardcoded local paths, OpenAPI 3.1.0 & Edge contracts green. |
| **Pillar 1 — Static AST Guard, `TEMP-PATCH` Expiry & 4 Fitness Functions (FR-012, AC-02)** | `python3 scripts/perf-architecture-guard.py --check --summary`, `python3 -m unittest scripts/__tests__/test_perf_architecture_guard.py` | Exit `0`: rejects any expired or malformed `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` with zero baseline exemption (deterministic `--today` tests); blocks regressions across all 4 Fitness Functions (`read_path_sync_saas_rpc`, `edge_asset_django_hop`, `io_inside_atomic_tx`, `direct_boto3_client`) plus `undeferred_content_json`, `loop_save_or_create`, and `worker_hardcoded_primary_container`; fails if any `(rule, file)` exceeds `docs/governance/perf-guard-baseline.json`; reaches `0` total debt after Wave 4. |
| **Pillar 1 & 2 — Edge Subrequest Budgets & 10× Scale (FR-001, FR-013, NFR-001..004, AC-03)** | `cd infra && npx tsc --noEmit -p tsconfig.json && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/perf-budget-and-scale.test.mjs workers/__tests__/discover*.test.mjs workers/__tests__/user-quota-ledger.test.mjs` | 1,000-source Discover cron checkpoints incrementally and yields `<= 300` subrequests/invocation; 5,000-item Discover snapshot reuses memoized `EditionIndex` (`0` redundant URL-parse storms); warm isolate cache = `0` R2 GETs; R2 cache hit = `0` RevenueCat calls & `0` quota charges. |
| **Pillar 1, 2 & 4 — Django SQL Budgets, 10× Scale & Postgres 16 `EXPLAIN` (FR-013, FR-014, NFR-005..008, AC-03, AC-04)** | `cd backend && uv run pytest apps/core/tests/test_perf_budgets_and_explain.py -q` (run on both SQLite locally and real PostgreSQL 16 in `Backend CI`) | `CaptureQueriesContext` confirms O(1)/bounded SQL counts on `list_library_items`, `get_library_item`, `build_discover_feed`, `upsert_discover_catalog_batch`, `push_sync_mutations` (100 mutations `<= 25` queries), `bulk_update_library_items` (200 items `<= 10` queries), and `search_user_library` (500 articles). On PostgreSQL 16, `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` asserts Index Scan / Bitmap Index Scan plans. |
| **Pillar 5 — `Server-Timing` & `perf_slo_breach` Telemetry (FR-002, FR-014, AC-10)** | `apps/core/tests/test_perf_budgets_and_explain.py` (`PerformanceTelemetryMiddleware`) + `workers/__tests__/perf-budget-and-scale.test.mjs` (`RequestPerfTracker`) | Emits valid `Server-Timing` header with `sql_queries`/`sql_ms`/`wall_ms` (Django) and `r2_ops`/`django_hops`/`rc_calls`/`wall_ms` (Worker); emits structured JSON `perf_slo_breach` warning when configured route SLO threshold is exceeded; never masks view/handler exceptions. |
| **Wave 3 — `CHG-2026-12-22-PG-PERF-INDEXES-01` & `CHG-2026-12-22-PG-SEARCH-FTS-01` (FR-003..005, AC-04, AC-05)** | Real PostgreSQL 16 migration apply + reverse + re-apply test, `pg_index` validity query, English + `zh-Hans` FTS & Zone C cross-tenant isolation tests, `EXPLAIN (ANALYZE, BUFFERS)` | Zero table-locking DDL; every index verified `indisvalid = true AND indisready = true`; `DROP INDEX CONCURRENTLY` rollback verified cleanly; `search_user_library` performs `0` R2 downloads on Postgres, matches English & `zh-Hans`, and returns `0` cross-tenant Zone C hits. |
| **Wave 4 — Root Cause #1 Edge Revocation Fence (FR-006, NFR-001, AC-06)** | Worker DO & admission tests (`user-quota-ledger.test.mjs`, `product-access.test.mjs`, `media-image-proxy.test.mjs`) | Warm pure-Edge media/avatar/translation/TTS routes execute `0` Django hops (`< 1 ms` DO/cache); `fence-erase` immediately returns `401` on all routes; negative/erased/error results are never cached positively; erasure fails closed if fence write fails; `POST /v1/sync/account/erasure-requests` keeps `DirectClerkSessionBearerAuth`. |
| **Wave 4 — Root Cause #2 Event-Driven RC + `withCacheThenQuota()` (FR-007, NFR-002, AC-07)** | Worker quota & webhook tests (`user-quota-ledger.test.mjs`, `django-membership.test.mjs`, `perf-budget-and-scale.test.mjs`) + Django billing webhook tests | Stale RC webhooks (`eventTimestampMs < stored`) ignored idempotently; fresh DO state serves hot paths with `0` RC calls; cold miss + RC outage fails closed `503 MEMBERSHIP_UNAVAILABLE`; all 6 metered Edge routes use `withCacheThenQuota()` with `0` RC calls and `0` quota charge on 100% R2 cache hits. |
| **Wave 4 — Root Cause #3 `ChecksumSHA256` & `content_json` Retirement (FR-008, AC-08)** | `apps/library/tests/` storage & model tests + `scripts/perf-architecture-guard.py --check` | R2 `put_object` passes `ChecksumSHA256` with `0` readback `get_object` calls; `CanonicalArticle.objects` defers `content_json` by default (`undeferred_content_json == 0`); `direct_boto3_client == 0`. |
| **Wave 4 — Root Cause #4 Outbox Purge, 3-Phase Document & Async ZIP/STT (FR-009, NFR-008, AC-08)** | `apps/sync/tests/` + `apps/extended/tests/` + `scripts/perf-architecture-guard.py --check` | Zero R2/S3/HTTP calls inside any `transaction.atomic()` (`io_inside_atomic_tx == 0`); `complete_document_upload` uses 3 short txs + `copy_object`; `StoragePurgeOutbox` batches `delete_objects(1000)` and verifies empty R2 before `ErasureAuditReceipt.r2_verified_empty = True`; `POST /v1/sync/portability/exports` returns `QUEUED` and completes asynchronously (polled via `GET /v1/sync/portability/exports/{job_id}`). |
| **Wave 4 — Root Cause #5 Materialized `owner_paywall_excluded` (FR-010, AC-09)** | `apps/discovery/tests/test_operating_policy.py` + `test_catalog_supply.py` + Postgres 16 `EXPLAIN` | 100% parity between `owner_paywall_excluded = False` and `discover_owner_paywall.json` across exact domains, subdomains, source domains, feed URLs, and canonical URLs; ADR-0301 policy revision atomically updates affected rows without mutating `is_active`/`is_withdrawn`; `EXPLAIN` uses `idx_catalog_discover_eligible_pub` with `0` regex predicates. |

---

## 2. Exact Non-Interactive Verification Command Suites

### Phase 0 (This SDD / ADR / PR Template PR)
```bash
bash scripts/adr-governance-check.sh
python3 scripts/verify-regression-history.py
bash scripts/contract-check.sh
```
Plus local execution of the exact Spec Kit integrity & hardcoded-path checks from `.github/workflows/sdd-governance-check.yml`:
```bash
for f in .specify/integration.json .specify/memory/constitution.md AGENTS.md README.md docs/architecture/governance.md docs/adr/0000-template.md specs/ROADMAP.md; do test -f "$f"; done
for dir in specs/[0-9][0-9][0-9]-*; do
  for req in spec.md plan.md tasks.md; do test -f "$dir/$req"; done
  ! grep -q '\[NEEDS CLARIFICATION' "$dir/spec.md"
done
```

### Wave 1 + Wave 2 + CI Gates Verification
```bash
python3 scripts/perf-architecture-guard.py --check --summary
python3 -m unittest scripts/__tests__/test_perf_architecture_guard.py
cd backend && uv run ruff check . && uv run pytest apps/core/tests/test_perf_budgets_and_explain.py -q
cd infra && npx tsc --noEmit -p tsconfig.json && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/perf-budget-and-scale.test.mjs
bash scripts/contract-check.sh
```

### Wave 3 (Postgres 16 Concurrent Indexes & FTS Search — Against Real Postgres 16)
```bash
cd backend && DATABASE_URL="postgres://..." uv run python manage.py migrate --noinput
cd backend && DATABASE_URL="postgres://..." uv run pytest \
  apps/core/tests/test_perf_budgets_and_explain.py \
  apps/library/tests/ \
  apps/discovery/tests/ \
  apps/sync/tests/ -q
```
Verify every created index in PostgreSQL 16:
```sql
SELECT cls.relname AS index_name, idx.indisvalid, idx.indisready
FROM pg_class cls
JOIN pg_namespace ns ON ns.oid = cls.relnamespace
JOIN pg_index idx ON idx.indexrelid = cls.oid
WHERE ns.nspname = 'public'
  AND cls.relname LIKE 'idx_%'
ORDER BY cls.relname;
```

### Wave 4 (Root-Cause Refactors & Ratchet-to-Zero Proof)
```bash
python3 scripts/perf-architecture-guard.py --check --summary
# Confirm 0 total remaining debt in docs/governance/perf-guard-baseline.json
cd backend && uv run ruff check . && uv run pytest -q
cd infra && npx tsc --noEmit -p tsconfig.json && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/*.test.mjs
bash scripts/extraction-regression-gate.sh
bash scripts/contract-check.sh
cd infra && npx wrangler deploy --dry-run --containers-rollout=none --config wrangler.jsonc
```

---

## 3. Production Acceptance & Reporting Discipline (`AGENTS.md §7 D7`)

After normal protected Backend CI deployment (and separately after explicit owner-approved Wave 3 / Wave 4 Change IDs):
1. **Report CI, deployment, and live observed behavior separately**: record exact Worker version ID, Django container image digest, and `APPLIED_MIGRATION_SOURCE` commit SHA.
2. **Bounded synthetic probes** (using scoped synthetic test accounts, never customer data):
   - Confirm `Server-Timing` header reports `django_hops=0` on warm pure-Edge media/avatar/translation-hit requests.
   - Confirm `X-ReaderPod-Cache: HIT` returns `rc_calls=0` and zero quota deduction.
   - Confirm synthetic account erasure rejects subsequent requests with `401` within `< 1 s` via the Edge Revocation Fence and produces `ErasureAuditReceipt.r2_verified_empty = True`.
   - Confirm weekly read-only PlanetScale Insights / `pg_stat_statements` Top-10 slow-query review shows zero unindexed sequential scans on `library_item`, `discovery_catalog_item`, `sync_highlight`, and `sync_note`.
3. **Rollback**: On confirmed production regression, disable the affected ADR-0564 exposure flag first; for Wave 3/4 schema regressions, execute the exact pre-approved `DROP INDEX CONCURRENTLY` rollback SQL under the recorded Change ID.
