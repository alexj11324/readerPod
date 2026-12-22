# ADR-0930: Root-Cause Performance Architecture & 6-Pillar Mechanical Governance

- **Status**: Proposed (Wave 1–2 code mitigations and Pillar 1/2/4/5 CI gates in flight; Wave 3 production Postgres migrations and Wave 4 root-cause refactors gated by separate Change IDs and PRs)
- **Date**: 2026-12-22
- **Related Issue**: `#930`
- **Owners**: Edge Gateway (`infra/workers/`), Backend Core & Storage (`backend/apps/`), CI & Release Governance (`.github/`, `scripts/`)
- **Specification**: [specs/010-perf-engineering-and-root-cause-arch/spec.md](../../specs/010-perf-engineering-and-root-cause-arch/spec.md)
- **Relates To**: [ADR 0004](0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR 0006](0006-ai-provider-cost-governance-and-routing.md), [ADR-0033](ADR-0033-markdown-first-content-architecture.md), [ADR-0291](ADR-0291-durable-unbounded-discover-intake.md), [ADR-0294](ADR-0294-single-discover-pager-and-unread-ranking.md), [ADR-0301](ADR-0301-runtime-policy-and-durable-action-audit.md), [ADR-0307](ADR-0307-signed-in-product-access.md), [ADR-0564](ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0925](ADR-0925-mcp-oauth-only-and-pat-retirement.md)

## Context

ReaderPod's architecture spans a Cloudflare Edge Worker + Durable Objects (`UserQuotaLedgerDO`) + Cloudflare R2 + Cloudflare Containers running Django Ninja (8 Gunicorn threads per container) backed by PlanetScale PostgreSQL 16. Recent feature and security hardening (ADR-0301 owner paywall separation, ADR-0307 signed-in product admission, ADR-0033 `markdown_v1` migration, RevenueCat V2 entitlement verification, and independent blog catalog expansion to 563+ active Discover sources) surfaced systemic performance bottlenecks caused by stacking synchronous correctness/security checks directly onto hot request paths and database transactions:

1. **Synchronous Django Admission Hops on Pure-Edge Routes & Single-Container Saturation**: Every signed media, avatar, translation, and TTS request hopped synchronously to Django's `/v1/internal/accounts/product-session` on a single hardcoded container (`getContainer(env.DJANGO_BACKEND, "primary")`), and direct Django routes paid a redundant preflight hop plus double RS256 verification. A single screen loading 15–20 media/avatar assets saturated all 8 Gunicorn threads.
2. **Per-Request Live RevenueCat V2 Storms & Quota-Before-Cache Charging**: Non-Pro (`free`/`trial`/`plus`) users triggered uncached live RevenueCat V2 HTTP calls inside `UserQuotaLedgerDO`, and AI/translation/HN routes invoked `enforceEdgeUserQuota` before checking R2 cache — paying latency, external HTTP subrequests, and quota checks on 100% R2 cache hits.
3. **2× R2 Readback GETs & Postgres TOAST Bloat (`CanonicalArticle.content_json`)**: `ContentStore.write_article_content()` re-downloaded the entire Markdown and sidecar payloads after `put_object` to verify integrity, while hot `select_related("article")` queries across `library`, `audio`, `ai_companion`, `sync`, and `extended` unconditionally pulled legacy `CanonicalArticle.content_json` TOAST blobs over the Postgres wire.
4. **External R2/HTTP I/O & 50–100 MB Transfers Inside `transaction.atomic()`**: `complete_document_upload()` held a `select_for_update()` row lock across R2 download, 50–100 MB PDF/EPUB parsing, and re-upload; `_purge_owner_application_storage()` and bulk library deletions performed synchronous 1-by-1 R2 `delete_object()` calls inside DB transactions; `create_and_build_export()` built full ZIP archives synchronously in HTTP request threads; and `AudioBinaryStore`, `DocumentBinaryStore`, and `ExportArchiveStore` constructed fresh `boto3.client("s3")` instances on every call.
5. **`8×D` Cross-Table Regex Predicates on Every Discover SQL Read & Unindexed Library Search**: `exclude_owner_paywall_domains()` emitted 8 `ILIKE`/`~*` regex predicates per paywall domain across `discovery_catalog_item`, `discovery_source`, and `library_canonical_article` on every Discover SQL recall, preventing index-only scans. Simultaneously, `search_user_library()` loaded every `LibraryItem`, `Highlight`, and `Note` into Python and sequentially downloaded and AST-parsed up to 500 R2 articles, while Discover cron (`refreshDiscoverCatalog`) exceeded Cloudflare Workers' 1,000-subrequest limit once active sources passed 563+.

Piling tactical caches onto hot paths without replacing these five root causes — and without mechanical CI enforcement — guarantees regressions under 10× catalog and user growth.

## Decision

ReaderPod adopts **(A) Five Root-Cause Architectural Replacements** executed cleanly across Waves 1–4, and **(B) Six Mechanical Performance Governance Pillars** following **`Structure > Lint > Rule`** discipline. Every replacement MUST preserve Zone A/B/C tenant isolation, ADR-0301 owner-only paywall governance, ADR-0307 fail-closed admission, and ADR-0925 direct-session erasure security.

---

### Part A — The 5 Root-Cause Architectural Replacements

#### 1. Edge Revocation Fence (Replaces Synchronous Django `/v1/internal/accounts/product-session` Hops)
- **Root Cause Eliminated**: Synchronous Django round-trips from pure-Edge routes (`/v1/media/image`, `/v1/authors/avatar/*`, `/v1/publishers/asset/*`, `/v1/translations/*`, `/v1/reader-audio/*`, `/v1/co-reader/*`, `/v1/hn/*`) and double-hops on direct Django proxy routes.
- **Target Architecture**:
  - Per-user `UserQuotaLedgerDO` (SQLite-backed Cloudflare Durable Object) holds an authoritative, strongly consistent **`erased` revocation fence** (`erased: boolean`, `erased_at_ms`, `owner_provisioned: boolean`, `verified_at_ms`).
  - On account erasure (`POST /v1/sync/account/erasure-requests` and `execute_verified_account_erasure`), the erasure workflow **simultaneously** (a) revokes Clerk sessions/user and (b) writes `erased = true` into the user's `UserQuotaLedgerDO` (persisted durably in DO SQLite) and invalidates any isolate positive-admission cache.
  - Pure-Edge routes verify Clerk RS256 JWT (with cached `CryptoKey`) and check local Edge/DO authority (`< 1 ms`, **0 Django hops**). Unprovisioned users perform a one-time fail-closed admission check against Django `/v1/internal/accounts/product-session` that seeds `owner_provisioned = true` in the DO with bounded TTL (fail-closed: negative/error/erasure states are NEVER cached positively).
  - Direct Django proxy routes skip the redundant Edge preflight hop and rely on Django's single authoritative `active_product_profile()` check.
  - **Security Invariants Preserved**: `POST /v1/sync/account/erasure-requests` retains `DirectClerkSessionBearerAuth` (ADR-0925), `/v1/mcp` retains strict OAuth 2.1 audience + active-owner admission, and any erasure fence write failure fails closed rather than silently skipping revocation.

#### 2. Event-Driven RevenueCat State Machine + Mandatory `withCacheThenQuota()` Paved Road
- **Root Cause Eliminated**: Per-request live RevenueCat V2 HTTP calls for Free/Trial/Plus users and routes calling quota/RevenueCat before checking R2 cache.
- **Target Architecture**:
  - RevenueCat StoreKit 2 webhooks (`/v1/sync/billing/webhooks/revenuecat`) and client-triggered entitlement sync (`/v1/sync/entitlements/sync`) push authoritative tier (`free` | `trial` | `plus` | `pro`), status, `expires_at_ms`, and monotonic `event_timestamp_ms` directly into the user's `UserQuotaLedgerDO` SQLite state machine.
  - Request hot paths read entitlement state locally from `UserQuotaLedgerDO` (**0 external RevenueCat HTTP calls** while fresh and unexpired). Only on cold miss, explicit `?refresh=1`, or expired entitlement window does the DO perform a single coalesced bounded RevenueCat V2 fallback (failing closed with `503 MEMBERSHIP_UNAVAILABLE` if state is unknown and RevenueCat is unreachable).
  - Introduce a single mandatory Edge helper **`withCacheThenQuota(ctx, { checkCache, reserveAndExecute, commitUsage })`** for every AI, translation, HN digest, and TTS route:
    1. Enforce fail-closed auth + Edge Revocation Fence + Zone A/C ownership authorization **first**.
    2. Check permission-scoped R2 cache **before** calling `UserQuotaLedgerDO` or RevenueCat.
    3. On 100% cache hit, return immediately with `X-ReaderPod-Cache: HIT`, **0 quota reservation/charge**, and **0 RevenueCat calls**.
    4. Reserve and commit quota strictly for actual uncached miss units (e.g., miss blocks/segments).

#### 3. Protocol-Level R2 Integrity (`ChecksumSHA256`) + Expand/Contract Retirement of `CanonicalArticle.content_json`
- **Root Cause Eliminated**: 2× full-body R2 readback GETs on every article/translation write and multi-MB PostgreSQL TOAST deserialization on every `select_related("article")` query.
- **Target Architecture**:
  - Enforce [ADR-0033](ADR-0033-markdown-first-content-architecture.md) R2 UTF-8 `markdown_v1` + minimal `.sidecar.json` as the sole authoritative body.
  - Replace `verify_readback=True` full-body `get_text()` downloads in `ContentStore.write_article_content()` and `write_translation_content()` with S3/R2 protocol-level **`ChecksumSHA256`** (base64-encoded SHA-256 passed on `put_object`, verified server-side by R2 before returning `200 OK`), while preserving readback verification only for local/in-memory test stores that do not validate S3 checksum headers.
  - **Expand/Contract Retirement of `CanonicalArticle.content_json`**:
    - *Interim (Wave 2–4)*: Install a default-deferred Django `Manager` on `CanonicalArticle` that automatically applies `.defer("content_json")` to all queries, exposing an explicit opt-in `CanonicalArticle.objects_with_legacy_json` (or `.only("content_json")`) strictly for legacy `json_v1` fallback paths.
    - *Stop-Write Phase (Wave 4)*: Stop writing `CanonicalArticle.content_json` on all new `markdown_v1` imports once `ContentMigrationLedger` confirms 100% `markdown_v1` backfill parity on Postgres.
    - *Contract Phase (Separate Approved Change ID)*: Drop `library_canonical_article.content_json` after zero reads/writes are confirmed in production telemetry.

#### 4. Transactional Outbox + State-Machine Document, Export & STT Pipeline
- **Root Cause Eliminated**: R2/S3/HTTP I/O, 50–100 MB PDF/EPUB transfers, 1-by-1 R2 deletions, and synchronous ZIP archive assembly inside `transaction.atomic()` or HTTP request threads.
- **Target Architecture**:
  - **Hard Invariant**: Every Django `transaction.atomic()` block MUST execute in `< 10 ms` and perform **`0` external R2, S3, or HTTP calls**.
  - **3-Phase Document Upload State Machine (`ExtendedDocument`)**:
    - *Phase 1 (short atomic tx, `< 10 ms`)*: `select_for_update()` verifies ownership/idempotency, transitions `UPLOADING -> PROCESSING` (claim lease), and commits/releases the DB lock.
    - *Phase 2 (outside DB tx)*: Download/stream/verify SHA-256, run DRM check & PDF/EPUB extraction without duplicating 100 MB buffers via `latin-1`, and promote the verified binary using server-side S3 **`copy_object`** (zero wire re-upload).
    - *Phase 3 (short atomic tx, `< 10 ms`)*: Lock row, persist `CanonicalArticle`/`LibraryItem`/`ExtendedDocument` metadata, transition to `READY` / `FALLBACK_ORIGINAL_ONLY` / `FAILED`, and enqueue staged-upload cleanup via outbox/on-commit.
  - **Durable `StoragePurgeOutbox` + Async Batch `delete_objects(1000)`**:
    - Account erasure (`execute_verified_account_erasure`), library item deletion, and bulk delete write durable R2 purge records to `StoragePurgeOutbox` inside the DB transaction (or enqueue to Cloudflare Queue via `transaction.on_commit`), then asynchronously purge R2 keys in S3 **`delete_objects` batches of up to 1,000 keys** (eliminating duplicate bucket sweeps and surviving mid-purge container restarts while preserving `ErasureAuditReceipt.r2_verified_empty = True` verification before completion).
  - **Async ZIP Export & STT Offloading**:
    - `POST /v1/sync/portability/exports` creates a `QUEUED` `ExportJob` and dispatches work asynchronously to Cloudflare Queue (`IMPORT_QUEUE` / dedicated export consumer) instead of blocking an HTTP Gunicorn thread to build a full ZIP in RAM; `GET /v1/sync/portability/exports/{job_id}` reports `QUEUED -> RUNNING -> READY/FAILED`.
    - Long-running STT transcription jobs similarly offload off synchronous request threads with bounded concurrency and idempotent completion.

#### 5. Write-Time Materialized `owner_paywall_excluded` + Normalized `registrable_domain`
- **Root Cause Eliminated**: `exclude_owner_paywall_domains()` injecting `8 × D` cross-3-table `ILIKE` / `~*` regex predicates across `discovery_catalog_item`, `discovery_source`, and `library_canonical_article` on every Discover SQL recall.
- **Target Architecture**:
  - Add persisted indexed columns `owner_paywall_excluded` (`BooleanField`, `default=False`) and `registrable_domain` (`CharField(max_length=255)`, normalized lowercase eTLD+1/host) on `CatalogItem` and `DiscoverySource` (via lock-safe Wave 4 expand migration).
  - Compute `owner_paywall_excluded` deterministically on write/upsert using the single authoritative policy projection (`discover_owner_paywall.json` / ADR-0301 runtime policy authority) across `source_domain`, `source.site_domain`, `source.feed_url`, `article.source_domain`, and `canonical_url`.
  - Whenever an owner-approved ADR-0301 paywall policy revision is applied, atomically recompute and update `owner_paywall_excluded` for affected rows (bounded chunked update keyed on `registrable_domain` + audit receipt).
  - Discover SQL recall collapses `8 × D` regex predicates into **1 indexed boolean predicate** (`owner_paywall_excluded = false`) backed by a partial composite index (`WHERE is_dead_link = false AND is_suppressed = false AND owner_paywall_excluded = false`), with a lightweight fallback guard if policy digest mismatches during rollout.
  - **ADR-0301 Invariant Preserved**: `owner_paywall_excluded` is strictly a derived materialization of the owner's sole paywall policy — never a shadow list, never mutating durable lifecycle flags (`is_active`, `is_withdrawn`), and fully reversible when a domain is removed under explicit owner approval.

---

### Part B — The 6 Big-Tech Mechanical Performance Governance Pillars

Rules in prose decay; performance stays permanent only when enforced mechanically in CI, structure, database plans, telemetry, and PR review.

#### Pillar 1 — CI Performance Budget Gate (Static AST Guard, `TEMP-PATCH` Expiry, 4 Architectural Fitness Functions & Monotonic Ratchet)
- **Strict Mitigation vs. Remediation Split & `TEMP-PATCH` Expiry Rule (`temp_patch_expired_or_malformed` — ZERO Baseline Exemption)**:
  - Emergency or temporary hot-path mitigations are strictly separated from root-cause remediation. Every temporary mitigation in `backend/apps/` or `infra/workers/` MUST be annotated in source code with exact syntax:
    - Python: `# TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)`
    - TypeScript / JS: `// TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)`
  - Every `TEMP-PATCH` MUST specify a valid ISO expiry date (`YYYY-MM-DD`) and a real linked root-cause remediation GitHub Issue (`#NNN`).
  - `scripts/perf-architecture-guard.py` enforces `temp_patch_expired_or_malformed` with **zero baseline exemption**: any malformed `TEMP-PATCH` or any `TEMP-PATCH` with `expires < today_utc` immediately fails CI (exit `1`) so no temporary patch can silently harden into permanent architecture.
- **4 CI-Enforced Architectural Fitness Functions (Red Lines)**:
  1. **FF-1 — Zero Synchronous External SaaS RPC on Read / Cache-Hit Paths**: Read-path and cache-hit routes MUST NOT execute synchronous external SaaS HTTP calls (e.g., RevenueCat V2 `api.revenuecat.com` / `fetchRevenueCat...` outside designated quota/membership/webhook modules). Enforced statically (`read_path_sync_saas_rpc`) and dynamically (`perf-budget-and-scale.test.mjs` asserting `revenueCatCalls === 0` on 100% cache hits).
  2. **FF-2 — Zero Synchronous Django Container Hops on Pure-Edge Asset Routes**: Pure-Edge media/avatar/publisher-asset routes (`/v1/media/image`, `/v1/authors/avatar/*`, `/v1/publishers/asset/*`) MUST NOT issue synchronous Django container hops. Enforced via `edge_asset_django_hop` (static + counting-mock test asserting `djangoHops === 0`).
  3. **FF-3 — Zero Cross-Network I/O Inside Postgres Transactions**: PostgreSQL `transaction.atomic()` blocks MUST NOT execute cross-network R2/S3/HTTP I/O (excluding nested `transaction.on_commit(...)` callbacks). Enforced statically by `io_inside_atomic_tx`.
  4. **FF-4 — Zero Dynamic Cross-Table Regex/ILIKE Read Filters & Zero Raw `boto3.client(...)` Outside Approved Singletons**: High-frequency read filters MUST NOT dynamically assemble per-row cross-table regex/ILIKE lists (requiring write-time materialization via `owner_paywall_excluded` + `registrable_domain`), and business modules MUST NOT construct raw `boto3.client(...)` outside approved singleton stores (`direct_boto3_client`), alongside `undeferred_content_json`, `loop_save_or_create`, and `worker_hardcoded_primary_container`.
- **Static AST & Structure Guard (`scripts/perf-architecture-guard.py`) + Strictly Monotonic Ratchet (`docs/governance/perf-guard-baseline.json`)**:
  - Parses `backend/apps/` with Python's `ast` module and inspects `infra/workers/`.
  - CI runs `python3 scripts/perf-architecture-guard.py --check --summary`. Any `(rule, file)` exceeding baseline exits `1`; `temp_patch_expired_or_malformed` has zero baseline exemption and always exits `1`. As Waves 1–4 land, baseline counts decrease monotonically toward `0` and may never increase.
- **Dynamic Runtime Budget Tests**:
  - Django (`backend/apps/core/tests/test_perf_budgets_and_explain.py`): `CaptureQueriesContext` / `assertNumQueries` asserting O(1) bounded SQL counts on `list_library_items`, `get_library_item`, `build_discover_feed`, `upsert_discover_catalog_batch`, `push_sync_mutations`, and `list_co_reader_threads`.
  - Worker (`infra/workers/__tests__/perf-budget-and-scale.test.mjs`): counting-mock R2/Django/RevenueCat harnesses asserting `0` R2 GETs on warm isolate cache, `0` Django hops on Edge asset routes, `0` RevenueCat calls and `0` quota charges on 100% R2 cache hits, and bounded subrequests per route.

#### Pillar 2 — 10× Scale-Shape Synthetic Tests
- Every hot path MUST carry a deterministic synthetic CI test exercising **10× current production shape**:
  - **Discover Cron Intake**: 1,000 active sources with sliding-window concurrency, incremental checkpointing, and subrequest budget `< 300` per invocation with clean `discover_cycle` continuation.
  - **Discover Read Path**: 5,000-item catalog snapshot verifying memoized `EditionIndex` CPU/heap reuse (zero redundant `new URL()` storms per request).
  - **Sync Mutations**: 100 mutations in `push_sync_mutations` staying under bounded SQL query count (`<= 25` queries, vs. 300–400 previously) and `0` DB writes on idle `pull_sync_deltas`.
  - **Bulk Library Operations**: 200 items in `bulk_update_library_items` executing via batched `QuerySet.update()` / `bulk_update()` (`<= 10` SQL queries, `0` R2 calls inside atomic tx).
  - **Library Search**: 500 saved articles + highlights + notes completing within bounded SQL/R2 budget without sequential AST parsing.

#### Pillar 3 — Paved Road Structural Primitives (`Structure > Lint > Rule`)
- Replace per-module ad-hoc conventions with 4 impossible-to-bypass structural primitives:
  1. **Unified R2 Client Singleton (`get_r2_client()`)** in `backend/apps/core/r2.py` (or `library/storage.py` shared singleton): thread-safe cached `boto3.client("s3")` with explicit `botocore.config.Config(connect_timeout=5, read_timeout=30, max_pool_connections=32)` reused by `ContentStore`, `AudioBinaryStore`, `DocumentBinaryStore`, and `ExportArchiveStore`.
  2. **Default-Deferred `CanonicalArticle` Manager**: `CanonicalArticle.objects` defers `content_json` by default; accessing legacy JSON requires explicit `objects_with_legacy_json` until the column is dropped.
  3. **Mandatory Edge `withCacheThenQuota()` Wrapper**: single canonical entry point for all metered Edge AI/translation/HN/TTS handlers guaranteeing Auth → Zone-C Ownership → R2 Cache → Quota/RC ordering.
  4. **Unified Edge Container Pool Router (`fetchDjangoContainer()`)**: routes stateless Django requests across `primary`, `replica-1`, and `replica-2` alongside the dedicated `author-sync` instance (`wrangler.jsonc` `max_instances: 4`, staging `max_instances: 1` pinned to `primary`), isolating leader-only internal routes through an explicit typed allowlist and failing over on container capacity responses.

#### Pillar 4 — Real Postgres 16 `EXPLAIN (ANALYZE, BUFFERS)` CI Gate & Production Slow-Query Cadence
- **CI Gate**: Inside `Backend CI`'s real PostgreSQL 16 service container, `test_perf_budgets_and_explain.py` runs `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` (gated on `connection.vendor == "postgresql"` so SQLite dev runs never false-fail) against representative seeded datasets to assert index scans (`Index Scan`, `Index Only Scan`, or `Bitmap Index Scan`) on hot `CatalogItem`, `LibraryItem`, `UserSignal`, `Highlight`, `Note`, and (post-Wave 3) FTS queries.
- **Production Cadence**: Weekly read-only PlanetScale Insights & `pg_stat_statements` Top-10 slow-query and buffer-hit review (never mutating production without an approved Change ID per `AGENTS.md §3`).

#### Pillar 5 — End-to-End Trace & SLO Budget Observability
- **Worker (`infra/workers/perf-telemetry.ts`)**: `RequestPerfTracker` records `r2_gets`, `r2_heads`, `r2_puts`, `django_hops`, `rc_calls`, `subrequests`, `cpu_ms`, and `wall_ms`; emits standard `Server-Timing` response headers and structured JSON `perf_slo_breach` warnings whenever a route exceeds its SLO budget (`discover_feed`, `media_proxy`, `translation_stream`, `tts_synthesize`).
- **Django (`backend/apps/core/perf_middleware.py`)**: lightweight WSGI/ASGI middleware counts `sql_queries`, `sql_ms`, and `wall_ms`, emits `Server-Timing`, and logs structured `perf_slo_breach` events without ever swallowing or crashing on view exceptions.

#### Pillar 6 — PR Capacity, Anti-Patch & Complexity Checklist
- `.github/pull_request_template.md` adds a binding **Capacity & Complexity Checklist** requiring authors and blind reviewers to verify:
  1. **Root-Cause Fix vs. Time-Boxed Mitigation**: explicitly declare whether the change eliminates the root cause or introduces a temporary mitigation annotated with `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` linked to a root-cause remediation GitHub Issue,
  2. **Whole-Family Audit**: confirm all sibling endpoints, stores, and call sites in the same family were audited in one pass (no whack-a-mole fixes),
  3. 10× scale cliff behavior,
  4. Maximum SQL / R2 / HTTP subrequest budget per request,
  5. Zero external I/O inside `transaction.atomic()`, and
  6. Cache-before-quota invariant (`withCacheThenQuota()`).

## Consequences

- **Positive**:
  - Eliminates the immediate 563+ source Discover cron subrequest cliff and 8-thread Django container saturation.
  - Replaces brittle hot-path patches with O(1) Edge/DO authority, event-driven entitlements, protocol-level R2 checksums, `< 10 ms` DB transactions, and single-predicate indexed Discover/Search SQL.
  - Locks every performance invariant into mechanical CI gates (`perf-architecture-guard.py`, ratchet baseline, 10× scale tests, real Postgres 16 `EXPLAIN`, and `Server-Timing` SLO alerts).
- **Trade-Offs & Operational Discipline**:
  - Wave 3 (`CHG-2026-12-22-PG-PERF-INDEXES-01`, `CHG-2026-12-22-PG-SEARCH-FTS-01`) and Wave 4 schema migrations (`owner_paywall_excluded`, `StoragePurgeOutbox`, `content_json` drop) require lock-safe `CREATE INDEX CONCURRENTLY` (`atomic = False`), explicit owner approval with named Change ID and rollback SQL (`AGENTS.md §3`), advisory-lock execution, and updating `APPLIED_MIGRATION_SOURCE` via protected merge (`AGENTS.md §7 D7`).
  - High-risk behavioral cutovers (Edge Revocation Fence, container pool fan-out, event-driven RC state machine, materialized paywall predicate) MUST deploy behind approved safe-default feature flags per [ADR-0564](ADR-0564-separate-deploy-from-high-risk-exposure.md).
- **Permanent CI / Test Guards**:
  - `python3 scripts/perf-architecture-guard.py --check` + `scripts/__tests__/test_perf_architecture_guard.py`
  - `backend/apps/core/tests/test_perf_budgets_and_explain.py` (SQL budgets + 10× scale + real Postgres 16 `EXPLAIN`)
  - `infra/workers/__tests__/perf-budget-and-scale.test.mjs` (counting-mock R2/Django/RC budgets + 10× scale + `perf-telemetry.ts`)
  - `bash scripts/adr-governance-check.sh` and `bash scripts/contract-check.sh`
