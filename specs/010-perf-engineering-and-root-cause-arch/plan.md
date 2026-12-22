# Implementation Plan: Root-Cause Performance Architecture & 6-Pillar Mechanical Governance

**Feature Spec**: [spec.md](spec.md)
**Related Issue**: [#930](https://github.com/alexj11324/readerPod/issues/930)
**ADR**: [ADR-0930](../../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md)
**Status**: Phase 0 Design Complete (Waves 1–2 In Flight; Wave 3 & Wave 4 Ready for Sequenced Execution)

---

## 1. End-to-End Target Architecture

### 1.1 Pure-Edge Auth, Edge Revocation Fence & Event-Driven Quota (`withCacheThenQuota`)
```text
iOS / iPadOS Client
  │  Authorization: Bearer <Clerk RS256 JWT>
  ▼
Cloudflare Edge Worker (infra/workers/index.ts + perf-telemetry.ts)
  ├─ 1. Verify RS256 JWT (cached CryptoKey per kid; fail-closed MCP audience isolation)
  ├─ 2. Pure-Edge route? (/v1/media/image, /v1/authors/avatar/*, /v1/publishers/asset/*,
  │                       /v1/translations/*, /v1/reader-audio/*, /v1/co-reader/*, /v1/hn/*)
  │       │
  │       ├─► Check isolate positive admission cache (TTL <= 60s, invalidated on erasure)
  │       ├─► Miss -> UserQuotaLedgerDO.checkOwnerAdmission(sub) (< 1 ms SQLite)
  │       │            ├─ erased == true  ──► 401 Unauthorized (IMMEDIATE FENCE)
  │       │            ├─ provisioned     ──► ADMIT (0 Django hops)
  │       │            └─ unknown         ──► 1× Django /v1/internal/accounts/product-session
  │       │                                    └─ active -> persist provisioned=true in DO
  │       │
  │       └─► Metered AI / Translation / HN / TTS route?
  │             └─► Mandatory withCacheThenQuota():
  │                   (a) Auth + Fence + Zone A/C Ownership check (fail-closed)
  │                   (b) R2 Cache GET ──► 100% HIT -> 200 OK (X-ReaderPod-Cache: HIT, 0 RC, 0 quota)
  │                   (c) Miss units   ──► UserQuotaLedgerDO local entitlement state machine
  │                                        (fed by RC webhooks + /v1/sync/entitlements/sync;
  │                                         bounded coalesced RC V2 fallback only on cold/expired)
  │
  └─ 3. Direct Django Proxy route? (/v1/library/*, /v1/sync/*, /v1/feeds/*, /v1/extended/*)
          └─► Skip redundant preflight hop; route via fetchDjangoContainer() pool
              (primary / replica-1 / replica-2; leader-only allowlist preserved;
               DirectClerkSessionBearerAuth enforced on /v1/sync/account/erasure-requests)
```

### 1.2 Django Storage, `< 10 ms` Transactions, Outbox & Indexed Postgres 16
```text
Django Container Pool (3 instances × 8 Gunicorn threads; conn_health_checks=True)
  ├─ backend/apps/core/perf_middleware.py (Server-Timing + perf_slo_breach)
  ├─ backend/apps/core/r2.py -> get_r2_client() singleton (pooled botocore.Config)
  ├─ CanonicalArticle.objects -> default .defer("content_json") Manager
  ├─ ContentStore.write_article_content() -> R2 put_object(ChecksumSHA256=...) (0 readback GETs)
  │
  ├─ Document Upload (3-Phase State Machine, < 10 ms per DB tx):
  │    Tx 1: SELECT FOR UPDATE -> UPLOADING -> PROCESSING (release lock)
  │    No Tx: R2 GET -> SHA-256 + DRM + parse -> S3 copy_object() (0 wire re-upload)
  │    Tx 2: Persist CanonicalArticle + LibraryItem + ExtendedDocument -> READY + Outbox cleanup
  │
  ├─ Account Erasure & Bulk Delete (Durable Outbox, 0 R2 I/O in Tx):
  │    Tx: Delete PG rows + write StoragePurgeOutbox rows + set DO erased=true fence
  │    Async Queue Worker: S3 delete_objects(1000) -> list_objects_v2 verify empty -> Receipt
  │
  ├─ ExportJob ZIP & Long STT -> Cloudflare Queue consumer (202 Accepted / async READY)
  │
  └─ PlanetScale Postgres 16:
       ├─ Wave 3 (CHG-2026-12-22-PG-PERF-INDEXES-01): 17 CONCURRENTLY composite/partial indexes
       ├─ Wave 3 (CHG-2026-12-22-PG-SEARCH-FTS-01): pg_trgm + tsvector GIN search (0 R2 reads)
       └─ Wave 4: owner_paywall_excluded + registrable_domain (1 indexed bool vs 8×D regexes)
```

---

## 2. Sequenced Wave Execution Plan

### Wave 1 + Wave 2 — In-Flight Tactical Mitigations & Pillars 1/2/4/5 CI Gates (Zero Schema Migrations)
Six parallel non-overlapping branches already own the tactical Wave 1–2 code and CI gates:
1. **`perf/discover-cron-snapshot-and-intake-scale`** (`infra/workers/discover*.ts`, `daily-reading.ts`, `public-reading.ts`, `rss-only.ts`, `serving-authority.ts`, `reading-*.ts`): incremental checkpointing + sliding-window concurrency in `refreshDiscoverCatalog`, `DJANGO_SYNC_BATCH_SIZE=50` + compact checkpoints, memoized `EditionIndex`, ETag `rssOnlyOrigins`, parallel `publish()` HEADs, cached podcast serving authority.
2. **`perf/edge-admission-container-pool-and-quota-cache`** (`infra/workers/index.ts`, `product-access.ts`, `user-quota-do.ts`, `revenuecat-membership.ts`, `integrations.ts`, `extract.ts`, `author-registry.ts`, `publisher-brand.ts`): short-TTL positive admission cache + erasure invalidation, skip redundant Django preflight, 3-container pool fan-out, non-Pro RC DO cache + invalidation, R2-before-quota ordering, `CryptoKey` caching, single-pass `extract.ts`, `HEAD`/`304` on avatars/brands.
3. **`perf/django-discovery-sync-and-related-sql`** (`backend/apps/discovery/`): batched `upsert_discover_catalog_batch` with `.select_related("article")` + HOT `update_fields`, `source_kind` fast path on `/catalog/source-directory`, `~Exists` on `get_related_catalog_items`, 1-query `_recompute_platform_engagement`, join filter in `directory_authority.py`.
4. **`perf/django-storage-r2-singleton-and-defer-toast`** (`backend/readerpod/settings.py`, `core/ai_gateway.py`, `library/`, `audio/`, `ai_companion/`, `extraction/`): `conn_health_checks`, `ChecksumSHA256`, `delete_objects(1000)`, `.defer("article__content_json")`, `on_commit` R2 delete, `AudioBinaryStore` singleton, SQL pushdown on library/notebook lists, sidecar locator validation, `httpx.Client` pooling.
5. **`perf/django-sync-extended-transactions-and-batching`** (`backend/apps/sync/`, `backend/apps/extended/`): 3-phase `complete_document_upload` + `copy_object` + cached boto3 clients, post-commit deduplicated R2 erasure purge, SQL highlight/note search + raw-markdown early exit, batched `push_sync_mutations`, zero-write idle `pull_sync_deltas`.
6. **`perf/perf-budget-scale-explain-ci-gates`** (`scripts/perf-architecture-guard.py`, `docs/governance/perf-guard-baseline.json`, `backend/apps/core/perf_middleware.py`, `backend/apps/core/tests/test_perf_budgets_and_explain.py`, `infra/workers/perf-telemetry.ts`, `infra/workers/__tests__/perf-budget-and-scale.test.mjs`, `.github/workflows/backend-ci.yml`): mechanical CI guard + ratchet baseline + 10× scale suite + Postgres 16 `EXPLAIN` gate + SLO telemetry helpers.

**Post-Wave-2 Wiring PR (Small Integration Follow-Up)**:
- Wire `apps.core.perf_middleware.PerformanceTelemetryMiddleware` into `MIDDLEWARE` in `backend/readerpod/settings.py`.
- Wire `RequestPerfTracker` from `infra/workers/perf-telemetry.ts` into `infra/workers/index.ts`.
- Lower `docs/governance/perf-guard-baseline.json` to match the post-Wave-2 merged debt counts.

---

### Wave 3 — Production PostgreSQL 16 Concurrent Indexes & Full-Text Search (Owner-Approved Change IDs)

Per `AGENTS.md §3` and `§7 D7`, every production Postgres schema/index change requires:
1. A named **Change ID** and **explicit written human owner approval** before applying to production PlanetScale Postgres.
2. Lock-safe `CREATE INDEX CONCURRENTLY` inside `atomic = False` Django migrations (zero `ACCESS EXCLUSIVE` table locks; `lock_timeout = '5s'`; `statement_timeout = '0'` scoped to the migration session).
3. Advisory-lock serialized execution (`SELECT pg_advisory_lock(hashtext('readerpod_prod_migrate')); ... SELECT pg_advisory_unlock(...);`) prior to traffic switch.
4. Verification that every created index has `indisvalid = true AND indisready = true` in `pg_index`.
5. Updating `APPLIED_MIGRATION_SOURCE` in `.github/workflows/backend-ci.yml` via protected merge after production apply succeeds.

#### Change ID 1: `CHG-2026-12-22-PG-PERF-INDEXES-01` (Lock-Safe Composite & Partial B-Tree Indexes)

**Target Django Migrations** (`atomic = False`, `connection.vendor == "postgresql"` guarded, reusing the invalid-index cleanup pattern from `0009_catalog_tin_bm25.py` and `0011_catalog_metadata_gin.py`):
- `backend/apps/library/migrations/0006_library_item_perf_indexes.py` (depends on `("library", "0005_read_progress_state")`)
- `backend/apps/discovery/migrations/0019_discovery_perf_indexes.py` (depends on `("discovery", "0018_discover_viewport_history")`)
- `backend/apps/sync/migrations/0003_sync_perf_indexes.py` (depends on `("sync", "0002_verified_reading_history")`)
- `backend/apps/ingestion/migrations/0002_feed_subscription_perf_index.py` (depends on `("ingestion", "0001_initial")`)
- `backend/apps/extraction/migrations/0004_import_job_perf_index.py` (depends on `("extraction", "0003_importjob_processing_started_at")`)

**Exact Forward SQL (`CREATE INDEX CONCURRENTLY`)**:
```sql
-- library_item
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_library_item_user_state_saved
  ON library_item (user_id, state, saved_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_library_item_user_state_qorder
  ON library_item (user_id, state, queue_order ASC, saved_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_library_item_user_fav_saved
  ON library_item (user_id, saved_at DESC)
  WHERE is_favorite = true;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_library_item_user_completed
  ON library_item (user_id, article_id)
  WHERE read_completed = true OR progress_ratio >= 1.0;

-- discovery_catalog_item & discovery_engagement_dedup
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_catalog_active_disc
  ON discovery_catalog_item (is_dead_link, is_suppressed, triage_action, discovered_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_catalog_source_active_pub
  ON discovery_catalog_item (source_id, is_dead_link, is_suppressed, published_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_catalog_timeless_active
  ON discovery_catalog_item (published_at DESC)
  WHERE is_timeless_classic = true AND is_dead_link = false AND is_suppressed = false;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_user_signal_item_created
  ON discovery_engagement_dedup (catalog_item_id, created_at DESC)
  WHERE is_anomaly_flagged = false;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_user_signal_user_created
  ON discovery_engagement_dedup (user_id, created_at DESC);

-- sync_highlight, sync_note, sync_reading_history_event
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_hl_user_active_item
  ON sync_highlight (user_id, library_item_id, updated_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_hl_user_active_updated
  ON sync_highlight (user_id, updated_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_note_user_active_item
  ON sync_note (user_id, library_item_id, updated_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_note_user_active_updated
  ON sync_note (user_id, updated_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_history_user_occurred
  ON sync_reading_history_event (user_id, occurred_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_history_user_article
  ON sync_reading_history_event (user_id, verified_article_id)
  WHERE verified_article_id IS NOT NULL;

-- ingestion_feed_subscription & extraction_import_job
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_feed_sub_user_status
  ON ingestion_feed_subscription (user_id, status, created_at DESC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_import_job_user_status_created
  ON extraction_import_job (user_id, status, created_at DESC);
```

**Exact Rollback SQL (`CHG-2026-12-22-PG-PERF-INDEXES-01`)**:
```sql
DROP INDEX CONCURRENTLY IF EXISTS idx_library_item_user_state_saved;
DROP INDEX CONCURRENTLY IF EXISTS idx_library_item_user_state_qorder;
DROP INDEX CONCURRENTLY IF EXISTS idx_library_item_user_fav_saved;
DROP INDEX CONCURRENTLY IF EXISTS idx_library_item_user_completed;
DROP INDEX CONCURRENTLY IF EXISTS idx_catalog_active_disc;
DROP INDEX CONCURRENTLY IF EXISTS idx_catalog_source_active_pub;
DROP INDEX CONCURRENTLY IF EXISTS idx_catalog_timeless_active;
DROP INDEX CONCURRENTLY IF EXISTS idx_user_signal_item_created;
DROP INDEX CONCURRENTLY IF EXISTS idx_user_signal_user_created;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_hl_user_active_item;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_hl_user_active_updated;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_note_user_active_item;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_note_user_active_updated;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_history_user_occurred;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_history_user_article;
DROP INDEX CONCURRENTLY IF EXISTS idx_feed_sub_user_status;
DROP INDEX CONCURRENTLY IF EXISTS idx_import_job_user_status_created;
```

---

#### Change ID 2: `CHG-2026-12-22-PG-SEARCH-FTS-01` (Postgres 16 `pg_trgm` + `tsvector` GIN Library Search)

**Target Django Migrations** (`atomic = False` for concurrent GIN index creation; separate metadata-only expand migration for `search_excerpt`):
- `backend/apps/library/migrations/0007_canonicalarticle_search_excerpt.py` (adds `search_excerpt = models.TextField(blank=True, default="", db_default="")` — instant metadata-only DDL on Postgres 16)
- `backend/apps/library/migrations/0008_article_fts_gin_indexes.py` (`atomic = False`, `CREATE EXTENSION IF NOT EXISTS pg_trgm;` + concurrent GIN indexes on `library_canonical_article`)
- `backend/apps/sync/migrations/0004_sync_fts_gin_indexes.py` (`atomic = False`, concurrent GIN indexes on `sync_highlight` and `sync_note`)

**Exact Forward SQL (`CREATE INDEX CONCURRENTLY`)**:
```sql
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- Instant metadata-only expand column on Postgres 16 (zero table rewrite)
ALTER TABLE library_canonical_article
  ADD COLUMN IF NOT EXISTS search_excerpt TEXT NOT NULL DEFAULT '';

-- Multilingual + CJK full-text & trigram indexes on library_canonical_article
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_article_title_trgm
  ON library_canonical_article USING gin (title gin_trgm_ops);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_article_search_excerpt_trgm
  ON library_canonical_article USING gin (search_excerpt gin_trgm_ops);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_article_search_tsv_gin
  ON library_canonical_article USING gin (
    to_tsvector('simple', coalesce(title, '') || ' ' || coalesce(search_excerpt, ''))
  );

-- Active highlights & notes full-text & trigram indexes
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_hl_quoted_trgm
  ON sync_highlight USING gin (quoted_text gin_trgm_ops)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_hl_quoted_tsv_gin
  ON sync_highlight USING gin (to_tsvector('simple', coalesce(quoted_text, '')))
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_note_body_trgm
  ON sync_note USING gin (body gin_trgm_ops)
  WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sync_note_body_tsv_gin
  ON sync_note USING gin (to_tsvector('simple', coalesce(body, '')))
  WHERE deleted_at IS NULL;
```

**Backfill & Application Cutover**:
1. Deploy dual-write of `CanonicalArticle.search_excerpt` (normalized plain text from `markdown_v1` AST, capped at 32 KB UTF-8) on article ingest and re-extraction.
2. Run resumable, rate-limited management command `backfill_article_search_excerpt --batch-size 200` (requires real R2 credentials on Postgres; idempotent cursor on `id`).
3. Switch `search_user_library()` (`backend/apps/sync/service.py`) on PostgreSQL to query `tsvector` (`websearch_to_tsquery('simple', q)`) + `pg_trgm` (`ILIKE` for CJK / short tokens) joined strictly through `library_item.user_id = user.id` AND `(visibility_zone = 'public' OR owner_user_id = user.id)` — achieving **`0` R2 downloads** on search while retaining SQLite fallback for local dev/unit tests.

**Exact Rollback SQL (`CHG-2026-12-22-PG-SEARCH-FTS-01`)**:
```sql
DROP INDEX CONCURRENTLY IF EXISTS idx_article_title_trgm;
DROP INDEX CONCURRENTLY IF EXISTS idx_article_search_excerpt_trgm;
DROP INDEX CONCURRENTLY IF EXISTS idx_article_search_tsv_gin;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_hl_quoted_trgm;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_hl_quoted_tsv_gin;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_note_body_trgm;
DROP INDEX CONCURRENTLY IF EXISTS idx_sync_note_body_tsv_gin;
-- Only after application code stops referencing search_excerpt:
ALTER TABLE library_canonical_article DROP COLUMN IF EXISTS search_excerpt;
```

---

### Wave 4 — The 5 Root-Cause Architectural Refactors & Pillar 3 Paved Road Primitives

Each Wave 4 refactor ships as a focused, independently verifiable PR gated behind safe-default ADR-0564 feature flags where behavioral cutover carries risk, and updates `docs/governance/perf-guard-baseline.json` monotonically downward until every rule reaches **`0`**.

#### 4.1 Pillar 3 Paved Road Primitives (`Structure > Lint > Rule`)
1. **`backend/apps/core/r2.py` — Unified `get_r2_client()` Singleton**:
   - Single thread-safe lock + credential-tuple cache + `botocore.config.Config(connect_timeout=5, read_timeout=30, max_pool_connections=32)` + shared `delete_prefix_batched(client, bucket, prefix)` (`delete_objects` chunks of 1,000) + `put_object_checked(client, bucket, key, body, content_type)` (`ChecksumSHA256`).
   - Migrate `ContentStore` (`library/storage.py`), `AudioBinaryStore` (`audio/service.py`), `DocumentBinaryStore` (`extended/service.py`), and `ExportArchiveStore` (`sync/service.py`) to call `get_r2_client()`. Burns `direct_boto3_client` baseline to `0`.
2. **Default-Deferred `CanonicalArticle` Manager (`backend/apps/library/models.py`)**:
   - `class CanonicalArticleManager(models.Manager): def get_queryset(self): return super().get_queryset().defer("content_json")`
   - `objects = CanonicalArticleManager()` and `objects_with_legacy_json = models.Manager()`.
   - Burns `undeferred_content_json` baseline to `0` structurally.
3. **Mandatory `withCacheThenQuota()` Helper (`infra/workers/quota-gate.ts`)**:
   - Single typed wrapper enforcing `Auth + Edge Revocation Fence + Zone A/C ownership -> R2 cache check -> UserQuotaLedgerDO reserve/charge -> provider call -> cache write -> commit`.
   - Migrate `/v1/translations/blocks`, `/v1/translations/blocks/stream`, `/v1/co-reader/co-reader/summary` (alias `/v1/ai/coreader/summary`), `/v1/hn/digest`, `/v1/hn/translate-comments`, and `/v1/reader-audio/audio/synthesize` onto `withCacheThenQuota()`.
4. **Unified Container Pool Router (`infra/workers/django-container.ts`)**:
   - Consolidate `fetchDjangoContainer()` routing across `primary`, `replica-1`, and `replica-2` (`wrangler.jsonc` `max_instances: 3`), isolating leader-only routes via a single audited `LEADER_ONLY_PATHS` set. Burns `worker_hardcoded_primary_container` baseline to `0`.

#### 4.2 Root Cause #1 — Edge Revocation Fence (`UserQuotaLedgerDO` + Erasure Hook)
- Add SQLite table `owner_admission (clerk_user_id TEXT PRIMARY KEY, owner_provisioned INTEGER NOT NULL, erased INTEGER NOT NULL DEFAULT 0, erased_at_ms INTEGER, verified_at_ms INTEGER NOT NULL)` in `UserQuotaLedgerDO` (`infra/workers/user-quota-do.ts`).
- Add authenticated internal DO endpoints: `POST /internal/admission/verify`, `POST /internal/admission/fence-erase`, `POST /internal/admission/seed-provisioned`.
- Wire `POST /v1/sync/account/erasure-requests` (Edge gateway + Django erasure workflow callback) to call `fence-erase` simultaneously with Clerk session/user revocation, invalidating isolate positive-admission cache immediately.
- Roll out behind `EDGE_REVOCATION_FENCE_ENABLED` (ADR-0564) after synthetic erasure-fence verification proves `< 1 s` revocation and `0` Django hops on warm pure-Edge routes.

#### 4.3 Root Cause #2 — Event-Driven RevenueCat State Machine
- Extend `UserQuotaLedgerDO` with `POST /internal/entitlement/push` accepting `{ tier, status, expiresAtMs, eventTimestampMs, source: "webhook" | "sync" }`, guarded by `X-Worker-Secret` and monotonic `eventTimestampMs >= storedEventTimestampMs`.
- Wire Django's RevenueCat webhook handler (`/v1/sync/billing/webhooks/revenuecat`) and `/v1/sync/entitlements/sync` to push state updates into the user's `UserQuotaLedgerDO` (via `transaction.on_commit()` — never inside `transaction.atomic()`!).
- Hot path reads local DO SQLite state with zero external RevenueCat HTTP calls; single-flight coalesced RevenueCat V2 fallback triggers only on cold miss, `?refresh=1`, or `now > expiresAtMs`.

#### 4.4 Root Cause #3 — Stop-Write & Contract Retirement of `CanonicalArticle.content_json`
- Verify 100% `markdown_v1` parity on Postgres via `ContentMigrationLedger` (`migrate_content_markdown --verify` with real R2 credentials per `AGENTS.md §7 D7`).
- Stop populating `CanonicalArticle.content_json` on new `markdown_v1` writes behind `STOP_WRITE_CONTENT_JSON_ENABLED` flag.
- After zero production reads/writes are confirmed in telemetry, open a separate approved contract Change ID (`CHG-2026-XX-XX-PG-DROP-CONTENT-JSON-01`) to drop `library_canonical_article.content_json`.

#### 4.5 Root Cause #4 — `StoragePurgeOutbox`, 3-Phase Document Pipeline & Async ZIP/STT
- Expand migration (separate approved Change ID `CHG-2026-XX-XX-PG-PURGE-OUTBOX-01`) creating `core_storage_purge_outbox (id, bucket, key_or_prefix, is_prefix, reason, owner_user_id, erasure_request_id, status, attempts, next_attempt_at, last_error, created_at, completed_at)` with index `(status, next_attempt_at)`.
- All R2 deletions triggered by account erasure, library delete, bulk delete, and staged upload cleanup insert outbox rows inside the DB transaction and trigger async Cloudflare Queue batch `delete_objects(1000)` post-commit — eliminating all remaining `io_inside_atomic_tx` debt (`0` in baseline!).
- Convert `POST /v1/sync/portability/exports` (`create_and_build_export`, polled via `GET /v1/sync/portability/exports/{job_id}`) to enqueue an async `export_zip_build` Cloudflare Queue job (returning `QUEUED` immediately; consumer streams/writes ZIP to R2 and flips `ExportJob.status = READY`), and offload long-running STT synthesis to async queue execution.

#### 4.6 Root Cause #5 — Write-Time Materialized `owner_paywall_excluded` & `registrable_domain`
- Expand migration (separate approved Change ID `CHG-2026-XX-XX-PG-PAYWALL-MAT-01`) adding `owner_paywall_excluded BOOLEAN NOT NULL DEFAULT false` and `registrable_domain VARCHAR(255) NOT NULL DEFAULT ''` to `discovery_catalog_item` and `discovery_source`, plus `CREATE INDEX CONCURRENTLY idx_catalog_discover_eligible_pub ON discovery_catalog_item (published_at DESC) WHERE is_dead_link = false AND is_suppressed = false AND owner_paywall_excluded = false` and `idx_catalog_registrable_domain ON discovery_catalog_item (registrable_domain)`.
- Compute both columns deterministically on every `CatalogItem` / `DiscoverySource` write/upsert via `metadata_policy.discover_owner_paywall_held(...)`.
- Extend ADR-0301 policy-revision apply flow (`backend/apps/discovery/operating_policy.py`) to atomically refresh affected rows in bounded chunks keyed by `registrable_domain` and verify parity before activating the new policy digest.
- Cut over `exclude_owner_paywall_domains()` to `.filter(owner_paywall_excluded=False)` behind `MATERIALIZED_PAYWALL_PREDICATE_ENABLED` (ADR-0564), with a unit-tested parity invariant ensuring identical results to `discover_owner_paywall.json` across exact domains, subdomains, source domains, feed URLs, and canonical URLs.

---

## 3. Security, Privacy & Governance Invariants Matrix

| Invariant | Enforcement Mechanism |
| --- | --- |
| **Zone A / B / C Isolation** | FTS search filters strictly by `library_item.user_id = user.id` + `(visibility_zone='public' OR owner_user_id=user.id)`; `withCacheThenQuota()` checks auth + Zone C ownership before touching R2 cache; `StoragePurgeOutbox` verifies empty private prefixes before `ErasureAuditReceipt.r2_verified_empty=True`. |
| **ADR-0301 Owner Paywall Authority** | `owner_paywall_excluded` is strictly derived from `discover_owner_paywall.json` / approved runtime policy; never modifies `is_active`/`is_withdrawn`; zero shadow lists; owner-only approval + audit preserved. |
| **ADR-0307 Signed-In Product Access** | Negative/erased/error admission results are NEVER cached positively; `UserQuotaLedgerDO` fence fails closed on erasure or DO unavailability. |
| **ADR-0925 Direct-Session Erasure & MCP Isolation** | `POST /v1/sync/account/erasure-requests` keeps `DirectClerkSessionBearerAuth`; `/v1/mcp` keeps strict OAuth 2.1 RS256 `iss` + `aud` + active-owner admission; container pool never weakens header stripping. |
| **AGENTS.md §3 & §7 D7 Schema Safety** | Every Wave 3 & Wave 4 Postgres migration uses lock-safe `CONCURRENTLY` / instant expand DDL, requires named Change ID + explicit human owner approval + rollback SQL + advisory lock + `APPLIED_MIGRATION_SOURCE` update. |
| **Anti-Patch / `TEMP-PATCH` & 4 Fitness Functions** | Temporary mitigations MUST carry `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` (expired/malformed always fails CI exit 1 with zero baseline exemption). All 4 red-line fitness functions (`read_path_sync_saas_rpc`, `edge_asset_django_hop`, `io_inside_atomic_tx`, `direct_boto3_client` + materialized paywall filter) are enforced mechanically in CI (`scripts/perf-architecture-guard.py` + `perf-budget-and-scale.test.mjs`). |
| **ADR-0564 Deploy vs. Exposure Separation** | High-risk Wave 4 cutovers (`EDGE_REVOCATION_FENCE_ENABLED`, `STOP_WRITE_CONTENT_JSON_ENABLED`, `MATERIALIZED_PAYWALL_PREDICATE_ENABLED`) deploy disabled-by-default and activate only after staging/synthetic verification. |
