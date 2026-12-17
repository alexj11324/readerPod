---
description: "Actionable, user-story-sliced implementation tasks for 001-article-import-and-library (aligned with ADRs 0001-0005)"
---

# Tasks: Multi-Source Content Import & Unified Reading Library

**Input**: Design documents from `/specs/001-article-import-and-library/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md` (2026-12-07), `plan.md`, `data-model.md`, `contracts/article-import-api.yaml`, `checklists/requirements.md`

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Web Articles, `US2` Multi-Source X/WeChat/YouTube/Podcasts, `US3` Unified Library & Queue Parity, `US4` RSS & Author Follows)

---

## Phase 1: Repository & Toolchain Scaffolding

**Purpose**: Initialize `backend/` (Python + Django + Django Ninja + PlanetScale Postgres + Clerk JWKS + PostHog), `ios/` (Swift 6 + SwiftUI + GRDB.swift + Clerk + PostHog), and `infra/` (Cloudflare Containers/Workers/R2/Queues).

- [x] T001 Scaffold `backend/` Python project (`pyproject.toml`, Django 5.x + Django Ninja, `pytest-django`, PlanetScale Postgres config, Clerk JWKS auth dependency, PostHog middleware, `.env.example`)
- [x] T002 [P] Scaffold `ios/Packages/ReaderPodCore/` Swift Package (Swift 6, `GRDB.swift` SQLite WAL + FTS5, canonical `Article`, `ContentBlock`, `TranscriptDocument`, `LibraryItem`, and OpenAPI-aligned API client)
- [x] T003 [P] Scaffold `ios/Apps/ReaderPodApp/` (native iPhone + iPad single Swift project with Clerk iOS SDK, PostHog iOS SDK, RevenueCat placeholder, and `ShareExtension/` target)
- [x] T004 [P] Scaffold `infra/` Cloudflare Containers Dockerfile, `wrangler.jsonc` (Workers gateway, R2 bucket, Queues, Workflows, Cron Trigger, Email Sending, AI Gateway bindings)

---

## Phase 2: Foundational Backend & Core Data Layer (Blocking Prerequisites)

**Purpose**: Core PlanetScale Postgres models, migrations, Zone A/B/C R2 storage, SSRF/URL security, and deterministic `locator_id` + `TranscriptDocument` builders.

- [x] T005 Implement Django models & initial migrations for `User` (`clerk_user_id`), `CanonicalArticle`, `TranscriptDocument`, `LibraryItem`, `ImportJob`, `FeedSource`, and `FeedSubscription` in `backend/apps/accounts/models.py`, `backend/apps/library/models.py`, `backend/apps/extraction/models.py`, and `backend/apps/ingestion/models.py`
- [x] T006 [P] Implement Clerk JWKS Bearer JWT authenticator + Zone A/B/C tenant-isolation guards and R2 prefix storage adapter in `backend/apps/accounts/auth.py` and `backend/apps/library/storage.py`
- [x] T007 [P] Implement URL canonicalizer, SSRF private-IP blocker, response-size/redirect guard, and HTML sanitizer in `backend/apps/extraction/security.py`
- [x] T008 [P] Implement deterministic `ContentBlock` (`blk_v1_<pos>_<hash8>`) and `TranscriptSegment` (`trn_v1_<pos>_<hash8>`) builders + schema validators in `backend/apps/extraction/locators.py`
- [x] T009 [P] Implement `GRDB.swift` App Group SQLite WAL + FTS5 schema migrations (`local_library_items`, `local_content_blocks`, `local_transcript_segments`, `local_search_fts`, `pending_import_queue`) in `ios/Packages/ReaderPodCore/Sources/Storage/`

**Checkpoint**: Foundation ready — backend & iOS tests pass; user stories can now proceed independently.

---

## Phase 3: User Story 1 — Save & Extract Web Articles with Graceful Access States (Priority: P1) 🎯 MVP

### Tests for User Story 1
- [x] T010 [P] [US1] Contract tests for `POST /v1/library/imports`, `GET /v1/library/imports/{job_id}`, and `GET /v1/library/items/{item_id}/content` (including `Idempotency-Key` dedup, SSRF rejection, HTTP 200 incomplete detection) in `backend/apps/extraction/tests/test_import_contract.py`
- [x] T011 [P] [US1] Three-Zone isolation tests verifying Zone C private/paywalled articles never leak to Zone A or other users in `backend/apps/library/tests/test_zone_isolation.py`

### Implementation for User Story 1
- [x] T012 [US1] Implement Fetcher/Parser pipeline (`Defuddle` low-cost first pass -> `Firecrawl Scrape` escalation), explicit `access_state` classifier (`public_full|authorized_full|paywall_preview|partial_extraction|fetch_failed`), and R2 canonical JSON writer in `backend/apps/extraction/service.py`
- [x] T013 [US1] Implement Django Ninja endpoints `POST /v1/library/imports`, `GET /v1/library/imports/{job_id}`, and `GET /v1/library/items/{item_id}/content` in `backend/apps/library/api.py`
- [x] T014 [P] [US1] Implement local offline article/image cache & automatic pending-import sync queue in `ios/Packages/ReaderPodCore/Sources/Sync/`
- [x] T015 [US1] Implement native iOS/iPadOS `ShareExtension` (< 1s dismiss, optional tags/note, App Group `GRDB.swift` offline queue) in `ios/Apps/ShareExtension/`
- [x] T016 [US1] Implement URL paste dialog, clean SwiftUI block reader shell, access-state lock/warning banners, and `SFSafariViewController` fallback in `ios/Apps/ReaderPodApp/SharedUI/`

**Checkpoint**: User Story 1 independently verifiable end-to-end on real English long-form articles (online + Airplane Mode).

---

## Phase 4: User Story 2 — Multi-Source P0 Import: X, WeChat, YouTube & Podcasts (Priority: P1)

### Tests for User Story 2
- [x] T017 [P] [US2] Fixed-version regression fixture tests covering WeChat (`mp.weixin.qq.com`), X Post/Article/Thread (outbound link choice), YouTube (CS 61A caption baseline), and Podcast RSS transcript resolution (including translated-caption non-mislabeling) in `backend/apps/extraction/tests/test_multisource_fixtures.py`

### Implementation for User Story 2
- [x] T018 [US2] Implement source router for `x_post|x_article` (with `x_save_mode: post|linked_article`), `wechat` (boilerplate/footer cleaner), `youtube`, and `podcast` (Apple/Spotify episode canonicalization) via `Firecrawl Scrape + Alexandria` in `backend/apps/extraction/providers/`
- [x] T019 [US2] Implement **Transcript-First, STT Fallback** resolver (authorized cache -> manual/auto captions / creator RSS transcript / authorized provider -> STT adapter interface with Google Chirp 3 / CF Whisper spike hook) in `backend/apps/extraction/transcripts.py`
- [x] T020 [P] [US2] Implement SwiftUI `TranscriptReaderView` (timestamps, speaker labels, track provenance badge, `trn_v1_*` locator progress) and X outbound-link chooser in `ios/Apps/ReaderPodApp/SharedUI/`

**Checkpoint**: All P0 source types (Web, X, WeChat, YouTube, Podcasts) import cleanly into canonical blocks/transcripts.

---

## Phase 5: User Story 3 — Unified Inbox, Queue, Archive, Triage & Search (Priority: P2)

### Tests for User Story 3
- [x] T021 [P] [US3] Contract tests for `GET /v1/library/items` (filters/sort/search), `PATCH /v1/library/items/{id}`, `DELETE /v1/library/items/{id}`, and `POST /v1/library/items/bulk` in `backend/apps/library/tests/test_library_state.py`
- [x] T022 [P] [US3] Swift Testing suite for `GRDB.swift` offline FTS5 search, drag-to-reorder fractional indexing, pin, bulk actions, and undo in `ios/Packages/ReaderPodCore/Tests/LibraryStoreTests.swift`

### Implementation for User Story 3
- [x] T023 [US3] Implement Django Ninja `GET /v1/library/items`, `PATCH /v1/library/items/{id}`, `DELETE /v1/library/items/{id}`, and `POST /v1/library/items/bulk` in `backend/apps/library/api.py`
- [x] T024 [P] [US3] Implement native iPhone 4-entrypoint `TabView` (iOS 26 Liquid Glass), Matter-style vertical `Queue` & `Inbox` lists (drag-to-reorder, pin, sort/filter popovers, compact vs. preview styles, bulk select bar + undo, swipe actions), and Spotlight search in `ios/Apps/ReaderPodApp/iPhone/`
- [x] T025 [P] [US3] Implement native iPad `NavigationSplitView` multi-column sidebar, Split View ergonomics, and keyboard shortcuts in `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Full Matter-parity Queue/Inbox/Archive + offline FTS5 search working on iPhone & iPad.

---

## Phase 6: User Story 4 — Compliant RSS Subscriptions & Author Follows (Priority: P3)

### Tests for User Story 4
- [x] T026 [P] [US4] Contract, deduplication, and exponential backoff tests for RSS/Atom subscriptions in `backend/apps/ingestion/tests/test_rss_ingestion.py`

### Implementation for User Story 4
- [x] T027 [US4] Implement RSS/Atom feed validator, ETag/Last-Modified incremental parser, and exponential backoff scheduler + Django Ninja endpoints (`GET/POST /v1/feeds/subscriptions`, `DELETE /v1/feeds/subscriptions/{id}`) in `backend/apps/ingestion/`
- [x] T028 [US4] Wire Cloudflare Cron Trigger + Queue consumer + Workflow retry/DLQ in `infra/workflows/rss-ingestion.ts`
- [x] T029 [P] [US4] Implement Subscriptions & Author Detail management UI with feed health warnings for iPhone and iPad in `ios/Apps/ReaderPodApp/SharedUI/SubscriptionsView.swift`

---

## Phase 7: Local Real Acceptance, Baselines & Converge

- [x] T030 Execute `specs/001-article-import-and-library/verification-plan.md` locally on real iPhone & iPad simulators + live Django/emulate server across real English long-form article (`paulgraham.com/read.html`), SSRF/dedup/full-screen visual verification; see `specs/ACCEPTANCE_REPORT.md`
- [x] T031 Verify accessibility (Dark/Light themes, Reduce Motion on `OnboardingView` Dithering shader, VoiceOver labels, Dynamic Type typography) on iPhone & iPad simulators
- [x] T032 Run `/speckit-converge` to confirm zero spec-to-implementation drift before opening feature PR

---

## Phase 8: Convergence

- [x] T033 Implement Cloudflare Queue consumer and Workflow retry/DLQ wiring for RSS ingestion in `infra/workflows/rss-ingestion.ts` per FR-011 / T028
- [x] T034 Upgrade `ios/Apps/ReaderPodApp/iPhone/MainTabView.swift` to native iOS 26 `Tab(..., role: .search)` standalone Search entrypoint and align `QueueListView.swift` / `InboxListView.swift` with Figma Matter-style 48px publication thumbnails, `•••` + Profile Liquid Glass header buttons, and distraction-free 2-line rows per Constitution I / FR-012 / T024
- [x] T035 Wire `ReaderPodAppStore` (`ios/Apps/ReaderPodApp/SharedUI/LibraryViewModel.swift`) to live `ReaderPodDatabase` (`GRDB.swift` App Group WAL + FTS5), `ReaderPodAPIClient`, and `OfflineImportSyncEngine` so URL imports, Queue triage, and offline reading persist end-to-end per FR-001 / FR-009 / FR-010
- [x] T036 Execute real iPhone & iPad simulator acceptance (`verification-plan.md`) including iPad `NavigationSplitView` screenshot, real English long-form article E2E import, and recorded local latency baselines in `specs/ACCEPTANCE_REPORT.md`
- [ ] T037 Staging cloud verification gate (deferred until staging credentials are provisioned): wire live Clerk/PostHog/RevenueCat production keys + measure live Cloudflare Containers / PlanetScale cold-start & p95 baselines

## Joined reading lifecycle

- [x] Define the joined acceptance contract and add deterministic offline regression cases.
- [ ] Prove save and note conflict handling and second-device status consistency in the joined gate.

## Reuse of an existing readable save (#9)

- [x] Verify same-owner public body reuse and cross-owner, bodyless and private negatives in the existing Worker import and Django Library suites.
- [ ] Finish independent review and run the required checks on the final exact revision before protected rollout. Confirm deployed behavior separately.

## Confirm a readable article save (#354)

- [x] Reproduce and correct false READY results in trusted and queued web imports; verify complete Library API and import-processing suites on isolated PostgreSQL 17.
- [ ] Verify the exact protected backend PR on ordinary existing CI. Record production publication separately when it occurs; do not gate the merge on a production receipt.
- [ ] Verify the actual signed Discover, Reader, and Share/paste journeys on an eligible native candidate: owner-only body reopen, no success on pending/denial/storage failure, and no new link-only fallback save on a failed full-text save. Preserve existing `LibraryItem` fields (`state`, `is_favorite`, `is_pinned`, `tags`, `note`, `progress_ratio`, `progress_locator_id`, `read_completed`) and `Highlight` annotations (`highlight`, `note`, `bookmark`), and verify offline first-open caching only where already authorized.

## #399 verification tasks

- [ ] Verify ordinary and Discover policy use the same owner projection, including prior roster members and explicit owner subdomain matches.
- [ ] Verify public/unknown/restricted articles and non-badged legacy caches with independent native and backend runtime evidence.
