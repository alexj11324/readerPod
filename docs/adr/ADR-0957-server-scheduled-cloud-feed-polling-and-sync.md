# ADR-0957: Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Feeds

- **Status**: Proposed (Owner-approved architecture direction on 2026-12-22; Phase 0 SDD specification and ADR complete; phased backend, edge, and iOS implementation tracked separately)
- **Date**: 2026-12-22
- **Related Issue**: `#957`
- **Owners**: Edge Gateway & Workflows (`infra/workers/`, `infra/workflows/`), Backend Ingestion & Sync (`backend/apps/ingestion/`, `backend/apps/library/`, `backend/apps/sync/`), iOS Feeds & Core (`ios/Apps/ReaderPodApp/`, `ios/Packages/ReaderPodCore/`)
- **Specification**: [specs/011-cloud-scheduled-feeds-sync/spec.md](../../specs/011-cloud-scheduled-feeds-sync/spec.md)
- **Relates To**: [ADR 0004](0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR-0014](ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), [ADR-0033](ADR-0033-markdown-first-content-architecture.md), [ADR-0038](ADR-0038-feed-and-newsletter-ingestion-standardization.md), [ADR-0049](ADR-0049-feed-reader-reliability-image-pipeline-and-observability.md), [ADR-0296](ADR-0296-single-scheduled-discover-trigger.md), [ADR-0307](ADR-0307-signed-in-product-access.md), [ADR-0564](ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0930](ADR-0930-root-cause-perf-architecture-and-ci-gates.md)

## Context

ReaderPod currently splits RSS/Atom/JSON and `rsshub://` feed refreshing across two overlapping paths:

1. **Client-Triggered Upstream Fan-Out on iOS Pull-to-Refresh**:
   - Pulling to refresh in `InboxListView.swift` (line 926), `SubscriptionsView.swift` (`refreshFollowingFeeds()`, line 562), or `DiscoverWritersAndFeedDetailView.swift` (`FeedDetailView.loadLiveFeedPreview()`, line 1017) invokes `ReaderPodAppStore.refreshAllRSSFeeds()` / `refreshRSSFeed(id:)` → `RSSFeedFetcher` → `EdgeCanonicalFeedClient` → `POST /v1/feeds/fetch` (up to 6 concurrent upstream fetches under a 12-second client deadline).
   - Every pull-to-refresh from every signed-in iPhone wakes upstream publishers and `RssHubContainer` (`infra/workers/rsshub-container.ts`), hits 10–28s container cold starts, triggers spurious `"Couldn't Refresh Feed"` alerts when third-party origins or RSSHub routes stall, and risks duplicate feed items between client-side `ingestParsedFeed(...)` and cloud-ingested `LibraryItem` rows (`state="inbox"`).
2. **Under-Optimized Existing Server-Side Ingestion Pipeline**:
   - ReaderPod already has the core cloud polling primitives: `infra/wrangler.jsonc` runs a single `*/15 * * * *` Cron trigger (ADR-0296), `infra/workers/index.ts` enqueues `{ kind: "poll_due_feeds" }` onto `RSS_QUEUE` (`readerpod-rss-poll`), `infra/workflows/rss-ingestion.ts` (`RssIngestionWorkflow`) fetches `GET /v1/internal/feeds/due` and calls `POST /v1/internal/feeds/{feed_id}/poll`, and `backend/apps/ingestion/service.py` (`poll_feed_source`) already deduplicates `CanonicalArticle` rows (`visibility_zone="public"`) and fans out `LibraryItem(state="inbox", saved_via="rss")` per active subscriber.
   - However, the existing server pipeline has five architectural gaps that prevented retiring client-side polling:
     1. **Unbatched `RssHubContainer` Polling**: `RssIngestionWorkflow.run()` loops sequentially over `dueFeeds` one `step.do("poll-feed-...")` at a time without grouping `rsshub://` routes into a single `keepWarm: true` container batch window and without calling `stopRssHubContainer(this.env)` in `finally` (unlike `author_enrich` in `infra/workers/index.ts:7746–7759`), causing repeated cold starts and idle `sleepAfter = "60s"` billing tails.
     2. **Flat Non-Tiered Cadence (`poll_interval_minutes = 60`)**: `FeedSource` (`ingestion_feed_source`) polls every feed every 60 minutes regardless of whether it is a Free-only source or Pro/Trial-backed, and regardless of whether it is a zero-container-cost direct RSS feed or an `rsshub://` container route.
     3. **Cold `rsshub://` Subscribe Delay & Warm-Subscribe Re-Fetch Waste**: In `subscribe_user_to_feed()`, cold `rsshub://` feeds cannot be fetched directly by Django and wait up to 15 minutes for the next Cron tick, whereas subscribing to an already-warm `FeedSource` clears `etag`/`last_modified` and forces an unnecessary full upstream re-fetch instead of backfilling existing recent `CanonicalArticle` items.
     4. **Missing Server Sync & Health Contract**: `GET /v1/feeds/subscriptions` (`FeedSubscriptionSchema`) omits server polling health timestamps (`last_polled_at`, `next_poll_at`, `consecutive_failures`, `poll_cadence_tier`, `route_kind`), and `_ingest_parsed_entries()` does not emit `SyncChangeLog` entries for newly inserted `inbox` `LibraryItem` rows — preventing fast `/v1/sync/pull` delta convergence.
     5. **Hardcoded Primary Django Container in Workflow**: `RssIngestionWorkflow.fetchBackend()` hardcodes `getContainer(env.DJANGO_BACKEND, "primary")` instead of using `fetchDjangoWithCapacityFallback()` + `getDjangoContainerStub()` from `infra/workers/django-container.ts` (preserving `DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes"`).

Moving ReaderPod to the cloud-aggregator architecture proven by Folo, Feedly, and Readwise Reader resolves all user-facing timeout/duplicate defects while cutting `RssHubContainer` compute cost by ~90%.

## Decision

ReaderPod adopts a **Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Architecture** across four binding pillars, while preserving wire states (`inbox` for Feeds, `queue`, `archive`), Zone A/B/C tenant isolation, ADR-0014 zero background AI/translation/TTS pre-warming, ADR-0296 single Cron trigger, ADR-0307 fail-closed authentication, and ADR-0564 feature-flag rollout safety:

### 1. Server-Side Scheduled Polling (Single Cron + `RSS_QUEUE` + `RssIngestionWorkflow` + Batched `RssHubContainer`)
- **Zero Client-Triggered Routine Polling**: All subscribed feeds (direct RSS/Atom/JSON and `rsshub://` routes) are polled exclusively by ReaderPod's cloud scheduler (`*/15 * * * *` Cron → `RSS_QUEUE` `readerpod-rss-poll` → `RssIngestionWorkflow` → Django `/v1/internal/feeds/{feed_id}/poll`), never by iOS pull-to-refresh.
- **Global Per-Canonical-URL Deduplication**: `FeedSource.canonical_feed_url` (`ingestion_feed_source`) is globally unique across all subscribers. 10,000 users subscribed to `https://sspai.com/feed` or `rsshub://sspai/index` trigger **1** upstream poll per cadence window (`$0` marginal polling cost per subscriber).
- **Direct Official RSS Preference Over RSSHub**: Whenever a source exposes a verified direct official RSS/Atom/JSON feed URL (via `feed-directory.ts` `fallback_feed_url`, `<link rel="alternate">` discovery, or canonical feed resolution), subscribe and poll the direct official URL (`route_kind = "direct"`) rather than an `rsshub://` container route (`$0` container cost).
- **Single Warm-Window `RssHubContainer` Batching**: Within each `RssIngestionWorkflow` cycle, partition due feeds into:
  - **Direct HTTP(S) feeds**: polled via conditional `If-None-Match` / `If-Modified-Since` HTTP fetch (zero container wakeups; HTTP 304 short-circuits).
  - **`rsshub://` feeds**: batched together inside a single `keepWarm: true` `RssHubContainer` window with bounded concurrency (4–6 in-flight routes), staging raw XML to `feeds/rsshub-raw/v1/<sha256>.xml` AND refreshing the shared SWR cache `feeds/rsshub-cache/v1/<sha256>.json` (commit `52061f21`), followed unconditionally by `await stopRssHubContainer(this.env)` in a `finally` block so the container shuts down immediately at batch end instead of idling for `sleepAfter = "60s"`.
- **Single-Source Canonical Ingestion & Zero Background AI**: `poll_feed_source()` writes shared Zone A public `CanonicalArticle` records (`uniq_public_canonical_url_hash`), fans out Zone B per-subscriber `LibraryItem(state="inbox", saved_via="rss")` rows (`uniq_user_article_library_item`), emits `SyncChangeLog` entries (`entity_type="library_item"`, `operation="upsert"`) so `/v1/sync/pull` converges incrementally, and queues deduplicated `IMPORT_QUEUE` (`readerpod-import-jobs`) extraction jobs only for unextracted articles. Polling MUST NEVER trigger background translation, AI summaries, Folio calls, embeddings, TTS, or STT (ADR-0014, `AGENTS.md §1–§3`).
- **ADR-0930 Compatibility**: Route workflow backend calls through `fetchDjangoWithCapacityFallback()` + `getDjangoContainerStub()` (`infra/workers/django-container.ts`, selecting from `DJANGO_PRIMARY_CONTAINER_INSTANCE` / `DJANGO_INTERACTIVE_POOL` or a workflow-safe pool helper while preserving `DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes"`), keep every Django `transaction.atomic()` block `< 10 ms` with `0` external R2/HTTP calls, and enforce bounded batch continuation when `> MAX_DUE_FEEDS_PER_TICK` feeds are due.

### 2. Tiered Polling Cadence & Cost Control (Shared per Unique `FeedSource`)
- **Highest Active Subscriber Tier Governs Source Cadence**: Each unique `FeedSource` computes its polling interval from the highest active subscriber tier (`pro` / active `trial` vs. `free`) and route kind (`direct` vs. `rsshub`), configurable via Worker/Django runtime environment variables without code deploys:

| Source Tier & Route Class | Default Cadence | Env Config Key (Minutes) | Who Benefits |
| --- | --- | --- | --- |
| **Pro / Active Trial — Direct RSS/Atom/JSON** | **1 hour** (`60m`) | `FEED_POLL_PRO_DIRECT_MINUTES` (range `30–120`) | All subscribers of that source (Free included at `$0` extra cost) |
| **Pro / Active Trial — `rsshub://` Route** | **2 hours** (`120m`) | `FEED_POLL_PRO_RSSHUB_MINUTES` (range `60–240`) | All subscribers of that source (batched in single warm container window) |
| **Free-Only — Direct RSS/Atom/JSON** | **6 hours** (`360m`) | `FEED_POLL_FREE_DIRECT_MINUTES` (range `360–720`) | Free-only subscribers |
| **Free-Only — `rsshub://` Route** | **12 hours** (`720m`) | `FEED_POLL_FREE_RSSHUB_MINUTES` (range `360–720`) | Free-only subscribers (batched twice daily) |

- **Exponential Failure Backoff**: Consecutive upstream failures back off exponentially from the source's effective cadence up to `MAX_BACKOFF_MINUTES = 1440` (24h), marking subscriptions `error` at `ERROR_STATUS_FAILURE_THRESHOLD = 3` and auto-recovering to `active` on the next `200`/`304` poll.
- **Manual Refresh Policy**:
  - **Free users**: Pull-to-refresh in Feeds executes **pure cloud sync** (`GET /v1/library/items?state=inbox` / `GET /v1/sync/pull` + `GET /v1/feeds/subscriptions`, ~100 ms p95, `0` upstream fetches, `0` `RssHubContainer` wakeups, `0` upstream timeout alerts).
  - **Pro users (Phase 4, optional)**: May trigger a single-source manual refresh (`POST /v1/feeds/subscriptions/{subscription_id}/refresh`) strictly gated by a server-enforced **15-minute per-source cooldown** inside `UserQuotaLedgerDO` (returning `202 Accepted` when queued or `429 RATE_LIMITED` with `Retry-After` when within cooldown; fail-closed auth & active Pro check).
  - **First-Time Cold Subscribe Exception**: When ANY user subscribes to a brand-new `FeedSource` that has never been polled (`last_polled_at IS NULL`), perform **one bounded initial server-side fetch** (including Edge-mediated initial `rsshub://` warm fetch when needed) so entries appear immediately upon Follow. When subscribing to an **already-warm** `FeedSource`, backfill recent existing `CanonicalArticle` items into the new subscriber's `inbox` directly in Postgres with **0 upstream fetches** (eliminating the current `etag = ""` forced re-fetch).

### 3. iOS Client Simplification & Honest Cloud-Sync UX
- **Retire Client Routine Fan-Out**: Gate behind ADR-0564 feature flag `feeds_cloud_sync_only` (evaluated via PostHog on the verified account; default `false` during dark launch, ramped internal → 100%, then legacy path deleted after old TestFlight builds expire):
  - When `feeds_cloud_sync_only == true`, pull-to-refresh in `InboxListView`, `SubscriptionsView`, and followed `FeedDetailView` executes pure cloud sync (`syncFeedsFromCloud()` combining `GET /v1/feeds/subscriptions` + `GET /v1/library/items?state=inbox` / `GET /v1/sync/pull`) and **never** calls `refreshAllRSSFeeds()`, `refreshRSSFeed(id:)`, or `POST /v1/feeds/fetch`.
  - Keep `EdgeCanonicalFeedClient` (`POST /v1/feeds/fetch`) strictly for **Add Source preview** (`AddSourcesView`, unfollowed `FeedDetailView` preview) and **initial subscribe discovery**.
  - Surface honest server-authoritative `"Last synced"` timestamp and per-source health metadata (`last_polled_at`, `status`, `last_error_code`, `consecutive_failures`) from `GET /v1/feeds/subscriptions` instead of locally fabricated client failure counters.
  - Guarantee **zero duplicate feed items** between cold-subscribe initial display and subsequent cloud sync by reconciling on canonical `article_id` / normalized `canonical_url` / `url_hash` (locking via unit tests).

### 4. Backward Compatibility, Phased Rollout & Schema Governance
- **Older TestFlight Compatibility**: `POST /v1/feeds/fetch` remains live and SWR-cached (`#955`) while older TestFlight builds remain active; all new fields on `GET /v1/feeds/subscriptions` are additive/optional; wire states (`inbox`, `queue`, `archive`) remain unchanged.
- **Zero Production DB Mutations in This Spec PR**: Any future Postgres schema expansion (adding `route_kind`, `effective_tier`, and `direct_fallback_url` on `ingestion_feed_source`, the `ingestion_feed_source_article` warm-backfill join table, lock-safe concurrent indexes `idx_feed_source_due_tier_poll` and `idx_feed_source_article_recent`, and `accounts_user.trial_expires_at`) requires a separate implementation PR, explicit human owner approval, named Change ID (placeholder `CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`), lock-safe DDL (`atomic = False` for `CREATE INDEX CONCURRENTLY`), advisory-lock execution, rollback SQL, and `APPLIED_MIGRATION_SOURCE` update per `AGENTS.md §3 & §7 D7`.

## Cost & Capacity Impact

| Metric | Prior Client-Triggered Model (1,000 Active Users, 10 Feeds Each, 3 RSSHub) | Target Cloud-Scheduled Batched Model (1,000 → 10,000 Users, 150 Unique RSSHub Routes) |
| --- | --- | --- |
| **RSSHub Upstream Polls / Day** | ~3,000–9,000 client triggers/day (scales linearly `O(U × F)` with users) | `50 Pro × 12 + 100 Free × 2 = 800` deduplicated polls/day (`O(unique_feeds)`, flat at 10,000+ users) |
| **`RssHubContainer` Active Compute** | ~400 isolated wakeups × ~70s (10s cold start + 60s idle tail) ≈ **~28,000 s/day (~14,000 min/mo)** | 12 Pro batches (~25s) + 2 Free batches (~40s) + ~20 cold subscribes (~20s) ≈ **~780 s/day (~13 min/day, ~390 min/mo)** (**~90–95% reduction**) |
| **Direct RSS Container Cost** | `$0` (but saturates client & Edge on every pull) | `$0` (conditional `304 Not Modified` on ~70–85% of polls; `0` container wakeups) |
| **iOS Pull-to-Refresh Latency (p95)** | 2,000–12,000 ms (frequent 12s deadline aborts & `"Couldn't Refresh Feed"` alerts) | **< 150 ms** (1–2 cloud JSON reads, `0` upstream calls, `0` upstream timeouts) |
| **Background AI / Translation / TTS Cost** | `$0` | **`$0`** (strictly prohibited during feed polling per ADR-0014) |

## Consequences

- **Positive**:
  - Eliminates client-side pull-to-refresh timeouts, `"Couldn't Refresh Feed"` upstream alerts, and local-vs-cloud duplicate feed entries.
  - Cuts `RssHubContainer` billing by ~90–95% through global per-URL deduplication, direct-RSS preference, tiered cadences, and single-window `keepWarm` + `stopRssHubContainer()` batching.
  - Decouples polling cost from total subscriber count (`O(unique_feeds)` instead of `O(users × feeds)`).
  - Preserves exact backward compatibility with shipped/TestFlight iOS builds and existing `/v1/*` OpenAPI contracts.
- **Trade-Offs & Operational Discipline**:
  - Free users see up to 6h (direct RSS) or 12h (RSSHub) worst-case freshness on Free-only sources (unless a Pro user also subscribes to the same source, in which case freshness improves automatically to 1h/2h). UI copy MUST honestly state cloud sync timing (`"Last synced …"`) rather than claiming a live upstream scrape occurred.
  - Requires keeping `FeedSource.effective_tier` synchronized with active `UserProfile.pro_entitlement_active` / trial changes (on subscribe, unsubscribe, and entitlement webhook updates).
  - Phase 1–4 rollout MUST honor `ADR-0564` (`feeds_cloud_sync_only` flag) and `AGENTS.md §3 & §7 D7` (named Change ID + explicit owner approval before any production Postgres migration).
- **Permanent Verification & CI Guards**:
  - `bash scripts/adr-governance-check.sh` and `bash scripts/contract-check.sh`
  - Edge/Workflow Vitest suites (`infra/workers/__tests__/`) asserting single-window `keepWarm: true` + `stopRssHubContainer()` in `finally`, zero container wakeups on direct RSS, and `UserQuotaLedgerDO` 15m Pro manual-refresh cooldown
  - Django ingestion & sync tests (`backend/apps/ingestion/tests/test_rss_ingestion.py`, `backend/apps/sync/tests/test_sync_and_portability.py`) verifying tiered cadences, warm-subscribe backfill without upstream fetch, `SyncChangeLog` emission, Zone A/B/C isolation, and zero external I/O inside `transaction.atomic()` (`scripts/perf-architecture-guard.py`)
  - iOS `ReaderPodCore` TSan tests + app tests (`ios/Tests/FeedReaderReliabilityTests.swift`) verifying `0` calls to `POST /v1/feeds/fetch` on pull-to-refresh under `feeds_cloud_sync_only`, zero duplicate items, and independent Simulator visual/accessibility verification.
