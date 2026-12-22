# Implementation Plan: Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Feeds

**Feature Spec**: [spec.md](spec.md)
**Related Issue**: [#957](https://github.com/alexj11324/readerPod/issues/957)
**ADR**: [ADR-0957](../../docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md)
**Status**: Phase 0 Design Complete (Phased Implementation & Future Schema Change ID Ready for Sequenced Execution)

---

## 1. End-to-End Target Architecture

### 1.1 Cloud Scheduled Polling Plane (Zero Client Pull-to-Refresh Upstream Scraping)
```text
Cloudflare Cron ("*/15 * * * *", infra/wrangler.jsonc — ADR-0296 single schedule)
  │
  ▼  infra/workers/index.ts:scheduled()
RSS_QUEUE ("readerpod-rss-poll", idempotencyKey = "cron-rss-due-<YYYY-MM-DDTHH:MM>")
  │
  ▼  infra/workflows/rss-ingestion.ts:handleIngestionQueue() -> RSS_INGESTION_WORKFLOW
RssIngestionWorkflow.run()
  ├─ Step 1: resolve-due-feeds
  │    GET /v1/internal/feeds/due (via fetchDjangoWithCapacityFallback() + getDjangoContainerStub()
  │    in infra/workers/django-container.ts, preserving DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes")
  │    Returns prioritized batch (<= 100): Pro/Trial before Free, route_kind ("direct"|"rsshub"),
  │    etag, last_modified, has_more / next_cursor (enqueues bounded continuation if has_more=true)
  │
  ├─ Step 2: Partition dueFeeds -> directFeeds[] & rsshubFeeds[]
  │
  ├─ Step 3 (if rsshubFeeds.length > 0): batch-fetch-rsshub-feeds
  │    SINGLE warm RssHubContainer window (batchEnv = { ...this.env, RSSHUB_KEEP_WARM: true }, concurrency 4–6):
  │    try {
  │      For each rsshub:// feed:
  │        fetchRawRssHubRoute(parsedRoute, batchEnv, { keepWarm: true })
  │        -> R2 PUT feeds/rsshub-raw/v1/<sha256>.xml (Django container bridge)
  │        -> R2 PUT feeds/rsshub-cache/v1/<sha256>.json (shared SWR cache for Add Source preview)
  │    } finally {
  │      await stopRssHubContainer(this.env)  // Immediate VM shutdown — eliminates 60s idle tail!
  │    }
  │
  ├─ Step 4: Per-feed Django canonical ingestion (directFeeds + staged rsshubFeeds)
  │    POST /v1/internal/feeds/{feed_id}/poll  (backend/apps/ingestion/internal_api.py)
  │      └─ poll_feed_source() (backend/apps/ingestion/service.py):
  │           1. Fetch outside transaction.atomic():
  │                - direct: conditional GET (If-None-Match / If-Modified-Since) -> 304 fast path
  │                - rsshub: read staged R2 feeds/rsshub-raw/v1/<sha256>.xml
  │           2. Short atomic DB tx (< 10 ms, 0 external HTTP/R2 I/O):
  │                - Bulk upsert Zone A public CanonicalArticle (uniq_public_canonical_url_hash)
  │                - Record FeedSourceEntry / recent-article links (for zero-fetch warm backfill)
  │                - Bulk insert Zone B LibraryItem(state="inbox", saved_via="rss")
  │                  for all active subscribers (uniq_user_article_library_item)
  │                - Bulk insert SyncChangeLog(entity_type="library_item", operation="upsert",
  │                  origin_device_id="cloud-rss-poller") for /v1/sync/pull convergence
  │                - Recompute next_poll_at from shared effective_tier (Pro 1h/2h, Free 6h/12h)
  │                  or exponential backoff up to 24h on failure
  │                - ZERO background AI / translation / TTS / STT / embedding jobs!
  │
  └─ Step 5: Enqueue deduplicated extraction jobs for unextracted entries
       IMPORT_QUEUE ("readerpod-import-jobs", batches of <= 100)
```

### 1.2 Pure Cloud-Sync iOS Pull-to-Refresh Plane (`feeds_cloud_sync_only == true`)
```text
iOS / iPadOS Client (InboxListView / SubscriptionsView / Followed FeedDetailView)
  │  User pulls to refresh
  ▼
ReaderPodAppStore.syncFeedsFromCloud()
  ├─ Parallel 1: GET /v1/feeds/subscriptions
  │    -> Authoritative server health (status, last_error_code, last_polled_at,
  │       next_poll_at, consecutive_failures, poll_cadence_tier, route_kind)
  │    -> Updates existing + new subscriptions in GRDB (never fabricates client failures)
  │
  └─ Parallel 2: GET /v1/sync/pull?cursor=<seq>&device_id=<id>
                 (or GET /v1/library/items?state=inbox on cold cursor)
       -> Merges cloud inbox LibraryItems into store.items + GRDB
       -> Deduplicates strictly by (serverItemID, articleID, normalizedCanonicalURL)
       -> Updates honest "Last synced <relative time>" indicator
       -> Total latency: ~80–150 ms p95 | 0 POST /v1/feeds/fetch | 0 RssHubContainer wakeups

Add Source Preview & Cold Subscribe ONLY (NOT routine pull-to-refresh):
  - AddSourcesView / Unfollowed FeedDetailView -> POST /v1/feeds/resolve & POST /v1/feeds/fetch
    (prefers direct official RSS over rsshub://; hits 15m/24h R2 SWR cache first)
  - Follow action -> POST /v1/feeds/subscriptions
    - Warm FeedSource -> 0 upstream fetches; Postgres immediately backfills <= 20 recent public entries
    - Cold FeedSource -> 1 bounded server-side initial fetch (R2 SWR checked first for rsshub://)
```

---

## 2. Sequenced Implementation Phases

### Phase 0 — SDD Specification & ADR-0957 (This Docs-Only PR)
- Author `docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md` + register in `docs/adr/README.md`.
- Author `specs/011-cloud-scheduled-feeds-sync/{spec.md,plan.md,tasks.md}` + register `011-cloud-scheduled-feeds-sync` in `specs/ROADMAP.md`.
- **Zero** code changes, **zero** schema changes, **zero** live config mutations.

---

### Phase 1 — Backend & Edge Cloud-Scheduler Core (Zero Schema Migration First, Then Optional Expand Migration)

Phase 1A can ship immediately with **zero Postgres schema changes** (deriving `route_kind` from `is_rsshub_url(canonical_feed_url)` and computing `effective_tier` from `FeedSubscription` → `UserProfile.pro_entitlement_active`), while Phase 1B adds persisted indexing & warm-backfill storage under an explicit owner-approved Change ID.

#### Phase 1A — Code-Only Scheduler, Batching, Tiered Cadence & Additive APIs (No DB Migration)
1. **Tiered Cadence Engine (`backend/apps/ingestion/service.py`)**:
   - Add runtime-configurable cadence resolver reading Django settings / env vars with safe clamped defaults:
     - `FEED_POLL_PRO_DIRECT_MINUTES = 60` (bounds `30–120`)
     - `FEED_POLL_PRO_RSSHUB_MINUTES = 120` (bounds `60–240`)
     - `FEED_POLL_FREE_DIRECT_MINUTES = 360` (bounds `360–720`)
     - `FEED_POLL_FREE_RSSHUB_MINUTES = 720` (bounds `360–720`)
   - Add `resolve_feed_cadence(feed: FeedSource) -> tuple[Literal["pro", "free"], Literal["direct", "rsshub"], int]` inspecting active/error `FeedSubscription` rows for `user__pro_entitlement_active=True` (plus trial projection once materialized) and `is_rsshub_url(feed.canonical_feed_url)`.
   - Update `poll_feed_source()` to persist the computed `poll_interval_minutes` and `next_poll_at = current_time + timedelta(minutes=interval)` on every `200`/`304`, and apply exponential backoff capped at `MAX_BACKOFF_MINUTES = 1440` on failures.
   - Update `subscribe_user_to_feed()`, `unsubscribe_user_from_feed()`, and RevenueCat entitlement mutation hooks (`backend/apps/sync/service.py`) to call `reconcile_feed_cadences_for_user(user)` via `transaction.on_commit()` / inside the short atomic update so Pro upgrades immediately shorten `next_poll_at` when overdue and downgrades relax future intervals.
2. **SyncChangeLog Emission on Cloud RSS Ingest (`backend/apps/ingestion/service.py`)**:
   - In `_ingest_parsed_entries()`, after bulk-creating `LibraryItem(state="inbox", saved_via="rss")` rows, bulk-create corresponding `SyncChangeLog` records (`entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM`, `operation=SyncChangeLog.Operation.UPSERT`, `origin_device_id="cloud-rss-poller"`, deterministic UUID5 `mutation_id` from `(user_id, library_item_id, "rss_ingest")`, `ignore_conflicts=True`) inside the same short `< 10 ms` atomic block (`0` external I/O!).
3. **Additive Health Metadata on `GET /v1/feeds/subscriptions` (`backend/apps/ingestion/api.py`)**:
   - Extend `FeedSubscriptionSchema` with optional additive fields: `feed_source_id`, `site_url`, `route_kind`, `poll_cadence_tier`, `poll_interval_minutes`, `last_polled_at`, `next_poll_at`, `consecutive_failures`.
   - Extend `GET /v1/internal/feeds/due` (`backend/apps/ingestion/internal_api.py`) to prioritize Pro/Trial sources ahead of Free-only sources, exclude feeds with `0` active/error subscriptions, return `route_kind`, `effective_tier`, `has_more`, and `next_cursor` (bounded `MAX_DUE_FEEDS_PER_TICK = 100`).
4. **Batched `RssHubContainer` Window & Pool Routing (`infra/workflows/rss-ingestion.ts`)**:
   - Replace hardcoded `getContainer(env.DJANGO_BACKEND, "primary")` in `RssIngestionWorkflow.fetchBackend()` with `fetchDjangoWithCapacityFallback()` + `getDjangoContainerStub()` (using `DJANGO_PRIMARY_CONTAINER_INSTANCE` / `DJANGO_INTERACTIVE_POOL` or a workflow-safe pool helper in `infra/workers/django-container.ts`) while preserving `DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes"` (avoiding the private 12s interactive GET timeout in `infra/workers/index.ts`).
   - Partition `dueFeeds` into `directFeeds` and `rsshubFeeds`.
   - Execute `rsshubFeeds` in a single `step.do("batch-fetch-rsshub-feeds", ...)` using `const batchEnv = { ...this.env, RSSHUB_KEEP_WARM: true }` with bounded concurrency (`4` in-flight, configurable up to `6`), calling `fetchRawRssHubRoute(parsedRoute, batchEnv, { keepWarm: true })`, writing both `feeds/rsshub-raw/v1/<sha256>.xml` and refreshing `feeds/rsshub-cache/v1/<sha256>.json` via `parseCanonicalFeed`, wrapped in:
     ```ts
     try {
       // bounded concurrent fetchRawRssHubRoute(parsedRoute, batchEnv, { keepWarm: true })
     } finally {
       if (usedRssHubContainer) {
         await stopRssHubContainer(this.env).catch(() => {});
       }
     }
     ```
   - If `has_more === true`, enqueue one deterministic continuation `{ kind: "poll_due_feeds", triggeredAt, cursor: next_cursor, idempotencyKey: ... }` onto `RSS_QUEUE` (capped to avoid infinite loops).
5. **Cold-Subscribe Immediate Fetch & Direct-RSS Preference (`infra/workers/index.ts`, `infra/workers/feed-directory.ts`, `backend/apps/ingestion/service.py`)**:
   - Ensure `POST /v1/feeds/resolve` and `POST /v1/feeds/subscriptions` prefer verified direct official RSS/Atom/JSON URLs over `rsshub://` when both exist.
   - For cold `rsshub://` subscriptions hitting `POST /v1/feeds/subscriptions`, Edge intercepts/assists cold source onboarding: checks R2 SWR cache `feeds/rsshub-cache/v1/<sha256>.json` first (`< 50 ms`, `0` container wakeups); on cache miss runs one bounded `fetchRawRssHubRoute` (8s interactive budget) to stage `feeds/rsshub-raw/v1/<sha256>.xml` before forwarding to Django (or enqueues immediate `{ kind: "poll_feed", feedId, feedUrl }` onto `RSS_QUEUE` if the 8s budget elapses).

#### Phase 1B — Lock-Safe Postgres Schema Expansion (Separate Owner-Approved Change ID Required)
> **Governance Gate (`AGENTS.md §3 & §7 D7`)**: Zero production Postgres mutations execute without explicit written owner approval naming the exact Change ID, advisory-lock serialized execution, post-apply `pg_index.indisvalid = true` verification, and `APPLIED_MIGRATION_SOURCE` update in `.github/workflows/backend-ci.yml`.

**Change ID Placeholder**: `CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`
*(Depends on `ingestion/0001_initial.py` and coordinates cleanly with Spec `010` Wave 3 `ingestion/0002_feed_subscription_perf_index.py`.)*

**Exact Lock-Safe Forward DDL (Metadata-Only Expand + `CREATE INDEX CONCURRENTLY`)**:
```sql
-- 1. Metadata-only constant-default column additions on ingestion_feed_source (PostgreSQL 11+, zero table rewrite)
ALTER TABLE ingestion_feed_source
  ADD COLUMN IF NOT EXISTS route_kind VARCHAR(16) NOT NULL DEFAULT 'direct',
  ADD COLUMN IF NOT EXISTS effective_tier VARCHAR(16) NOT NULL DEFAULT 'free',
  ADD COLUMN IF NOT EXISTS direct_fallback_url TEXT NOT NULL DEFAULT '';

-- 2. Join table linking FeedSource -> recent Zone A public CanonicalArticle rows for zero-fetch warm backfill
CREATE TABLE IF NOT EXISTS ingestion_feed_source_article (
  id BIGSERIAL PRIMARY KEY,
  feed_id UUID NOT NULL REFERENCES ingestion_feed_source(id) ON DELETE CASCADE,
  article_id UUID NOT NULL REFERENCES library_canonical_article(id) ON DELETE CASCADE,
  published_at TIMESTAMPTZ NULL,
  discovered_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uniq_feed_source_article UNIQUE (feed_id, article_id)
);

-- 3. Lock-safe concurrent indexes (Django migration atomic = False, invalid-index cleanup guard)
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_feed_source_due_tier_poll
  ON ingestion_feed_source (effective_tier, next_poll_at ASC, created_at ASC);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_feed_source_article_recent
  ON ingestion_feed_source_article (feed_id, published_at DESC NULLS LAST, discovered_at DESC);

-- 4. Optional trial expiry projection on accounts_user so Django resolves active trial without DO hops
ALTER TABLE accounts_user
  ADD COLUMN IF NOT EXISTS trial_expires_at TIMESTAMPTZ NULL;
```

**Exact Rollback SQL (`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`)**:
```sql
DROP INDEX CONCURRENTLY IF EXISTS idx_feed_source_due_tier_poll;
DROP INDEX CONCURRENTLY IF EXISTS idx_feed_source_article_recent;
-- Only after application code stops reading/writing these objects:
DROP TABLE IF EXISTS ingestion_feed_source_article;
ALTER TABLE ingestion_feed_source
  DROP COLUMN IF EXISTS route_kind,
  DROP COLUMN IF EXISTS effective_tier,
  DROP COLUMN IF EXISTS direct_fallback_url;
ALTER TABLE accounts_user
  DROP COLUMN IF EXISTS trial_expires_at;
```

Once Phase 1B lands, `subscribe_user_to_feed()` for any **warm** `FeedSource` (`last_polled_at IS NOT NULL`) stops clearing `etag`/`last_modified` and instead executes a single bulk insert of the latest `<= 20` Zone A public rows from `ingestion_feed_source_article` into the new subscriber's `LibraryItem(state="inbox", saved_via="rss")` + `SyncChangeLog` (`0` upstream fetches!).

---

### Phase 2 — iOS Pure Cloud-Sync Cutover (`feeds_cloud_sync_only` Flag)
1. **`ReaderPodCore` DTO & API Updates**:
   - Extend `FeedSubscriptionDTO` (`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`) with optional backward-compatible decoding for `feed_source_id`, `site_url`, `route_kind`, `poll_cadence_tier`, `poll_interval_minutes`, `last_polled_at`, `next_poll_at`, `consecutive_failures`.
   - Extend `FeedSubscriptionItem` and GRDB persistence schema (with tested forward migration per `AGENTS.md §7 D3`) to store server `lastPolledAt`, `nextPollAt`, `pollCadenceTier`, and `routeKind`.
   - Add pure Swift deduplication helper in `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/SourceAddAndInboxDeduplication.swift` reconciling local cold-subscribe entries with cloud `LibraryItemDTO` rows by `(serverID, articleID, normalizedCanonicalURL)` with zero duplicates.
2. **Feature Flag & `ReaderPodAppStore.syncFeedsFromCloud()`**:
   - Wire `feeds_cloud_sync_only` via existing PostHog feature-flag evaluation on the verified account (ADR-0564; safe default `false` until Phase 3 rollout).
   - Update `ReaderPodAppStore+SubscriptionSync.swift` (`mergeCloudFeedSubscriptions`) so authoritative server `status`, `lastErrorCode`, `lastPolledAt`, `nextPollAt`, and `consecutiveFailures` update existing local `FeedSubscriptionItem` rows cleanly (removing client-fabricated failure increments when `feeds_cloud_sync_only == true`).
   - Add `ReaderPodAppStore.syncFeedsFromCloud()` running `hydrateCloudFeedSubscriptions(force: true)` and cloud inbox sync (`GET /v1/sync/pull` / `GET /v1/library/items?state=inbox`) concurrently with fail-closed `LiveServicesManager.hasProductAdmission(lease)` guards and offline no-op safety.
   - Record `lastFeedsCloudSyncedAt: Date?` on successful sync.
3. **View Wiring (`InboxListView.swift`, `SubscriptionsView.swift`, `DiscoverWritersAndFeedDetailView.swift`)**:
   - **`InboxListView.swift`**: When `feeds_cloud_sync_only == true`, `.refreshable` calls `store.syncFeedsFromCloud()` instead of `store.refreshAllRSSFeeds()` (preserving independent Gmail/Forwarding sync when configured). Never show spurious client 12s timeout `"Couldn't Refresh Feed"` alerts.
   - **`SubscriptionsView.swift`**: When `feeds_cloud_sync_only == true`, `refreshFollowingFeeds()` calls `store.syncFeedsFromCloud()` instead of `store.refreshAllRSSFeeds()`, displays honest `"Last synced …"` status and per-source server health badge (`status == .error` with server `lastErrorCode`).
   - **`DiscoverWritersAndFeedDetailView.swift` (`FeedDetailView`)**: Distinguish **followed** vs. **unfollowed** states cleanly:
     - *Unfollowed preview / Add Sources*: continues using `EdgeCanonicalFeedClient.shared.fetchCanonicalFeed(...)` (`POST /v1/feeds/fetch`) for live preview & discovery.
     - *Already followed (`feeds_cloud_sync_only == true`)*: `.refreshable` runs `store.syncFeedsFromCloud()` and renders cloud-synced items + server `lastPolledAt` / health without hitting `POST /v1/feeds/fetch`.
   - Update `ios/Apps/ReaderPodApp/Resources/Localizable.xcstrings` across all supported locales (`en`, `zh-Hans`, etc.) for `"Last synced …"` and cloud-sync status copy.
   - Register any new PostHog telemetry properties/events in `shared/telemetry-registry.json` (`feed_refresh_completed` with `sync_mode: "cloud_sync" | "legacy_client_fetch"`).

---

### Phase 3 — ADR-0564 Phased Exposure, Verification & Legacy Retirement
1. **Dark Launch (`feeds_cloud_sync_only = false`)**: Deploy Phase 1A + Phase 1B (post-Change ID) + Phase 2 iOS build. Verify cloud `RssIngestionWorkflow` batched cycles in production/staging logs & PostHog metrics:
   - Confirm `RssHubContainer` stops immediately at batch end (`stopRssHubContainer` returned `true`).
   - Confirm `GET /v1/feeds/subscriptions` returns accurate `last_polled_at` & tiered `poll_interval_minutes`.
   - Confirm older TestFlight builds remain 100% functional via SWR-cached `POST /v1/feeds/fetch`.
2. **Internal Dogfooding (`feeds_cloud_sync_only = true` for internal accounts)**:
   - Measure pull-to-refresh p95 latency (`< 150 ms`), verify `0` `POST /v1/feeds/fetch` calls on pull-to-refresh, `0` duplicate feed items, and verify cold + warm subscribe UX on real iPhone/iPad hardware.
3. **100% Rollout**: Enable `feeds_cloud_sync_only = true` for all accounts via PostHog (instant rollback by toggling flag back to `false` without any deploy or App Store release!).
4. **Legacy Cleanup (Follow-Up PR After Old Builds Sunset)**:
   - Delete `ReaderPodAppStore.refreshAllRSSFeeds()`, retire routine client `refreshRSSFeed(id:)`, and retire the `feeds_cloud_sync_only` rollout flag per ADR-0564. Keep `POST /v1/feeds/fetch` + `EdgeCanonicalFeedClient` strictly scoped to Add Source preview & initial subscribe discovery.

---

### Phase 4 (Optional) — Pro Single-Source Manual Refresh With 15m Cooldown
- Gated behind ADR-0564 flag `pro_manual_feed_refresh_enabled` (default `false`).
- Add SQLite cooldown table `source_refresh_cooldown (feed_source_id TEXT PRIMARY KEY, last_triggered_at_ms INTEGER NOT NULL, triggered_by_user_id TEXT NOT NULL)` in `UserQuotaLedgerDO` (or global feed-scoped DO key `feed-refresh-gate:<feed_source_id>` so multiple Pro subscribers share the 15-minute cooldown per unique source!).
- Expose `POST /v1/feeds/subscriptions/{subscription_id}/refresh`:
  - Fail-closed Clerk JWT + active Pro entitlement check (`402 TIER_REQUIRED` for Free) + ownership verification (`404` if not owned).
  - Check 15-minute cooldown (`900s`, env-configurable `PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS`). Fail closed (`503`) if DO unavailable; return `429 RATE_LIMITED` + `Retry-After` if within cooldown.
  - On pass, enqueue single-feed `{ kind: "poll_feed", feedId, feedUrl }` onto `RSS_QUEUE` and return `202 Accepted` with `{ status: "queued", next_allowed_at }`.
- Surface an optional `"Refresh from source"` button inside followed `FeedDetailView` for Pro accounts when `pro_manual_feed_refresh_enabled == true`, showing disabled countdown state during cooldown.

---

## 3. Cost & Capacity Analysis

### 3.1 `RssHubContainer` Compute Budget (Cloudflare Containers Default `lite` Tier)
- **Container Configuration (`infra/wrangler.jsonc:48–53`)**: `RssHubContainer` omits `instance_type` (defaulting to Cloudflare Containers' `lite` tier, `max_instances: 2`), whereas only `DjangoBackendContainer` specifies `"instance_type": "basic"`.
- **Assumptions**: 1,000–10,000 active users; 150 unique subscribed `rsshub://` routes (50 Pro-backed polled every 2h = 12 cycles/day; 100 Free-only polled every 12h = 2 cycles/day); ~20 cold-subscribe `rsshub://` fetches/day; ~10s container cold start; ~1.5s/route at concurrency 4–6; `sleepAfter = "60s"` idle tail eliminated by `stopRssHubContainer()` in `finally`.
- **Calculation**:
  - Pro-backed batches: `12 cycles/day × (10s cold start + ceil(50 / 5) × 1.5s fetch) = 12 × 25s = 300 s/day`
  - Free-only batches: `2 cycles/day × (10s cold start + ceil(100 / 5) × 1.5s fetch) = 2 × 40s = 80 s/day`
  - Cold subscribes (post R2 SWR miss): `~20/day × 20s = ~400 s/day`
  - **Total Target**: `~780 container-seconds/day` = **`~13 min/day` (~390 min/month)**, completely flat from 1,000 to 10,000+ subscribers!
  - **Prior Client-Triggered Baseline**: `~400 isolated wakeups/day × (10s cold start + 60s idle tail) = ~28,000 s/day` (**~14,000 min/month**), scaling linearly with user pull-to-refresh volume.
  - **Savings**: **~97% reduction in scheduled/refresh container compute (~90–95% inclusive of cold subscribes)**.

### 3.2 Direct RSS/Atom/JSON Feeds & Subrequest Capacity
- Direct RSS feeds incur **$0 container compute** (`0` `RssHubContainer` wakeups) and short-circuit on HTTP `304 Not Modified` (~70–85% of polls).
- At 1,000 unique direct feeds (250 Pro at 1h, 750 Free at 6h), average polls/hour = `250 + 125 = 375/h` = **~94 feeds per 15-minute tick**, fitting within a single `MAX_DUE_FEEDS_PER_TICK = 100` batch (with `has_more` continuation cleanly scaling to 10,000+ unique feeds without hitting Cloudflare Workers' 1,000-subrequest limit).

### 3.3 Database & R2 Write Budget
- `poll_feed_source()` uses bulk `CanonicalArticle.objects.bulk_create(..., ignore_conflicts=True)`, bulk `LibraryItem.objects.bulk_create(..., ignore_conflicts=True)`, and bulk `SyncChangeLog.objects.bulk_create(..., ignore_conflicts=True)` in `batch_size = 200` chunks (`< 10 ms` per atomic block, `0` external I/O inside `transaction.atomic()`).
- R2 writes occur only when upstream returns `200 OK` (never on `304`) and only for `rsshub://` staged XML + SWR cache (~800 small JSON/XML puts/day = negligible `$0.004/month`).

---

## 4. Verification Plan & Rollback Playbook

### Verification Matrix by Domain (`AGENTS.md §7`)
- **Governance (Phase 0 & Every PR)**:
  - `bash scripts/adr-governance-check.sh`
  - Spec Kit integrity & hygiene checks (`.github/workflows/sdd-governance-check.yml`)
  - `bash scripts/contract-check.sh`
  - `python3 scripts/telemetry-governance-guard.py` (when telemetry events/properties change)
- **Edge & Workflow (Phase 1A & Phase 4)**:
  - Vitest suite under `infra/workers/__tests__/` covering: single warm-window `RssHubContainer` batching (`keepWarm: true` + `stopRssHubContainer()` called once in `finally` even on partial errors), zero container wakeups on direct RSS, dual R2 staging (`feeds/rsshub-raw/v1/*` + `feeds/rsshub-cache/v1/*`), `has_more` continuation, cold `rsshub://` subscribe assistance, and Phase 4 DO 15m cooldown fail-closed tests.
- **Django & Postgres 16 (Phase 1A & Phase 1B)**:
  - `backend/apps/ingestion/tests/test_rss_ingestion.py` + `backend/apps/sync/tests/test_sync_and_portability.py`: tiered cadence calculation (`pro`/`trial` vs `free`, `direct` vs `rsshub`), entitlement promotion/demotion, zero orphan polling, warm-subscribe zero-fetch backfill with strict Zone A/B/C isolation, `SyncChangeLog` delta convergence, and `scripts/perf-architecture-guard.py --check`.
  - Postgres 16 `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` asserting index scans on `idx_feed_source_due_tier_poll` and `idx_feed_source_article_recent` after Phase 1B.
- **iOS & Visual Design (Phase 2 & Phase 3)**:
  - `python3 scripts/reader-test-impact.py --base origin/main`
  - `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`
  - `ios/Tests/FeedReaderReliabilityTests.swift` verifying `0` `POST /v1/feeds/fetch` calls during pull-to-refresh under `feeds_cloud_sync_only`, zero duplicate feed items across cold-subscribe + cloud-sync, offline safety, and GRDB forward migration.
  - `ios-architecture-guard.sh` + live Simulator visual & accessibility audit (iPhone + iPad, Light/Dark, Default/AX3, `en` + `zh-Hans`) by an independent blind reviewer (`AGENTS.md §4 & §7 D2/D8`).

### Rollback Playbook
1. **iOS Client Exposure Regression**: Flip PostHog feature flag `feeds_cloud_sync_only` from `true` → `false`. Clients immediately revert to legacy SWR-cached refresh behavior without any App Store release or backend redeploy (ADR-0564).
2. **Pro Manual Refresh Regression (Phase 4)**: Flip `pro_manual_feed_refresh_enabled` → `false` (endpoint fails closed with `404`/`503`, `0` container wakeups).
3. **Worker / Django Code Regression**: Roll back the paired Cloudflare Worker version AND Django container image together via the authorized protected release path (verifying both versions per ADR-0564).
4. **Database Schema Rollback (Phase 1B)**: Execute the exact `DROP INDEX CONCURRENTLY` / `DROP TABLE` / `DROP COLUMN` rollback SQL for `CHG-2026-XX-XX-PG-FEED-SCHEDULER-01` only after application code stops referencing the expanded columns, and update `APPLIED_MIGRATION_SOURCE` via protected merge.
