---
description: "Actionable, user-story-sliced implementation tasks for 002-discover-and-cold-start (aligned with Constitution v1.1.0 & ADRs 0001-0005)"
---

# Tasks: Global Content Discovery, Cold Start & Explainable Ranking

**Input**: Design documents from `/specs/002-discover-and-cold-start/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/discover-api.yaml`, and `001-article-import-and-library` canonical article & `Queue` contracts

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Section-Based Editorial Discover UI, `US2` Zero-User Cold-Start Ingestion, `US3` Honest Trending & Reason Labels, `US4` Explainable Personalization, Not Interested & Reset)

---

## Phase 1: Foundational Schema, Django Admin & Core Models (Blocking Prerequisites)

**Purpose**: Establish PlanetScale Postgres (`pgvector`) models for Zone A discovery catalog and Zone B user personalization/feedback, Django Admin curation, and `GRDB.swift` offline Discover snapshot tables.

- [ ] T001 Implement Django models and migrations (`DiscoverySource`, `DiscoveryCatalogItem` with `pgvector` `vector(1536)` + HNSW/vectorscale index, `EditorialPick`, `ExternalTrendSignal`, `PlatformEngagementSignal`, `EngagementEventDedup`, `UserDiscoveryPreference`, `UserDiscoveryFeedback`) in `backend/apps/discovery/models.py`
- [ ] T002 [P] Configure Django Admin curation views for `DiscoverySource`, `EditorialPick` (`top_picks` & `timeless_classics`), and `DiscoveryCatalogItem` (dead-link / manual suppression controls) in `backend/apps/discovery/admin.py`
- [ ] T003 [P] Add `DiscoverFeed`, `DiscoverSection`, `DiscoverCard`, `RecommendationReason`, and `DiscoverPreferences` models + `GRDB.swift` offline snapshot tables (`local_discover_sections`, `local_discover_cards`) in `ios/Packages/ReaderPodCore/Sources/`

**Checkpoint**: Database schema, Django Admin curation, and iOS core models ready.

---

## Phase 2: User Story 2 — Zero-User Cold-Start Catalog Ingestion & Curation (Priority: P1) 🎯 Foundation

### Tests for User Story 2
- [ ] T004 [P] [US2] Ingestion & Zone A isolation tests verifying RSS + Hacker News API deduplication, dead-link suppression (HTTP 404/410 & paywall conversion), and zero Zone B/C leakage in `backend/apps/discovery/tests/test_cold_start_ingestion.py`

### Implementation for User Story 2
- [ ] T005 [US2] Implement compliant RSS/Atom and official Hacker News API cold-start ingestion pipeline (reusing `001` URL canonicalizer, SSRF guard, and extraction completeness check) with language detection, topic tagging, and dead-link probing in `backend/apps/discovery/ingestion.py`
- [ ] T006 [P] [US2] Implement optional Zone A embedding generator via Cloudflare AI Gateway (`/compat`) + `openai` Python SDK with graceful fallback when embedding provider is unavailable in `backend/apps/discovery/embeddings.py`
- [ ] T007 [US2] Wire Cloudflare Cron Triggers, Queues, and Workflows for scheduled RSS/HN polling, dead-link probes, and cold-start KV snapshot refresh in `infra/workflows/discover-ingestion.ts`

**Checkpoint**: Zero-user cold-start pipeline populates fresh, deduplicated Zone A catalog items and editorial picks.

---

## Phase 3: User Story 3 — Honest Trending Aggregation & Truthful Reason Labels (Priority: P2)

### Tests for User Story 3
- [ ] T008 [P] [US3] Trending aggregation tests verifying unique-user deduplication, exponential time decay, bot-burst anomaly filtering, and explicit `"External Trending"` / `"Editorial Pick"` fallback when below threshold in `backend/apps/discovery/tests/test_trending_and_reasons.py`

### Implementation for User Story 3
- [ ] T009 [US3] Implement `POST /v1/discover/events` ingestion endpoint with `(user_id, catalog_item_id, event_type)` deduplication and anomaly filtering in `backend/apps/discovery/trending.py` and `backend/apps/discovery/api.py`
- [ ] T010 [US3] Implement scheduled trending rollup job (`24h`/`7d` decayed scores, `meets_min_threshold` gating) and Cloudflare Cron trigger in `backend/apps/discovery/trending.py` and `infra/workflows/discover-trending.ts`

**Checkpoint**: Trending section always surfaces honest, verifiable signals with zero fabricated ranks.

---

## Phase 4: User Story 4 — Explainable Personalization, "Not Interested" & Reset Controls (Priority: P2)

### Tests for User Story 4
- [ ] T011 [P] [US4] Contract & ranking tests for `GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`, `POST /v1/discover/feedback`, `GET/PATCH /v1/discover/preferences`, and `POST /v1/discover/preferences/reset` (verifying diversity caps <= 25%, immediate `"Not Interested"` exclusion, and instant reset fallback) in `backend/apps/discovery/tests/test_discover_api.py`

### Implementation for User Story 4
- [ ] T012 [US4] Implement section assembly & explainable reranker (`Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics`) combining topic/author affinity, PlanetScale `pgvector` semantic recall, freshness decay, domain diversity caps, and truthful `RecommendationReason` generation in `backend/apps/discovery/ranking.py`
- [ ] T013 [US4] Implement Django Ninja endpoints (`GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`, `POST /v1/discover/feedback`, `GET/PATCH /v1/discover/preferences`, `POST /v1/discover/preferences/reset`) with optional Clerk JWT on feed and required Clerk JWT on mutations in `backend/apps/discovery/api.py`

**Checkpoint**: Complete Discover API passes OpenAPI 3.1 contract, personalization, feedback, and cold-start fallback tests.

---

## Phase 5: User Story 1 — Section-Based Editorial Discover UI on iPhone & iPad (Priority: P1) 🎯 MVP

### Tests for User Story 1
- [ ] T014 [P] [US1] Swift Testing suite for `DiscoverAPIClient`, `GRDB.swift` offline Discover snapshot caching, optimistic one-tap save to `Queue`, and local `"Not Interested"` dismissal + Undo in `ios/Packages/ReaderPodCore/Tests/DiscoverStoreTests.swift`

### Implementation for User Story 1
- [ ] T015 [US1] Implement `DiscoverAPIClient` and `DiscoverStore` (syncing with `GRDB.swift` offline snapshot and `001` `Queue` import engine) in `ios/Packages/ReaderPodCore/Sources/Network/DiscoverAPIClient.swift`
- [ ] T016 [US1] Implement shared SwiftUI Discover components (`DiscoverCarouselSectionView` using `.scrollTargetBehavior(.viewAligned)` & `.containerRelativeFrame`, restrained `DiscoverCardView` with real artwork + minimal scrim + truthful reason label + one-tap Save, `NotInterestedMenu` with Undo, `DiscoverSectionDetailView` "See All", and `DiscoverSettingsView` with toggle/reset) in `ios/Apps/ReaderPodApp/SharedUI/`
- [ ] T017 [P] [US1] Wire `DiscoverTabView` into native iPhone 4-entrypoint `TabView` (`Discover`, `Inbox`, `Queue`, standalone `Search`) keeping `Inbox`/`Queue` strictly vertical in `ios/Apps/ReaderPodApp/iPhone/`
- [ ] T018 [P] [US1] Implement adaptive iPad Discover presentation inside `NavigationSplitView` (multi-column spacing, keyboard shortcuts, and "See All" adaptive grid) in `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Section-based Editorial Discover works end-to-end on iPhone & iPad (online, cold-start, personalized, and offline).

---

## Phase 6: Local Real Acceptance, Baselines & Converge

- [ ] T019 Verify zero-user cold start, real RSS + HN ingestion, `"Not Interested"` suppression, personalization reset, and offline Discover snapshot on real iPhone & iPad simulators/devices; record baseline freshness, domain diversity, and p50/p95 feed latency (`SC-005`)
- [ ] T020 Verify accessibility (Dynamic Type, VoiceOver carousel navigation, Dark/Light themes, Reduce Motion) and PostHog telemetry events (`SC-006`)
- [ ] T021 Run `/speckit-converge` to verify zero spec-to-implementation drift before opening feature PR
