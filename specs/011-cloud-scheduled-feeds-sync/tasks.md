# Tasks: Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Feeds

**Feature Spec**: [spec.md](spec.md) · **Plan**: [plan.md](plan.md) · **ADR**: [ADR-0957](../../docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md) · **Issue**: [#957](https://github.com/alexj11324/readerPod/issues/957)

---

## Phase 0 — SDD Specification & ADR-0957 (This Docs-Only PR)
- [x] T001 Audit existing Edge (`infra/wrangler.jsonc`, `infra/workers/index.ts`, `infra/workers/feed-fetch.ts`, `infra/workers/rsshub-container.ts`, `infra/workflows/rss-ingestion.ts`, `infra/workers/user-quota-do.ts`), Django (`backend/apps/ingestion/`, `backend/apps/library/`, `backend/apps/sync/`, `backend/apps/accounts/`), and iOS (`ReaderPodAppStore.swift`, `ReaderPodAppStore+SubscriptionSync.swift`, `InboxListView.swift`, `SubscriptionsView.swift`, `DiscoverWritersAndFeedDetailView.swift`, `EdgeCanonicalFeedClient.swift`) feed polling and sync paths against `origin/main`.
- [x] T002 Author issue-bound [ADR-0957](../../docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md) (`#957`) covering server-scheduled cloud polling, tiered shared cadences, single-window `RssHubContainer` batching, pure cloud-sync iOS pull-to-refresh, cost/capacity math, and ADR-0564 phased rollout; register in `docs/adr/README.md`.
- [x] T003 Author `specs/011-cloud-scheduled-feeds-sync/{spec.md,plan.md,tasks.md}` with exact codebase paths, additive API contracts, lock-safe Change ID placeholder (`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`) + rollback SQL, and update `specs/ROADMAP.md`.
- [x] T004 Verify `bash scripts/adr-governance-check.sh`, Spec Kit directory/hygiene checks, and regression history guards pass cleanly with zero violations (AC-01).

---

## Phase 1A — Server-Side Tiered Scheduler, Batched `RssHubContainer` & Additive APIs (Zero DB Migration)
- [ ] T005 Implement runtime-configurable tiered cadence resolver (`FEED_POLL_PRO_DIRECT_MINUTES=60`, `FEED_POLL_PRO_RSSHUB_MINUTES=120`, `FEED_POLL_FREE_DIRECT_MINUTES=360`, `FEED_POLL_FREE_RSSHUB_MINUTES=720`) in `backend/apps/ingestion/service.py` and hook cadence reconciliation on subscribe, unsubscribe, and RevenueCat entitlement updates in `backend/apps/sync/service.py` (FR-005, AC-03).
- [ ] T006 Emit bulk `SyncChangeLog` upserts (`entity_type="library_item"`, `operation="upsert"`, `origin_device_id="cloud-rss-poller"`) inside `_ingest_parsed_entries()` with `< 10 ms` atomic transaction discipline and zero external I/O inside `transaction.atomic()` (FR-004, NFR-002, AC-05).
- [ ] T007 Extend `GET /v1/feeds/subscriptions` (`backend/apps/ingestion/api.py`) with backward-compatible optional server health/sync fields (`feed_source_id`, `site_url`, `route_kind`, `poll_cadence_tier`, `poll_interval_minutes`, `last_polled_at`, `next_poll_at`, `consecutive_failures`) and prioritize `GET /v1/internal/feeds/due` (`backend/apps/ingestion/internal_api.py`) with `route_kind`, `effective_tier`, and `has_more`/`next_cursor` pagination (FR-001, FR-008, AC-05).
- [ ] T008 Upgrade `RssIngestionWorkflow` (`infra/workflows/rss-ingestion.ts`): route backend calls via `fetchDjangoWithCapacityFallback()` + `getDjangoContainerStub()` (`infra/workers/django-container.ts`, preserving `DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes"`), partition `directFeeds` vs. `rsshubFeeds`, execute `rsshubFeeds` in one warm `RssHubContainer` window (`batchEnv = { ...this.env, RSSHUB_KEEP_WARM: true }`, `fetchRawRssHubRoute(parsedRoute, batchEnv, { keepWarm: true })`, bounded concurrency 4–6) refreshing both `feeds/rsshub-raw/v1/*` and `feeds/rsshub-cache/v1/*`, unconditionally call `stopRssHubContainer(this.env)` in `finally`, and enqueue bounded `has_more` continuations (FR-001, FR-002, FR-003, NFR-003, AC-02).
- [ ] T009 Enforce direct official RSS preference over `rsshub://` in `POST /v1/feeds/resolve` (`infra/workers/feed-directory.ts`) and implement Edge-assisted bounded initial fetch for cold `rsshub://` subscriptions on `POST /v1/feeds/subscriptions` (checking R2 SWR cache first, falling back to bounded 8s container fetch or immediate `poll_feed` queue dispatch) (FR-002, FR-006, NFR-005, AC-04).
- [ ] T010 Add full Vitest + Django automated tests verifying single-window container batching & `finally` teardown, tiered cadence promotion/demotion, zero orphan polling, zero background AI calls, `SyncChangeLog` delta pull, `scripts/perf-architecture-guard.py --check`, and `scripts/contract-check.sh` (AC-02, AC-03, AC-05).

---

## Phase 1B — Lock-Safe Postgres Schema Expansion & Zero-Fetch Warm Backfill (Owner-Approved Change ID)
- [ ] T011 Author lock-safe expand + `atomic = False` concurrent index migrations for **`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`** (`ingestion_feed_source` `route_kind`/`effective_tier`/`direct_fallback_url`, `ingestion_feed_source_article` table, `idx_feed_source_due_tier_poll`, `idx_feed_source_article_recent`, and `accounts_user.trial_expires_at`) with invalid-index cleanup and exact rollback SQL (FR-005, FR-006).
- [ ] T012 Implement warm-subscribe zero-fetch backfill in `subscribe_user_to_feed()` (`backend/apps/ingestion/service.py`) inserting up to `20` recent Zone A public `CanonicalArticle` items from `ingestion_feed_source_article` into the new subscriber's `LibraryItem(state="inbox")` + `SyncChangeLog` without clearing `etag`/`last_modified` or making upstream HTTP calls, plus Postgres 16 `EXPLAIN (ANALYZE, BUFFERS)` index-scan tests (FR-006, NFR-004, AC-04).
- [ ] T013 Obtain explicit written owner approval naming **`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`**, apply once under Postgres advisory lock on PlanetScale, verify `indisvalid = true AND indisready = true` on all new indexes, and update `APPLIED_MIGRATION_SOURCE` in `.github/workflows/backend-ci.yml` via protected merge (`AGENTS.md §3 & §7 D7`).

---

## Phase 2 — iOS Pure Cloud-Sync Pull-to-Refresh (`feeds_cloud_sync_only` Flag)
- [ ] T014 Extend `FeedSubscriptionDTO` (`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`), `FeedSubscriptionItem`, and GRDB schema (with forward migration tests per D3) to decode and persist optional server sync health fields (`lastPolledAt`, `nextPollAt`, `pollCadenceTier`, `routeKind`, `consecutiveFailures`) (FR-008, AC-06).
- [ ] T015 Add deterministic local-vs-cloud inbox deduplication helper in `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/SourceAddAndInboxDeduplication.swift`, wire ADR-0564 feature flag `feeds_cloud_sync_only` (PostHog verified-account evaluation, default `false`), update `ReaderPodAppStore+SubscriptionSync.swift` to apply authoritative server health fields, and implement `ReaderPodAppStore.syncFeedsFromCloud()` with fail-closed session and offline guards (FR-009, NFR-001, AC-06).
- [ ] T016 Wire `InboxListView.swift`, `SubscriptionsView.swift`, and followed `DiscoverWritersAndFeedDetailView.swift` (`FeedDetailView`) so pull-to-refresh runs `store.syncFeedsFromCloud()` when `feeds_cloud_sync_only == true` (`0` calls to `refreshAllRSSFeeds()` / `POST /v1/feeds/fetch`), keeping `EdgeCanonicalFeedClient` strictly for Add Source preview and initial subscribe discovery; display honest localized `"Last synced …"` and per-source health metadata across all required locales in `Localizable.xcstrings` and register telemetry metadata in `shared/telemetry-registry.json` (FR-009, AC-06, AC-07).
- [ ] T017 Run `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`, `ios/Tests/FeedReaderReliabilityTests.swift`, `scripts/ios-architecture-guard.sh`, `python3 scripts/telemetry-governance-guard.py`, and independent blind Simulator visual & accessibility audit (iPhone + iPad, Light/Dark, Default/AX3, `en` + `zh-Hans`) (AC-06, AC-07).

---

## Phase 3 — Phased Rollout, Live Verification & Legacy Client Scraping Retirement
- [ ] T018 Dark-launch backend + iOS with `feeds_cloud_sync_only = false`; confirm scheduled `RssIngestionWorkflow` batched cycles stop `RssHubContainer` cleanly and older TestFlight builds remain unaffected (`ADR-0564`).
- [ ] T019 Enable `feeds_cloud_sync_only = true` for internal accounts, verify `< 150 ms` p95 pull-to-refresh, `0` client `POST /v1/feeds/fetch` refresh calls, `0` duplicate items, and cold/warm subscribe behavior on tethered physical iOS devices (`ios-device-smoke.sh`), then ramp to 100% of users (NFR-001, NFR-006).
- [ ] T020 After older TestFlight builds sunset, remove deprecated `ReaderPodAppStore.refreshAllRSSFeeds()`, retire routine client `refreshRSSFeed(id:)`, and remove the `feeds_cloud_sync_only` rollout flag cleanly per ADR-0564.

---

## Phase 4 (Optional) — Pro Single-Source Manual Refresh With 15-Minute Cooldown
- [ ] T021 Implement shared per-source 15-minute cooldown gate (`PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS=900`) in `UserQuotaLedgerDO` / feed-scoped DO, expose `POST /v1/feeds/subscriptions/{subscription_id}/refresh` (fail-closed auth, `402 TIER_REQUIRED` for Free, `404` for non-owners, `429 RATE_LIMITED` + `Retry-After` on cooldown, `503` on DO outage, `202 Accepted` queueing `poll_feed` onto `RSS_QUEUE`), and gate behind ADR-0564 flag `pro_manual_feed_refresh_enabled` (FR-007, AC-08).
- [ ] T022 Add optional Pro `"Refresh from source"` action with cooldown state inside followed `FeedDetailView` when `pro_manual_feed_refresh_enabled == true`, plus full Edge, Django, and iOS automated & visual verification (FR-007, AC-08).
