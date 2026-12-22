# Feature Specification: Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Feeds

**Feature ID**: `011-cloud-scheduled-feeds-sync`
**Related Issue**: [#957](https://github.com/alexj11324/readerPod/issues/957)
**ADR**: [ADR-0957](../../docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md)
**Priority**: P0 (Feeds Reliability, Zero Client Upstream Scraping & ~90% Container Cost Reduction)
**Status**: Phase 0 Design Complete (Owner-Approved Architecture Direction; Phased Implementation & Future Schema Change ID Tracked Separately)
**Depends On**: [ADR 0004](../../docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR-0014](../../docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), [ADR-0033](../../docs/adr/ADR-0033-markdown-first-content-architecture.md), [ADR-0038](../../docs/adr/ADR-0038-feed-and-newsletter-ingestion-standardization.md), [ADR-0049](../../docs/adr/ADR-0049-feed-reader-reliability-image-pipeline-and-observability.md), [ADR-0296](../../docs/adr/ADR-0296-single-scheduled-discover-trigger.md), [ADR-0307](../../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0930](../../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md)
**Constitution & Governance**: Inherits [Constitution](../../.specify/memory/constitution.md) and [Architecture Governance](../../docs/architecture/governance.md).

---

## 1. Problem Statement & Observed Failure Modes

ReaderPod currently refreshes subscribed feeds from two competing planes:
1. **iOS Client Pull-to-Refresh Fan-Out**: Pulling to refresh in `InboxListView.swift`, `SubscriptionsView.swift` (`refreshFollowingFeeds()`), or followed `DiscoverWritersAndFeedDetailView.swift` (`FeedDetailView.loadLiveFeedPreview()`) calls `ReaderPodAppStore.refreshAllRSSFeeds()` / `refreshRSSFeed(id:)` → `RSSFeedFetcher` → `EdgeCanonicalFeedClient` → `POST /v1/feeds/fetch` (up to 6 concurrent upstream fetches under a 12-second client deadline).
2. **Unbatched, Flat-Cadence Server Polling**: `infra/wrangler.jsonc` already triggers `*/15 * * * *` → `RSS_QUEUE` (`readerpod-rss-poll`) → `RssIngestionWorkflow` (`infra/workflows/rss-ingestion.ts`) → Django `/v1/internal/feeds/due` & `/v1/internal/feeds/{feed_id}/poll` (`backend/apps/ingestion/`), but polls every `FeedSource` at a flat 60-minute interval, runs `rsshub://` routes individually without batching in a warm `RssHubContainer` window or calling `stopRssHubContainer(env)` in `finally`, leaves cold `rsshub://` subscriptions empty until the next 15-minute cron tick, clears `etag`/`last_modified` on warm joins, omits server health timestamps from `GET /v1/feeds/subscriptions`, and does not emit `SyncChangeLog` deltas when cloud polling creates new `LibraryItem(state="inbox")` rows.

### Observed User & Operational Pain Points

| Defect | Root Cause in Current Codebase | Observable Impact |
| --- | --- | --- |
| **Slow & Flaky Feeds Pull-to-Refresh** | `ReaderPodAppStore.refreshAllRSSFeeds()` fans out live upstream/RSSHub scrapes via `POST /v1/feeds/fetch` under a 12s deadline. | 2–12s spinners and spurious `"Couldn't Refresh Feed"` alerts whenever an upstream publisher or RSSHub container cold-starts. |
| **Unbounded `RssHubContainer` Billing** | Every user pull-to-refresh can wake `RssHubContainer` (`sleepAfter = "60s"`), and `RssIngestionWorkflow` polls `rsshub://` routes unbatched without `stopRssHubContainer()`. | Container compute scales with user refresh count instead of unique feed count (~90% wasted idle & cold-start seconds). |
| **Duplicate Feed Entries** | Client `ingestParsedFeed(...)` creates local feed items while server `poll_feed_source()` independently creates `LibraryItem(state="inbox")` synced via `refreshFromCloud()`. | Duplicate cards in Feeds when local and cloud URL/ID normalization diverges. |
| **Cold `rsshub://` Subscribe Lag** | `subscribe_user_to_feed()` (`backend/apps/ingestion/service.py:916`) cannot reach Worker-bound `RssHubContainer`, leaving `last_polled_at = None` until the next `*/15` Cron. | Newly followed RSSHub sources show empty Feeds for up to 15 minutes unless client manually scrapes. |
| **Warm Subscribe Re-Fetch Waste** | `subscribe_user_to_feed()` (`service.py:964–971`) wipes `etag`/`last_modified` and sets `next_poll_at = now` whenever a second user subscribes to an already-polled feed. | Redundant upstream scrapes on popular sources even when recent `CanonicalArticle` items are already stored in Postgres. |
| **Missing Server Health Visibility** | `FeedSubscriptionSchema` (`backend/apps/ingestion/api.py:22–28`) lacks `last_polled_at`, `next_poll_at`, `consecutive_failures`, `poll_cadence_tier`, and `route_kind`. | iOS fabricates local client failure counters instead of displaying authoritative server sync health. |

### Binding Goals
1. **Cloud-Aggregator Polling Model (Folo / Feedly / Readwise Reader)**: 100% of routine subscribed feed polling executes on ReaderPod's cloud scheduler (`Cron` → `RSS_QUEUE` → `RssIngestionWorkflow` → Django `/v1/internal/feeds/{feed_id}/poll`), never from iPhone pull-to-refresh.
2. **Global Deduplication & ~90% Container Cost Reduction**: Poll once per unique `FeedSource.canonical_feed_url`, prefer verified direct official RSS/Atom/JSON URLs over `rsshub://`, apply tiered shared polling cadences (Pro/Trial 1h–2h vs. Free-only 6h–12h), and batch due `rsshub://` routes into a single `keepWarm: true` `RssHubContainer` window closed by `stopRssHubContainer(env)` in `finally`.
3. **Instant Pure Cloud-Sync iOS Feeds**: Pull-to-refresh in `InboxListView`, `SubscriptionsView`, and followed `FeedDetailView` runs pure cloud sync (`< 150 ms` p95, `0` upstream fetches, `0` container wakeups, `0` upstream error alerts, `0` duplicate items) and displays honest server `"Last synced"` and per-source health metadata.
4. **Zero Regressions & Safe Phased Cutover**: Preserve wire states `inbox` (Feeds), `queue`, `archive`, Zone A/B/C tenant isolation, ADR-0014 zero background AI/translation/TTS, older TestFlight compatibility via ADR-0564 feature flag `feeds_cloud_sync_only`, and `AGENTS.md §3` schema approval gates.

---

## 2. Scope, User Stories & Explicit Non-Goals

### User Stories
- **US-1 (Fast, Error-Free Pull-to-Refresh for All Users)**: As a signed-in Free or Pro ReaderPod user pulling to refresh in **Feeds**, **Following**, or a followed **Feed Detail** screen, I receive newly cloud-polled articles and server sync health in ~100–150 ms with zero upstream scraping timeouts, zero spurious `"Couldn't Refresh Feed"` alerts, and zero duplicate items.
- **US-2 (Immediate Entries on First-Time Follow)**: As any user subscribing to a brand-new feed URL or `rsshub://` route (cold source), I immediately see initial entries upon Follow via one bounded initial server-side fetch; when following an already-popular source (warm source), I immediately receive recent already-ingested entries from Postgres with zero upstream fetch.
- **US-3 (Tiered Freshness & Cost-Efficient Cloud Polling)**: As ReaderPod's operator, every unique feed URL is polled once globally on a tiered cadence determined by its highest active subscriber tier (Pro/Trial: 1h direct / 2h RSSHub; Free-only: 6h direct / 12h RSSHub), with due RSSHub routes batched in a single warm `RssHubContainer` window torn down immediately in `finally`.
- **US-4 (Honest Server Sync Health Metadata)**: As a reader inspecting my followed sources in **Following** or **Feed Detail**, I see honest server-authoritative `"Last synced"` time and per-source health status (`active`, `paused`, `error`, friendly error reason) instead of stale client-side failure counters.
- **US-5 (Optional Phase 4 — Pro Manual Single-Source Refresh)**: As an active Pro subscriber viewing a single followed feed, I may explicitly trigger a single-source manual refresh subject to a strict server-enforced 15-minute per-source cooldown in `UserQuotaLedgerDO`, never bypassing global deduplication or container cost bounds.

### Explicit Non-Goals
- Running any background AI summary, translation, Folio analysis, embedding, TTS, or STT during scheduled feed polling (prohibited by ADR-0014 and `AGENTS.md §1–§3`).
- Modifying Gmail OAuth newsletter sync (`newsletters_gmail_connection`) or Cloudflare Email Routing forwarding (`newsletters_alias`) pipelines beyond ensuring they remain cleanly decoupled from RSS pull-to-refresh.
- Adding a second Cloudflare Cron trigger (prohibited by ADR-0296 — reuse the existing single `*/15 * * * *` trigger in `infra/wrangler.jsonc`).
- Removing `POST /v1/feeds/fetch` immediately (it MUST remain available for Add Source live preview, initial subscribe discovery, and older TestFlight builds during the transition window).
- Executing any production PlanetScale PostgreSQL migration, Cloudflare binding mutation, or live feature-flag flip during this Phase 0 specification PR (`AGENTS.md §3 & §7 D7`).
- Bypassing paywalls, sharing user credentials across tenants, or leaking Zone B/C private library items into Zone A public metadata (`AGENTS.md §1`).

---

## 3. Functional Requirements

### A. Server-Side Cloud Scheduler & Batched `RssHubContainer` Execution
- **FR-001 (Single Cron Trigger Reuse & Resumable Due-Feed Fan-Out)**:
  - Reuse the single `*/15 * * * *` Cron trigger in `infra/wrangler.jsonc` (`infra/workers/index.ts:scheduled()`) which enqueues `{ kind: "poll_due_feeds", triggeredAt, idempotencyKey: "cron-rss-due-${bucket}" }` to `RSS_QUEUE` (`readerpod-rss-poll`), triggering `RssIngestionWorkflow` (`infra/workflows/rss-ingestion.ts`).
  - `GET /v1/internal/feeds/due` (`backend/apps/ingestion/internal_api.py`) MUST return due `FeedSource` rows prioritized by `(effective_tier_priority, next_poll_at, created_at)` along with `route_kind` (`"direct"` | `"rsshub"`), `effective_tier` (`"pro"` | `"free"`), `etag`, `last_modified`, and `has_more: bool` / `next_cursor` so batches exceeding `MAX_DUE_FEEDS_PER_TICK` (`100`) continue cleanly in bounded follow-up workflow chunks without exceeding Cloudflare Worker/Workflow subrequest or duration limits.
  - All `RssIngestionWorkflow` backend requests MUST use `fetchDjangoWithCapacityFallback()` + `getDjangoContainerStub()` (and `DJANGO_PRIMARY_CONTAINER_INSTANCE` / `DJANGO_INTERACTIVE_POOL` or a workflow-safe pool helper in `infra/workers/django-container.ts`) rather than hardcoded `getContainer(env.DJANGO_BACKEND, "primary")` while preserving `DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes"` (ADR-0930 Pillar 3).
- **FR-002 (Global Per-Canonical-URL Deduplication & Direct Official RSS Preference)**:
  - `FeedSource.canonical_feed_url` (`ingestion_feed_source`) remains the single global deduplication key across all subscribers.
  - During feed discovery (`POST /v1/feeds/resolve` in `infra/workers/feed-directory.ts`, `AddSourcesView.swift`, and `POST /v1/feeds/subscriptions`), whenever a source has a verified direct official RSS/Atom/JSON URL (e.g., `fallback_feed_url` in directory catalog or valid `<link rel="alternate">` feed), ReaderPod MUST prefer and subscribe the direct HTTP(S) feed URL over an `rsshub://` route.
  - `FeedSource` records whose `canonical_feed_url` starts with `https://` or `http://` (`route_kind = "direct"`) MUST execute with **0 `RssHubContainer` wakeups**.
- **FR-003 (Single Warm-Window `RssHubContainer` Batching & Guaranteed Teardown)**:
  - Inside `RssIngestionWorkflow.run()`, partition `dueFeeds` into `directFeeds` and `rsshubFeeds`.
  - Execute `rsshubFeeds` together in a dedicated batched step (`batch-fetch-rsshub-feeds`) with `RSSHUB_KEEP_WARM: true` (`keepWarm: true`) and bounded concurrency (`maxConcurrency = 4`, configurable up to `6`), staging each fetched XML payload into R2 at `feeds/rsshub-raw/v1/<sha256>.xml` (`buildRssHubRawCacheKey`) AND updating the shared SWR preview cache at `feeds/rsshub-cache/v1/<sha256>.json` (`buildRssHubFeedCacheKey`, commit `52061f21`) so Add Source previews reuse the same fetch.
  - The batch step MUST wrap execution in `try { ... } finally { await stopRssHubContainer(this.env).catch(() => {}); }` whenever `RSSHUB_CONTAINER` was used (matching the `author_enrich` pattern in `infra/workers/index.ts:7746–7759`), eliminating the 60-second idle tail on every scheduled cycle.
  - Direct feeds MUST be polled with conditional `If-None-Match` (`etag`) and `If-Modified-Since` (`last_modified`) headers; HTTP `304 Not Modified` updates `last_polled_at` and `next_poll_at` without parsing or creating items.
- **FR-004 (Single-Source Canonical Ingestion, `SyncChangeLog` Emission & Zero Background AI)**:
  - `poll_feed_source()` (`backend/apps/ingestion/service.py`) MUST ingest parsed entries into Zone A public `CanonicalArticle` (`uniq_public_canonical_url_hash`) and Zone B per-subscriber `LibraryItem(state="inbox", saved_via="rss")` (`uniq_user_article_library_item`) with strict Zone A/B/C isolation.
  - Whenever `_ingest_parsed_entries()` inserts new `LibraryItem` rows for active subscribers, it MUST emit corresponding `SyncChangeLog` (`sync_change_log`) records (`entity_type="library_item"`, `operation="upsert"`, `origin_device_id="cloud-rss-poller"`, deterministic `mutation_id`) in bulk so `GET /v1/sync/pull` delivers newly polled Feeds items incrementally without full list reloads.
  - Every `transaction.atomic()` block in `backend/apps/ingestion/service.py` MUST perform **0 external HTTP or R2 calls** and execute in `< 10 ms` (ADR-0930 FF-3).
  - Scheduled polling MUST NEVER invoke translation, AI summary, Folio, embedding, TTS, or STT providers (ADR-0014).

### B. Tiered Polling Cadence, Cold/Warm Subscribe & Manual Refresh Policy
- **FR-005 (Shared Tiered Cadence Computed From Highest Active Subscriber Tier)**:
  - Each `FeedSource` resolves its `effective_tier` from its active/error `FeedSubscription` rows:
    - `"pro"` if **at least 1** active subscriber has an active Pro subscription (`UserProfile.pro_entitlement_active == True`) or active server-authoritative trial (`UserProfile` trial window active).
    - `"free"` if all active subscribers are Free accounts.
  - Polling intervals MUST resolve from runtime configuration (no code change required to tune):
    - `pro` + `direct`: default **60 min** (`FEED_POLL_PRO_DIRECT_MINUTES`, bounds `30–120`)
    - `pro` + `rsshub`: default **120 min** (`FEED_POLL_PRO_RSSHUB_MINUTES`, bounds `60–240`)
    - `free` + `direct`: default **360 min** (`FEED_POLL_FREE_DIRECT_MINUTES`, bounds `360–720`)
    - `free` + `rsshub`: default **720 min** (`FEED_POLL_FREE_RSSHUB_MINUTES`, bounds `360–720`)
  - When a Free user subscribes to a Pro-backed source, they inherit the 1h/2h freshness automatically at `$0` incremental polling cost.
  - When a user subscribes, unsubscribes, or transitions entitlement tier via RevenueCat webhook (`/v1/sync/billing/webhooks/revenuecat`) or `/v1/sync/entitlements/sync`, recompute affected `FeedSource.effective_tier` / `poll_interval_minutes` and adjust `next_poll_at` cleanly (upgrading from Free→Pro pulls `next_poll_at` forward if overdue under the shorter interval; downgrading Pro→Free relaxes future polls without discarding cached items).
  - Unsubscribed `FeedSource` rows (`0` active/error `FeedSubscription` rows) MUST NOT be returned by `GET /v1/internal/feeds/due` (`0` polling cost for abandoned feeds).
- **FR-006 (First-Time Cold Subscribe Exception & Warm Subscribe Zero-Fetch Backfill)**:
  - **Cold source** (`FeedSource` newly created OR `last_polled_at IS NULL`): `POST /v1/feeds/subscriptions` MUST execute **one bounded initial server-side fetch** so the subscriber immediately sees entries upon Follow:
    - Direct HTTP(S) feeds: fetched directly once (outside `transaction.atomic()`), validated, persisted, and ingested into the subscriber's `inbox`.
    - `rsshub://` feeds: when Edge receives `POST /v1/feeds/subscriptions` for a cold `rsshub://` URL (or when Django signals `initial_poll_needed: true`), Edge performs one bounded `fetchRawRssHubRoute` (checking the 15m/24h R2 SWR cache first so popular routes hit R2 in `< 50 ms` with `0` container wakeups!), stages `feeds/rsshub-raw/v1/<sha256>.xml`, and invokes `POST /v1/internal/feeds/{feed_id}/poll` (or enqueues immediate single-feed `poll_feed` onto `RSS_QUEUE` if the bounded synchronous window exceeds 8 seconds, returning `initial_sync_status: "pending"` so the UI stays responsive).
  - **Warm source** (`FeedSource` already exists AND `last_polled_at IS NOT NULL`): `POST /v1/feeds/subscriptions` MUST **NOT** clear `etag`/`last_modified` or force an upstream re-fetch. Instead, it immediately backfills up to `20` most recent already-ingested `CanonicalArticle` items associated with that `FeedSource` into the new subscriber's `LibraryItem(state="inbox", saved_via="rss")` + `SyncChangeLog` in a single short DB transaction (`0` upstream fetches!).
- **FR-007 (Manual Refresh Policy & Optional Phase 4 Pro Per-Source Cooldown)**:
  - **Free accounts**: Have zero client-triggered upstream refresh endpoint. Pull-to-refresh runs pure cloud sync only.
  - **Pro accounts (Phase 4 — optional, behind ADR-0564 flag `pro_manual_feed_refresh_enabled`)**: Expose `POST /v1/feeds/subscriptions/{subscription_id}/refresh` (authenticated, fail-closed ADR-0307):
    - Verify caller owns `subscription_id` (404 if not owned — never leak existence across users) and holds active Pro tier (402 `TIER_REQUIRED` if Free).
    - Enforce a strict server-side per-source cooldown (default **15 minutes**, configurable via `PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS = 900`) in `UserQuotaLedgerDO` keyed on `feed_refresh:<feed_source_id>` (shared per unique `FeedSource` so multiple Pro users cannot hammer the same origin!).
    - If within cooldown, return `429 RATE_LIMITED` with exact `Retry-After` seconds and `next_allowed_at` (zero upstream fetch, zero container wakeup).
    - If eligible, enqueue a single-source `{ kind: "poll_feed", feedId, feedUrl }` message onto `RSS_QUEUE` (or perform a bounded SWR-backed Edge refresh) and return `202 Accepted` with `{ status: "queued", next_allowed_at }`.

### C. API Contracts & iOS Pure Cloud-Sync Simplification
- **FR-008 (Additive Server Health & Sync Metadata on `GET /v1/feeds/subscriptions`)**:
  - Extend `FeedSubscriptionSchema` (`backend/apps/ingestion/api.py`) and `FeedSubscriptionDTO` (`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`) with **backward-compatible optional fields** (preserving existing `id`, `feed_url`, `title`, `status`, `last_error_code`):
    - `feed_source_id: UUID | None = None`
    - `site_url: str | None = None`
    - `route_kind: Literal["direct", "rsshub"] | None = None`
    - `poll_cadence_tier: Literal["free", "pro"] | None = None`
    - `poll_interval_minutes: int | None = None`
    - `last_polled_at: datetime | None = None`
    - `next_poll_at: datetime | None = None`
    - `consecutive_failures: int = 0`
  - Existing iOS 1.0.x / TestFlight clients MUST continue decoding `GET /v1/feeds/subscriptions` cleanly without breaking.
- **FR-009 (iOS Pure Cloud-Sync Pull-to-Refresh & Legacy Fan-Out Retirement)**:
  - Introduce feature flag `feeds_cloud_sync_only` (ADR-0564, evaluated server-side via PostHog on the verified account with local cached fallback, default `false` during dark launch).
  - Add `ReaderPodAppStore.syncFeedsFromCloud()` executing in parallel:
    1. `hydrateCloudFeedSubscriptions(force: true)` (`GET /v1/feeds/subscriptions`, updating authoritative server `status`, `lastErrorCode`, `lastPolledAt`, `nextPollAt`, `consecutiveFailures` on existing matched subscriptions rather than skipping updates).
    2. Cloud inbox sync (`GET /v1/sync/pull` delta cursor when initialized, falling back to `GET /v1/library/items?state=inbox` pagination), merging into `items` + GRDB strictly deduplicated by `(serverItemID, articleID, normalizedCanonicalURL)` so **0 duplicate feed items** can ever appear.
  - When `feeds_cloud_sync_only == true`:
    - `InboxListView.swift` pull-to-refresh calls `store.syncFeedsFromCloud()` (alongside existing independent Gmail/Forwarding sync when connected) and **NEVER** calls `store.refreshAllRSSFeeds()`.
    - `SubscriptionsView.swift` (`refreshFollowingFeeds()`) calls `store.syncFeedsFromCloud()` and **NEVER** calls `store.refreshAllRSSFeeds()`.
    - `DiscoverWritersAndFeedDetailView.swift` (`FeedDetailView`) for an **already-followed** subscription runs `store.syncFeedsFromCloud()` on `.refreshable` and renders cloud-synced items + server health metadata, NEVER triggering `EdgeCanonicalFeedClient.shared.fetchCanonicalFeed(...)` on pull-to-refresh.
    - Keep `EdgeCanonicalFeedClient` (`POST /v1/feeds/fetch`) strictly for **unfollowed Add Source preview** (`AddSourcesView`, unfollowed `FeedDetailView`) and **initial subscribe discovery**.
  - Display honest localized `"Last synced …"` / per-source health copy (all required locales in `Localizable.xcstrings`), never fabricating client 12s timeout errors as feed failures.
  - Once `feeds_cloud_sync_only` reaches 100% and prior TestFlight builds sunset, remove `ReaderPodAppStore.refreshAllRSSFeeds()` and routine `refreshRSSFeed(id:)` client scraping paths completely.

---

## 4. Non-Functional Requirements & SLO Budgets

| Requirement | Surface / Path | Max Upstream / Container Calls | Max SQL / DB Tx Hold | Target p95 Latency |
| --- | --- | --- | --- | --- |
| **NFR-001** | iOS Pull-to-Refresh (Feeds / Following / Followed Feed Detail, `feeds_cloud_sync_only=true`) | `0` upstream fetches, `0` `RssHubContainer` wakeups | `<= 5` SQL queries, `< 10 ms` tx | `< 150 ms` |
| **NFR-002** | Scheduled `RssIngestionWorkflow` Direct RSS Batch (100 due direct feeds) | `<= 1` conditional HTTP fetch per unique due feed (`0` container wakeups) | Bulk upsert/fan-out, `< 10 ms` per tx, `0` HTTP/R2 inside tx | `< 45 s` / 100-feed slice |
| **NFR-003** | Scheduled `RssIngestionWorkflow` `rsshub://` Batch (50 due RSSHub routes) | **1** single warm `RssHubContainer` session + guaranteed `stopRssHubContainer()` in `finally` | Bulk upsert/fan-out, `< 10 ms` per tx | `< 35 s` / 50-route batch |
| **NFR-004** | Warm-Source `POST /v1/feeds/subscriptions` | `0` upstream fetches, `0` `RssHubContainer` wakeups | `<= 6` SQL queries (backfill <= 20 recent items), `< 10 ms` tx | `< 120 ms` |
| **NFR-005** | Cold-Source `POST /v1/feeds/subscriptions` | `<= 1` bounded initial fetch (R2 SWR cache checked first for `rsshub://`) | `0` external HTTP/R2 inside `transaction.atomic()` | `< 2.5 s` direct / `< 8 s` bounded RSSHub |
| **NFR-006** | `RssHubContainer` Monthly Compute Budget (1,000–10,000 Users, 150 Unique RSSHub Routes) | `<= 450` container-minutes/month (**>= 90% reduction** vs. unbatched client wakeups) | N/A | N/A |
| **NFR-007** | Zero Background AI Cost on Feed Polling | `0` LLM / Translation / TTS / STT / Firecrawl calls | N/A | `$0.00` |

---

## 5. Critical Failure Paths & Fail-Closed Invariants

1. **`RssHubContainer` Partial Failure or Crash Mid-Batch**: If individual `rsshub://` routes time out or return 5xx inside the batched window, each failing route records its error (`_apply_poll_failure` with exponential backoff up to 24h) without aborting healthy sibling routes, AND the `finally` block MUST STILL execute `stopRssHubContainer(this.env)` so the container never leaks idle compute.
2. **Upstream Publisher Outage / 429 / Malformed XML / SSRF Redirect**: `default_feed_fetcher` and `feed-fetch.ts` validate every initial and redirect URL against SSRF (`validate_feed_fetch_url` / `isSafePublicHttpUrl`), strip unsafe `<!DOCTYPE`/`<!ENTITY>` XML declarations, honor `429` backoff up to 24h, and surface honest server `last_error_code` via `GET /v1/feeds/subscriptions` — never crashing iOS pull-to-refresh.
3. **Offline iOS Device Pull-to-Refresh**: When offline (`isOfflineMode == true`), `syncFeedsFromCloud()` exits cleanly without mutating any subscription's `status` or `consecutiveFailures`, keeping cached GRDB articles readable offline (`AGENTS.md §1`).
4. **Account Sign-Out / Account Switch Mid-Sync**: `syncFeedsFromCloud()` MUST verify `LiveServicesManager.hasProductAdmission(lease)` and matching `currentUserID` before committing hydrated subscriptions or `inbox` items to memory/GRDB (fail-closed Zone B/C tenant isolation, ADR-0307).
5. **Cross-Tenant Warm Backfill Isolation**: Warm-subscribe backfill MUST ONLY read Zone A public `CanonicalArticle` records (`visibility_zone = "public"`, `owner_user__isnull = True`) linked to the shared `FeedSource` — NEVER copying another user's private Zone C articles, highlights, notes, or read state.
6. **Zero Duplicate Items Across Transition Window**: While `feeds_cloud_sync_only` rolls out (or if a user updates from a legacy TestFlight build that previously ran `ingestParsedFeed`), iOS cloud merge MUST deduplicate existing local RSS items against incoming cloud `LibraryItemDTO` rows by canonical URL normalization (`url_hash` / lowercase stripped tracking params) and adopt the authoritative server `LibraryItem.id` cleanly.
7. **Pro Manual Refresh Abuse / DO Unavailability (Phase 4)**: If `UserQuotaLedgerDO` is unreachable when checking the 15-minute cooldown, `POST /v1/feeds/subscriptions/{id}/refresh` MUST fail closed (`503 SERVICE_UNAVAILABLE`) rather than bypassing cooldown and waking `RssHubContainer`.
8. **No Production Schema Mutation Without Owner Change ID**: Any Postgres schema addition (`route_kind`, `effective_tier`, `FeedSource` article-link table/index, or scheduling composite index) is blocked from production apply until explicit written owner approval names the exact Change ID (`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`) with rollback SQL and advisory-lock execution (`AGENTS.md §3 & §7 D7`).

---

## 6. Measurable Acceptance Criteria

- **AC-01 (Governance & Spec Integrity)**: `bash scripts/adr-governance-check.sh`, Spec Kit directory/hygiene checks (`.github/workflows/sdd-governance-check.yml`), and `bash scripts/contract-check.sh` exit `0` with zero violations and zero unresolved clarification markers.
- **AC-02 (Single-Window `RssHubContainer` Batching)**: Edge/Workflow automated tests prove that a cycle with `N` due `rsshub://` feeds and `M` due direct feeds issues `0` container calls for direct feeds, executes all `N` RSSHub routes under `keepWarm: true`, updates both `feeds/rsshub-raw/v1/*` and `feeds/rsshub-cache/v1/*`, and calls `stopRssHubContainer()` exactly once in `finally` — including when partial route errors occur.
- **AC-03 (Tiered Shared Cadence & Zero Orphan Polling)**: Django automated tests (`backend/apps/ingestion/tests/test_rss_ingestion.py`) verify Pro/Trial (`1h` direct / `2h` RSSHub) vs. Free-only (`6h` direct / `12h` RSSHub) cadences, automatic tier promotion/demotion on subscribe/unsubscribe/entitlement change, `0` due-feed scheduling for unsubscribed sources, and `0` external HTTP/R2 calls inside `transaction.atomic()` (`scripts/perf-architecture-guard.py --check` exit `0`).
- **AC-04 (Cold Subscribe Immediate Populate & Warm Subscribe Zero-Fetch Backfill)**: Automated backend + edge tests verify cold `direct` and cold `rsshub://` subscribes populate entries on Follow, while subscribing a second user to a warm `FeedSource` backfills recent Zone A public entries with `0` upstream HTTP calls and `0` cross-tenant Zone B/C leakage.
- **AC-05 (Delta Sync Convergence)**: Automated sync tests (`backend/apps/sync/tests/test_sync_and_portability.py`) prove cloud RSS ingestion emits `SyncChangeLog` upserts so `GET /v1/sync/pull` delivers newly polled `inbox` items incrementally, while `GET /v1/library/items?state=inbox` and `GET /v1/feeds/subscriptions` return exact additive health metadata without breaking legacy DTO decoding.
- **AC-06 (iOS Pure Cloud-Sync Pull-to-Refresh & Zero Duplicates)**: `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` and `ios/Tests/FeedReaderReliabilityTests.swift` prove that with `feeds_cloud_sync_only == true`, pull-to-refresh on `InboxListView`, `SubscriptionsView`, and followed `FeedDetailView` makes **`0` calls to `POST /v1/feeds/fetch`**, converges server health metadata, produces **`0` duplicate feed items** across cold-subscribe + cloud-sync merges, and preserves `EdgeCanonicalFeedClient` solely for Add Source preview/discovery.
- **AC-07 (Visual, Localization & Telemetry Verification)**: Independent Simulator screenshots (iPhone + iPad, Light/Dark, Default/AX3, `en` + `zh-Hans`) verify honest `"Last synced"` and per-source health UI with zero layout/copy defects; PostHog telemetry events (`feed_refresh_completed`, `library_duplicate_detected`, plus any new cloud-sync events registered in `shared/telemetry-registry.json`) pass `scripts/telemetry-governance-guard.py`.
- **AC-08 (Optional Phase 4 Pro Manual Refresh Cooldown)**: Automated Edge + Django tests verify Free users receive `402 TIER_REQUIRED`, non-owners receive `404`, eligible Pro users receive `202 Accepted`, repeat attempts within 15 minutes receive `429 RATE_LIMITED` with `Retry-After` (`0` upstream/container calls), and DO unavailability fails closed (`503`).
