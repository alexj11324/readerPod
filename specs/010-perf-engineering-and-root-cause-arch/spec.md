# Feature Specification: Root-Cause Performance Architecture & 6-Pillar Mechanical Governance

**Feature ID**: `010-perf-engineering-and-root-cause-arch`
**Related Issue**: [#930](https://github.com/alexj11324/readerPod/issues/930)
**ADR**: [ADR-0930](../../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md)
**Priority**: P0 (Production Scalability, Database Efficiency & Mechanical CI Performance Governance)
**Status**: Phase 0 Design Complete (Wave 1–2 Tactical Fixes & Pillar 1/2/4/5 CI Gates In Flight; Wave 3 Postgres Migrations & Wave 4 Root-Cause Refactors Gated by Named Change IDs / PRs)
**Depends On**: [ADR 0004](../../docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR 0006](../../docs/adr/0006-ai-provider-cost-governance-and-routing.md), [ADR-0033](../../docs/adr/ADR-0033-markdown-first-content-architecture.md), [ADR-0291](../../docs/adr/ADR-0291-durable-unbounded-discover-intake.md), [ADR-0294](../../docs/adr/ADR-0294-single-discover-pager-and-unread-ranking.md), [ADR-0301](../../docs/adr/ADR-0301-runtime-policy-and-durable-action-audit.md), [ADR-0307](../../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0925](../../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md)
**Constitution & Governance**: Inherits [Constitution](../../.specify/memory/constitution.md) and [Architecture Governance](../../docs/architecture/governance.md).

---

## 1. Problem Statement & Observed Scale Cliffs

ReaderPod serves iOS/iPadOS clients through a Cloudflare Edge Worker + SQLite-backed Durable Object (`UserQuotaLedgerDO`) + Cloudflare R2 + Cloudflare Containers running Django Ninja (8 Gunicorn threads per container) backed by PlanetScale PostgreSQL 16.

Auditing the full production request and background paths revealed systemic latency, throughput, and scale-cliff defects caused by stacking synchronous security/correctness checks directly onto hot paths and database transactions:

| Scale Cliff | Current Bottleneck | Failure Mode at 1×–10× Volume |
| --- | --- | --- |
| **Discover Cron Intake (`563+` -> `1,000+` sources)** | `refreshDiscoverCatalog()` polls all active sources in 8-wide barrier waves and checkpoints only at the end; `discover-catalog-sync.ts` syncs batches of 10 and rewrites cumulative `completedCanonicalUrls` JSON (`O(N²)`) on every batch. | Exceeds Cloudflare Workers' 1,000-subrequest limit (`Too many subrequests`) with 0% durable progress saved. |
| **Single Django Container Saturation** | Pure-Edge routes (`/v1/media/image`, `/v1/authors/avatar/*`, `/v1/translations/*`, `/v1/reader-audio/*`) hop synchronously to `/v1/internal/accounts/product-session` on hardcoded `getContainer(env.DJANGO_BACKEND, "primary")`; direct Django routes pay a redundant preflight hop + double RS256 verification. | 15–20 concurrent asset loads saturate all 8 Gunicorn threads on one container, stalling library and sync APIs. |
| **RevenueCat V2 Storm & Quota-Before-Cache** | Non-Pro (`free`/`trial`/`plus`) requests trigger uncached live RevenueCat V2 HTTP calls in `UserQuotaLedgerDO`; `/v1/translations/blocks*`, `/v1/co-reader/co-reader/summary` (alias `/v1/ai/coreader/summary`), `/v1/hn/digest`, `/v1/hn/translate-comments` call `enforceEdgeUserQuota` before checking R2 cache. | 100% R2 cache hits pay external RevenueCat latency, risk `503 MEMBERSHIP_UNAVAILABLE`, and waste quota checks. |
| **R2 Write Amplification & Postgres TOAST Bloat** | `ContentStore.write_article_content()` performs 2× full-body readback GETs; hot `select_related("article")` queries across 5 Django apps load legacy `CanonicalArticle.content_json` TOAST blobs; 3 binary stores instantiate fresh `boto3.client("s3")` per call. | Multi-MB wire/RAM bloat on list endpoints, TLS handshake storms to R2, and doubled R2 read traffic on writes. |
| **External I/O Inside `transaction.atomic()`** | `complete_document_upload()` holds `select_for_update()` across 50–100 MB R2 download, PDF/EPUB parse, and re-upload; erasure & bulk delete run 1-by-1 R2 `delete_object()` inside atomic DB blocks; `create_and_build_export()` builds full ZIPs synchronously in HTTP threads. | Long DB row locks (`> 10 s`), connection-pool exhaustion, and partial-failure orphan R2 objects. |
| **`8×D` Cross-Table Regex Paywall Filter & Unindexed Search** | `exclude_owner_paywall_domains()` appends 8 `ILIKE`/`~*` regex predicates per domain across 3 tables on every Discover SQL recall; `search_user_library()` loads all items/highlights/notes into Python and sequentially downloads + AST-parses up to 500 R2 articles; key tables lack composite Postgres indexes. | Full sequential scans on Postgres and multi-second timeouts on 500-article libraries. |

### Binding Goals
1. **Eliminate all immediate 1×–10× scale cliffs** via Wave 1–2 code mitigations without weakening privacy, security, or OpenAPI contracts.
2. **Enforce permanent performance invariants mechanically** via all **6 Big-Tech Performance Governance Pillars** (`Structure > Lint > Rule`), blocking 100% of new regressions immediately while burning existing debt to `0`.
3. **Ship lock-safe production PostgreSQL 16 composite indexes and full-text search** in Wave 3 under explicit owner-approved Change IDs with exact rollback SQL.
4. **Replace all 5 hot-path architectural root causes** in Wave 4 so ReaderPod operates with `< 10 ms` DB transactions (`0` external I/O), `0` Django hops on pure-Edge routes, `0` RevenueCat/quota charges on 100% cache hits, protocol-level R2 checksums, and single-predicate indexed Discover SQL.

---

## 2. Scope, Waves & Explicit Non-Goals

### Wave Decomposition (Zero File Overlap Across Active Workstreams)
- **Phase 0 (This SDD & ADR PR — Docs/Spec/ADR/PR Template Only)**: [ADR-0930](../../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md), `docs/adr/README.md`, `specs/ROADMAP.md`, `specs/010-perf-engineering-and-root-cause-arch/{spec,plan,tasks,verification-plan}.md`, and Pillar 6 Capacity & Complexity Checklist in `.github/pull_request_template.md`.
- **Wave 1 + Wave 2 (Already In Flight — Pure Code + Mechanical CI Gates, Zero Schema Migrations)**:
  1. `perf/discover-cron-snapshot-and-intake-scale`: Checkpoint-resumable Discover cron, `discover-catalog-sync` batch size 50 + compact checkpoints, memoized `EditionIndex`, `rssOnlyOrigins` ETag cache, parallel `publish()` HEAD checks, podcast serving-authority cache.
  2. `perf/edge-admission-container-pool-and-quota-cache`: Short-TTL fail-closed positive admission cache + erasure invalidation, skip redundant preflight on direct Django proxy, 3-container pool distribution (`primary`/`replica-1`/`replica-2`), non-Pro RevenueCat DO caching + webhook/sync invalidation, R2 cache before quota on translation/summary/HN routes, `CryptoKey` cache, `extract.ts` single-pass DOM, `HEAD`/`304` on avatar/publisher assets.
  3. `perf/django-discovery-sync-and-related-sql`: Bulk prefetch + `select_related("article")` + HOT `update_fields` in `upsert_discover_catalog_batch`, lightweight `source_kind` source-directory query, `~Exists` in `get_related_catalog_items`, single 7d `UserSignal` query in `_recompute_platform_engagement`, join filter in `directory_authority.py`.
  4. `perf/django-storage-r2-singleton-and-defer-toast`: `conn_health_checks=True` on Postgres, `ChecksumSHA256` put verification, `delete_objects(1000)` batching, `.defer("article__content_json")` across `library`/`audio`/`ai_companion`, `on_commit` R2 deletes, `AudioBinaryStore` singleton, SQL pushdown in `list_library_items` & `list_notebook_entries`, sidecar locator validation, `httpx.Client` pooling.
  5. `perf/django-sync-extended-transactions-and-batching`: 3-phase lock-free `complete_document_upload` + `copy_object` + `DocumentBinaryStore`/`ExportArchiveStore` singletons, post-commit R2 erasure purge + deduplicated bucket sweep, SQL highlight/note search + raw-markdown early-exit mitigation, batched `push_sync_mutations`, zero-write idle `pull_sync_deltas`.
  6. `perf/perf-budget-scale-explain-ci-gates`: Pillars 1, 2, 4 & 5 mechanical CI enforcement (`scripts/perf-architecture-guard.py` + `docs/governance/perf-guard-baseline.json`, `backend/apps/core/perf_middleware.py`, `backend/apps/core/tests/test_perf_budgets_and_explain.py`, `infra/workers/perf-telemetry.ts`, `infra/workers/__tests__/perf-budget-and-scale.test.mjs`, `.github/workflows/backend-ci.yml`).
- **Wave 3 (Production Postgres 16 Concurrent Indexes & Full-Text Search — Separate Owner-Approved Change IDs)**:
  - **`CHG-2026-12-22-PG-PERF-INDEXES-01`**: Lock-safe `CREATE INDEX CONCURRENTLY` (`atomic = False`) composite and partial B-tree indexes across hot tables.
  - **`CHG-2026-12-22-PG-SEARCH-FTS-01`**: `pg_trgm` + `tsvector` GIN full-text search indexes + `search_excerpt` expand column eliminating R2 downloads from `search_user_library`.
- **Wave 4 (The 5 Root-Cause Architectural Refactors & Pillar 3 Paved Road Primitives)**:
  - Edge Revocation Fence in `UserQuotaLedgerDO`, event-driven RevenueCat state machine + mandatory `withCacheThenQuota()`, default-deferred `CanonicalArticle` Manager + stop-write/contract retirement of `content_json`, `StoragePurgeOutbox` + async ZIP export & STT offloading, write-time materialized `owner_paywall_excluded` + `registrable_domain`, unified `get_r2_client()` singleton, and burning `docs/governance/perf-guard-baseline.json` to `0`.

### Explicit Non-Goals
- Mutating production PlanetScale Postgres schema/indexes, Cloudflare bindings, or R2 buckets during Phase 0, Wave 1, or Wave 2 PRs (`AGENTS.md §3`).
- Weakening Zone A/B/C tenant isolation, caching negative/erased auth results, or allowing MCP OAuth tokens onto non-MCP routes (ADR-0925).
- Creating any shadow domain blocklist or bypassing ADR-0301 owner-only paywall approval and durable audit requirements.
- Introducing AWS dependencies, third-party external search clusters (e.g., Elasticsearch/Algolia), or breaking `/v1/*` OpenAPI or iOS DTO wire contracts.

---

## 3. Functional & Architectural Requirements

### A. Wave 1 + Wave 2 Baseline & Integration Requirements
- **FR-001 (Resumable Discover Intake & Bounded Edge Read Path)**: `refreshDiscoverCatalog` and `discover_catalog_pg_sync` MUST persist incremental checkpoints and yield cleanly via existing queue continuations before approaching Cloudflare Workers' 1,000-subrequest limit (`<= 300` subrequests per invocation), scaling cleanly to `>= 1,000` active sources and `>= 5,000` catalog items with memoized per-ETag/policy `EditionIndex`.
- **FR-002 (Post-Merge Observability Wiring)**: Immediately after Wave 1 and Wave 2 PRs merge into `main`, wire `backend/apps/core/perf_middleware.py` into Django `MIDDLEWARE` (`backend/readerpod/settings.py`) and wire `infra/workers/perf-telemetry.ts` (`RequestPerfTracker`) into `infra/workers/index.ts` so `Server-Timing` and `perf_slo_breach` telemetry run on every request.

### B. Wave 3 — Production PostgreSQL 16 Lock-Safe Indexes & Full-Text Search (Owner-Approved Change IDs)
- **FR-003 (`CHG-2026-12-22-PG-PERF-INDEXES-01` — Lock-Safe Composite & Partial Indexes)**:
  - All production index creations MUST use Django migrations with `atomic = False`, `CREATE INDEX CONCURRENTLY IF NOT EXISTS`, `connection.vendor == "postgresql"` guard, and automatic invalid-index recovery (`pg_index.indisvalid = false OR indisready = false` -> `DROP INDEX CONCURRENTLY IF EXISTS`) matching `0009_catalog_tin_bm25.py` and `0011_catalog_metadata_gin.py`.
  - Required indexes (17 indexes across 8 tables):
    1. `library_item`: `idx_library_item_user_state_saved` on `(user_id, state, saved_at DESC)`
    2. `library_item`: `idx_library_item_user_state_qorder` on `(user_id, state, queue_order ASC, saved_at DESC)`
    3. `library_item`: `idx_library_item_user_fav_saved` on `(user_id, saved_at DESC) WHERE is_favorite = true`
    4. `library_item`: `idx_library_item_user_completed` on `(user_id, article_id) WHERE read_completed = true OR progress_ratio >= 1.0`
    5. `discovery_catalog_item`: `idx_catalog_active_disc` on `(is_dead_link, is_suppressed, triage_action, discovered_at DESC)`
    6. `discovery_catalog_item`: `idx_catalog_source_active_pub` on `(source_id, is_dead_link, is_suppressed, published_at DESC)`
    7. `discovery_catalog_item`: `idx_catalog_timeless_active` on `(published_at DESC) WHERE is_timeless_classic = true AND is_dead_link = false AND is_suppressed = false`
    8. `discovery_engagement_dedup`: `idx_user_signal_item_created` on `(catalog_item_id, created_at DESC) WHERE is_anomaly_flagged = false`
    9. `discovery_engagement_dedup`: `idx_user_signal_user_created` on `(user_id, created_at DESC)`
    10. `sync_highlight`: `idx_sync_hl_user_active_item` on `(user_id, library_item_id, updated_at DESC) WHERE deleted_at IS NULL` and `idx_sync_hl_user_active_updated` on `(user_id, updated_at DESC) WHERE deleted_at IS NULL`
    11. `sync_note`: `idx_sync_note_user_active_item` on `(user_id, library_item_id, updated_at DESC) WHERE deleted_at IS NULL` and `idx_sync_note_user_active_updated` on `(user_id, updated_at DESC) WHERE deleted_at IS NULL`
    12. `sync_reading_history_event`, `ingestion_feed_subscription`, `extraction_import_job`:
        - `idx_sync_history_user_occurred` on `sync_reading_history_event (user_id, occurred_at DESC)`
        - `idx_sync_history_user_article` on `sync_reading_history_event (user_id, verified_article_id) WHERE verified_article_id IS NOT NULL`
        - `idx_feed_sub_user_status` on `ingestion_feed_subscription (user_id, status, created_at DESC)`
        - `idx_import_job_user_status_created` on `extraction_import_job (user_id, status, created_at DESC)`
- **FR-004 (`CHG-2026-12-22-PG-SEARCH-FTS-01` — Postgres 16 Native Multilingual & CJK Full-Text Search)**:
  - Enable `CREATE EXTENSION IF NOT EXISTS pg_trgm;` on PostgreSQL 16 (graceful SQLite fallback in local unit tests).
  - Expand `library_canonical_article` with a bounded `search_excerpt TEXT NOT NULL DEFAULT ''` column (PostgreSQL 11+ metadata-only constant-default `ADD COLUMN`, zero table rewrite; populated on write/backfill with normalized plain text capped at 32 KB UTF-8, strictly derived from `markdown_v1` AST).
  - Create 7 lock-safe `CONCURRENTLY` GIN indexes (`pg_trgm` for CJK/substring queries + `to_tsvector('simple', ...)` for multilingual full-text ranking):
    1. `idx_article_title_trgm` on `library_canonical_article USING gin (title gin_trgm_ops)`
    2. `idx_article_search_excerpt_trgm` on `library_canonical_article USING gin (search_excerpt gin_trgm_ops)`
    3. `idx_article_search_tsv_gin` on `library_canonical_article USING gin (to_tsvector('simple', coalesce(title, '') || ' ' || coalesce(search_excerpt, '')))`
    4. `idx_sync_hl_quoted_trgm` on `sync_highlight USING gin (quoted_text gin_trgm_ops) WHERE deleted_at IS NULL`
    5. `idx_sync_hl_quoted_tsv_gin` on `sync_highlight USING gin (to_tsvector('simple', coalesce(quoted_text, ''))) WHERE deleted_at IS NULL`
    6. `idx_sync_note_body_trgm` on `sync_note USING gin (body gin_trgm_ops) WHERE deleted_at IS NULL`
    7. `idx_sync_note_body_tsv_gin` on `sync_note USING gin (to_tsvector('simple', coalesce(body, ''))) WHERE deleted_at IS NULL`
  - `search_user_library()` MUST execute strictly tenant-scoped SQL (`library_item.user_id = user.id` AND `(visibility_zone = 'public' OR owner_user_id = user.id)`) performing **`0` R2 downloads** on the search hot path, supporting both English and Simplified Chinese (`zh-Hans`) queries, and preserving exact `/v1/sync/search` response schema.
- **FR-005 (Production Schema Change Gate — `AGENTS.md §3 & §7 D7`)**: Neither `CHG-2026-12-22-PG-PERF-INDEXES-01` nor `CHG-2026-12-22-PG-SEARCH-FTS-01` may execute on production PlanetScale Postgres without: (1) explicit human owner approval naming the exact Change ID, (2) advisory-lock serialized execution (`pg_advisory_lock`) before traffic cutover, (3) post-apply `pg_index.indisvalid = true` verification, (4) documented `DROP INDEX CONCURRENTLY` rollback SQL ready in advance, and (5) updating `APPLIED_MIGRATION_SOURCE` in `.github/workflows/backend-ci.yml` via protected merge.

### C. Wave 4 — The 5 Root-Cause Architectural Replacements & Pillar 3 Paved Road Primitives
- **FR-006 (Root Cause #1 — Edge Revocation Fence in `UserQuotaLedgerDO`)**:
  - Extend `UserQuotaLedgerDO` SQLite schema with a durable `owner_admission` table (`clerk_user_id`, `owner_provisioned`, `erased`, `erased_at_ms`, `verified_at_ms`).
  - Account erasure (`POST /v1/sync/account/erasure-requests` / `execute_verified_account_erasure`) MUST write `erased = true` into `UserQuotaLedgerDO` simultaneously with Clerk session/user revocation and fail closed if the fence write fails.
  - Pure-Edge routes MUST verify Clerk JWT + Edge/DO fence locally (`< 1 ms`, **0 Django hops** on warm hits). Direct Django proxy routes MUST omit the redundant preflight `/v1/internal/accounts/product-session` hop. Guarded behind safe-default ADR-0564 flag `EDGE_REVOCATION_FENCE_ENABLED`.
- **FR-007 (Root Cause #2 — Event-Driven RevenueCat State Machine + Mandatory `withCacheThenQuota()`)**:
  - RevenueCat webhooks (`/v1/sync/billing/webhooks/revenuecat`) and `/v1/sync/entitlements/sync` MUST push authoritative `(tier, status, expires_at_ms, event_timestamp_ms)` into `UserQuotaLedgerDO`, enforcing monotonic `event_timestamp_ms` ordering to ignore stale out-of-order events.
  - Extract a single canonical `withCacheThenQuota()` helper in `infra/workers/` and migrate ALL metered Edge AI/translation/HN/TTS routes (`/v1/translations/blocks*`, `/v1/co-reader/co-reader/summary` and alias `/v1/ai/coreader/summary`, `/v1/hn/digest`, `/v1/hn/translate-comments`, `/v1/reader-audio/audio/synthesize`) onto it so **0 routes** can bypass cache-first ordering.
- **FR-008 (Root Cause #3 — Protocol-Level R2 `ChecksumSHA256` & `CanonicalArticle.content_json` Retirement)**:
  - All R2 `put_object` calls for `markdown_v1` and `.sidecar.json` MUST use S3 `ChecksumSHA256` verification instead of 2× readback GETs (local/memory test fallback preserved).
  - Install a default-deferred Django `Manager` on `CanonicalArticle` (`get_queryset()` applies `.defer("content_json")`), expose `CanonicalArticle.objects_with_legacy_json` strictly for legacy `json_v1` fallback, stop writing `content_json` on new `markdown_v1` writes after backfill parity reaches 100%, and schedule `DROP COLUMN content_json` under a separate approved contract Change ID (`CHG-2026-XX-XX-PG-DROP-CONTENT-JSON-01`).
- **FR-009 (Root Cause #4 — Transactional Outbox, State-Machine Document Pipeline & Async Export/STT)**:
  - Add a durable `StoragePurgeOutbox` table (lock-safe Wave 4 expand migration) + Cloudflare Queue batch purge consumer (`delete_objects` up to 1,000 keys/call, idempotent retry, dead-letter alert) used by account erasure, library deletion, and bulk delete. `ErasureAuditReceipt.r2_verified_empty` MUST remain `False` until post-purge `list_objects_v2` confirms `0` remaining keys across all Zone B/C prefixes.
  - Lock in the 3-phase `ExtendedDocument` upload state machine (`UPLOADING -> PROCESSING -> READY/FAILED`) with S3 `copy_object` and zero DB locks held during binary download/parse/copy.
  - Offload `ExportJob` ZIP generation (`POST /v1/sync/portability/exports`, polled via `GET /v1/sync/portability/exports/{job_id}`) and long-running STT jobs to Cloudflare Queue workers so HTTP endpoints return `202 Accepted` / `QUEUED` cleanly without blocking Gunicorn threads (preserving existing `ExportJob` status polling contract).
- **FR-010 (Root Cause #5 — Write-Time Materialized `owner_paywall_excluded` & `registrable_domain`)**:
  - Expand `discovery_catalog_item` and `discovery_source` with `owner_paywall_excluded` (`BooleanField`, `default=False`) and `registrable_domain` (`CharField(max_length=255)`, `default=""`), plus partial composite index `idx_catalog_discover_eligible_pub` (`WHERE is_dead_link = false AND is_suppressed = false AND owner_paywall_excluded = false`).
  - Compute both columns on every write/upsert from the sole ADR-0301 paywall authority (`discover_owner_paywall.json` / runtime policy table); on every owner-approved policy revision, atomically recompute affected rows in bounded chunks by `registrable_domain` and attach the ADR-0301 audit reference.
  - Replace `8 × D` regex predicates in `exclude_owner_paywall_domains()` with `.filter(owner_paywall_excluded=False)` once policy-digest parity is verified (gated by ADR-0564 flag `MATERIALIZED_PAYWALL_PREDICATE_ENABLED`).
- **FR-011 (Pillar 3 — Unified Paved Road Primitives)**:
  - Consolidate all 4 Django R2 stores (`ContentStore`, `AudioBinaryStore`, `DocumentBinaryStore`, `ExportArchiveStore`) onto one shared `get_r2_client()` singleton in `backend/apps/core/r2.py` with `botocore.config.Config(connect_timeout=5, read_timeout=30, max_pool_connections=32)`.
  - Enforce container pool distribution (`primary`, `replica-1`, `replica-2`) inside `fetchDjangoContainer()` with an explicit typed allowlist for any leader-only route.

### D. Mechanical Governance Pillars & Anti-Patch Fitness Functions (Pillars 1–6)
- **FR-012 (Pillar 1 — Static AST Guard, `TEMP-PATCH` Expiry & Monotonic Ratchet)**:
  - `scripts/perf-architecture-guard.py --check` MUST enforce the **Mitigation vs. Remediation Split** via `temp_patch_expired_or_malformed` (ZERO baseline exemption): every temporary hot-path mitigation under `backend/apps/` or `infra/workers/` MUST carry `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` (valid ISO date + linked root-cause remediation GitHub Issue), and any malformed or expired (`expires < today_utc`) annotation MUST fail CI (exit `1`).
  - `scripts/perf-architecture-guard.py --check` MUST enforce all **4 Architectural Fitness Functions** and fail CI (exit `1`) on any increase above `docs/governance/perf-guard-baseline.json` across:
    - **FF-1 (`read_path_sync_saas_rpc` + cache-hit tests)**: zero synchronous external SaaS HTTP calls (e.g., RevenueCat V2 `api.revenuecat.com`) on read/cache-hit paths.
    - **FF-2 (`edge_asset_django_hop` + counting-mock tests)**: zero synchronous Django container hops on pure-Edge media/avatar/publisher-asset routes.
    - **FF-3 (`io_inside_atomic_tx`)**: zero cross-network R2/S3/HTTP I/O inside Postgres `transaction.atomic()` blocks (outside `transaction.on_commit()`).
    - **FF-4 (`direct_boto3_client`, `undeferred_content_json`, `loop_save_or_create`, `worker_hardcoded_primary_container`, plus write-time materialized paywall filter)**: zero raw `boto3.client(...)` outside approved singleton stores and zero dynamic per-row cross-table regex/ILIKE lists on high-frequency read filters.
  - Wave 4 MUST burn every ratcheted baseline count in `docs/governance/perf-guard-baseline.json` down to `0`.
- **FR-013 (Pillar 2 — 10× Scale-Shape CI Suite)**: CI MUST execute deterministic synthetic scale-shape tests covering 1,000-source Discover cron, 5,000-item Discover feed, 100 sync mutations, 200 bulk library updates, and 500-article library search.
- **FR-014 (Pillar 4 & Pillar 5 — Real Postgres 16 `EXPLAIN` Gate & SLO Telemetry)**: `Backend CI` MUST run `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` assertions on PostgreSQL 16 verifying index scan plans, and both Worker (`perf-telemetry.ts`) and Django (`PerformanceTelemetryMiddleware` in `perf_middleware.py`) MUST emit `Server-Timing` and structured `perf_slo_breach` logs on budget breaches.
- **FR-015 (Pillar 6 — PR Capacity, Anti-Patch & Complexity Checklist)**: `.github/pull_request_template.md` MUST require explicit declaration of **Root-Cause Fix vs. Time-Boxed Mitigation** (with `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` + remediation issue), **Whole-Family Audit** across sibling endpoints/stores, 10× scale cliff, max SQL/R2/HTTP budget, zero external I/O inside DB transactions, and cache-before-quota compliance.

---

## 4. Per-Route SLO & Resource Budgets (Non-Functional Requirements)

| Requirement | Route / Operation | Max SQL Queries | Max R2 Ops | Max Django / RC / HTTP Hops | Max DB Tx Hold | Target p95 Wall |
| --- | --- | --- | --- | --- | --- | --- |
| **NFR-001** | Pure-Edge Media / Avatar / Publisher Asset (`/v1/media/image`, `/v1/authors/avatar/*`, `/v1/publishers/asset/*`) | `0` | `<= 1` (`HEAD`/`GET`, `304` on ETag) | `0` Django hops (warm), `0` RC calls | `0 ms` | `< 60 ms` |
| **NFR-002** | Metered Edge AI / Translation / TTS Cache Hit (`X-ReaderPod-Cache: HIT`) | `0` | `<= 1` (`GET`) | `0` Django hops (warm), `0` RC calls, `0` quota charge | `0 ms` | `< 80 ms` |
| **NFR-003** | Discover Home / Section Page (5,000-item catalog snapshot) | `<= 8` (Django fallback) / `0` (Edge snapshot) | `<= 2` (conditional ETag) | `<= 1` Django hop (personalized only), `0` source-directory scans | `< 10 ms` | `< 180 ms` |
| **NFR-004** | Discover Cron `refreshDiscoverCatalog` (1,000 active sources) | Batched (`50`/req) | Incremental checkpoint per batch | `<= 300` subrequests/invocation + queue continuation | `< 10 ms` | `< 40 s` / slice |
| **NFR-005** | `GET /v1/library/items` & `GET /v1/reader-audio/notebook/annotations` (500-item library) | `<= 5` (O(1), SQL-paged) | `0` | `1` Django hop, `0` `content_json` TOAST reads | `< 10 ms` | `< 120 ms` |
| **NFR-006** | `GET /v1/sync/search` (500 articles + highlights + notes, post-Wave 3 FTS) | `<= 4` (GIN `pg_trgm`/`tsvector`) | `0` | `1` Django hop | `< 10 ms` | `< 150 ms` |
| **NFR-007** | `POST /v1/sync/push` (100 mutations) & `POST /v1/library/items/bulk` (200 items) | `<= 25` (push) / `<= 10` (bulk) | `0` inside DB tx (outbox/on-commit) | `1` Django hop | `< 10 ms` | `< 250 ms` |
| **NFR-008** | `POST /v1/extended/documents/{id}/complete` (100 MB PDF/EPUB) & Account Erasure | `<= 12` (split across 3 short txs) | Server-side `copy_object` / `delete_objects(1000)` outside tx | `0` external I/O inside `transaction.atomic()` | `< 10 ms` per tx | Async / bounded |

---

## 5. Critical Failure Paths & Fail-Closed Invariants

1. **Edge Revocation Fence Failure**: If writing `erased = true` to `UserQuotaLedgerDO` fails during `POST /v1/sync/account/erasure-requests`, the erasure request MUST stay in a retryable non-completed state and MUST NOT emit a completed `ErasureAuditReceipt`. If `UserQuotaLedgerDO` is unreachable on a pure-Edge route and no valid short-TTL admission exists, fail closed (`503` / `401`) rather than allowing an erased user through.
2. **RevenueCat Outage or Stale Webhook**: Stale webhooks (`event_timestamp_ms < stored_event_timestamp_ms`) MUST be ignored idempotently (`IGNORED_STALE`). If DO has no fresh entitlement and live RevenueCat V2 fails, fail closed with `503 MEMBERSHIP_UNAVAILABLE` (never grant free unlimited paid quota). Cache hits for already-authorized Zone A / owner-verified Zone C artifacts still succeed without touching RevenueCat.
3. **Partial `CREATE INDEX CONCURRENTLY` Failure**: If a Postgres concurrent index build aborts mid-flight, Postgres leaves an invalid catalog entry (`indisvalid = false`). Wave 3 migrations MUST inspect `pg_index` before creating, `DROP INDEX CONCURRENTLY IF EXISTS` any invalid entry, and re-create cleanly.
4. **StoragePurgeOutbox / Erasure Partial Failure**: If R2 batch deletion fails mid-sweep, outbox rows remain `PENDING`/`RETRYING` with exponential backoff; `ErasureAuditReceipt.r2_verified_empty` MUST ONLY flip to `True` after `list_objects_v2` verifies `0` objects remain across all private user prefixes.
5. **Zone C Cross-Tenant Search Isolation**: Post-Wave 3 Postgres FTS queries MUST filter by `library_item.user_id = requesting_user.id` AND `(article.visibility_zone = 'public' OR article.owner_user_id = requesting_user.id)`. A private Zone C article belonging to User A MUST NEVER appear in User B's search results even if its `search_excerpt` matches the query.
6. **Policy Revision Race on `owner_paywall_excluded`**: During an ADR-0301 paywall domain addition, the policy update handler MUST recompute `owner_paywall_excluded = True` atomically before marking the policy revision active; any concurrent catalog upsert reads the active policy revision and computes the flag deterministically.

---

## 6. Measurable Acceptance Criteria

- **AC-01**: `bash scripts/adr-governance-check.sh`, `bash scripts/contract-check.sh`, and Spec Kit integrity/hygiene checks exit `0` with zero violations and zero unresolved clarification markers.
- **AC-02**: `python3 scripts/perf-architecture-guard.py --check` rejects any expired or malformed `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` with zero baseline exemption, enforces all 4 Architectural Fitness Functions (`read_path_sync_saas_rpc`, `edge_asset_django_hop`, `io_inside_atomic_tx`, `direct_boto3_client`, plus `undeferred_content_json`, `loop_save_or_create`, `worker_hardcoded_primary_container`), passes unit tests (`scripts/__tests__/test_perf_architecture_guard.py`), and reaches `0` remaining baseline debt after Wave 4.
- **AC-03**: All 10× scale-shape tests (1,000-source Discover cron, 5,000-item Discover feed, 100 sync mutations, 200 bulk library ops, 500-article search) pass deterministically in CI within NFR-001..NFR-008 budgets.
- **AC-04**: Real PostgreSQL 16 `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` CI tests verify Index Scan / Bitmap Index Scan plans (zero unindexed `Seq Scan` regressions) on hot `CatalogItem`, `LibraryItem`, `UserSignal`, `Highlight`, `Note`, and post-Wave 3 FTS queries.
- **AC-05**: Wave 3 Change IDs (`CHG-2026-12-22-PG-PERF-INDEXES-01`, `CHG-2026-12-22-PG-SEARCH-FTS-01`) execute cleanly on PostgreSQL 16 with `indisvalid = true` on every index, verified rollback SQL, and updated `APPLIED_MIGRATION_SOURCE`.
- **AC-06**: Edge Revocation Fence proves `0` Django hops on warm pure-Edge media/avatar/translation/TTS routes AND immediate `401` rejection within `< 1 s` of account erasure.
- **AC-07**: `withCacheThenQuota()` proves `0` RevenueCat HTTP calls and `0` quota deductions on 100% R2 cache hits across every metered Edge route, while preserving fail-closed auth and Zone C isolation.
- **AC-08**: `CanonicalArticle.objects` defers `content_json` by default, `ContentStore` uses S3 `ChecksumSHA256` with `0` readback GETs on R2, and zero `transaction.atomic()` blocks contain R2/S3/HTTP I/O.
- **AC-09**: `exclude_owner_paywall_domains()` resolves via single indexed `owner_paywall_excluded = false` predicate with 100% parity against `discover_owner_paywall.json` and ADR-0301 policy revisions.
- **AC-10**: `Server-Timing` headers and structured `perf_slo_breach` telemetry emit cleanly across both Edge Worker and Django without breaking any `/v1/*` OpenAPI or iOS client contract.
