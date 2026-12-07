---
description: "Actionable, user-story-sliced implementation tasks for 001-article-import-and-library"
---

# Tasks: Article Import & Unified Reading Library

**Input**: Design documents from `/specs/001-article-import-and-library/`
**Prerequisites**: `spec.md`, `plan.md`, `research.md`, `data-model.md`, `contracts/article-import-api.yaml`, `checklists/requirements.md`

**Note**: This task list is produced as part of the Issue #2 end-to-end SDD walkthrough. Implementation tasks are intentionally unchecked (`[ ]`) because Issue #2 establishes governance and validates the SDD workflow without implementing business code yet.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1`, `US2`, `US3`) for traceability

---

## Phase 1: Phase 0 Spikes & Infrastructure Setup (Pre-Coding Gate)

**Purpose**: Resolve unverified technical candidates and promote ADR 0001 before writing production business code.

- [ ] T001 Execute ADR 0001 Cloudflare Containers + Django + non-AWS PostgreSQL + R2 + Queues/Workflows verification spike and record measured latency, SKU, credit applicability, and post-credit cost in `docs/adr/0001-cloudflare-django-postgresql-topology.md`
- [ ] T002 [P] Benchmark Mozilla Readability vs. Defuddle on 20 real public English long-form articles and record ADR 0003 in `docs/adr/`
- [ ] T003 [P] Prototype iOS/iPadOS App Group shared local storage + English/CJK full-text search (local-only Realm Swift vs. SwiftData vs. GRDB/SQLite) and record ADR 0004 in `docs/adr/`
- [ ] T004 Scaffold repository directories (`ios/`, `backend/`, `infra/`), linting/formatting, and test runners per `specs/001-article-import-and-library/plan.md`

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: Core Django models, migrations, auth/tenant isolation middleware, R2 storage adapter, and shared Swift `ReaderPodCore` package.

- [ ] T005 Implement Django models and initial PostgreSQL migrations for `CanonicalArticle`, `LibraryItem`, `FeedSource`, and `FeedSubscription` in `backend/apps/library/models.py` and `backend/apps/ingestion/models.py`
- [ ] T006 [P] Implement Zone A/B/C tenant-isolation authorization guards and R2 prefix storage client in `backend/apps/library/storage.py`
- [ ] T007 [P] Implement URL canonicalizer, SSRF private-IP blocker, response-size/redirect guard, and HTML sanitizer in `backend/apps/extraction/security.py`
- [ ] T008 [P] Implement deterministic `ContentBlock` + `locator_id` (`blk_v1_<index>_<hash8>`) builder and schema validator in `backend/apps/extraction/locators.py`
- [ ] T009 [P] Create shared Swift package `ios/Packages/ReaderPodCore/` with canonical `Article`, `ContentBlock`, `Locator`, `LibraryItem`, and API client models matching `contracts/article-import-api.yaml`

**Checkpoint**: Foundation ready — user stories can now proceed independently.

---

## Phase 3: User Story 1 - Save & Extract Web Articles with Fallback (Priority: P1) 🎯 MVP

**Goal**: Save web URLs via paste or Share Extension, extract canonical `locator_id` blocks, cache offline, deduplicate idempotently, and fall back gracefully to `SFSafariViewController`.

**Independent Test**: Paste/share real English long-form URLs on iPhone & iPad; verify clean block extraction, Airplane Mode offline reading, duplicate URL idempotency, and 401/403 paywall fallback.

### Tests for User Story 1
- [ ] T010 [P] [US1] Contract tests for `POST /library/imports` and `GET /library/items/{item_id}/content` (including `Idempotency-Key` dedup and SSRF rejection) in `backend/apps/extraction/tests/test_import_contract.py`
- [ ] T011 [P] [US1] Tenant isolation tests verifying Zone C private/paywalled articles never leak to Zone A or other users in `backend/apps/library/tests/test_zone_isolation.py`

### Implementation for User Story 1
- [ ] T012 [US1] Implement extraction adapter (winner of T002) and R2 canonical JSON writer in `backend/apps/extraction/service.py`
- [ ] T013 [US1] Implement `POST /library/imports` and `GET /library/items/{item_id}/content` endpoints in `backend/apps/library/views.py`
- [ ] T014 [P] [US1] Implement local offline article & inline image cache + pending offline import queue in `ios/Packages/ReaderPodCore/Sources/OfflineCache/`
- [ ] T015 [US1] Implement native iOS/iPadOS Share Extension with offline save queuing in `ios/Apps/ShareExtension/`
- [ ] T016 [US1] Implement URL paste import sheet, clean article block reader shell, and `SFSafariViewController` `fallback_web` flow in `ios/Apps/ReaderPodApp/SharedUI/`

**Checkpoint**: User Story 1 independently testable end-to-end on iPhone & iPad simulators/devices.

---

## Phase 4: User Story 2 - Unified Inbox, Queue, Archive, Organization & Search (Priority: P2)

**Goal**: Deliver Matter-style `Inbox` / `Queue` / `Archive` triage, favorites, tags, reading progress (`locator_id`), and online/offline full-text search with dedicated iPhone and iPad layouts.

**Independent Test**: Triage items across `Inbox`/`Queue`/`Archive`, apply favorites/tags, search offline and online on both iPhone (tab bar) and iPad (multi-column split view + keyboard shortcuts).

### Tests for User Story 2
- [ ] T017 [P] [US2] Contract & state-transition tests for `GET /library/items` and `PATCH /library/items/{item_id}` in `backend/apps/library/tests/test_library_state.py`
- [ ] T018 [P] [US2] Swift unit tests for local state transitions, tag filtering, and offline full-text search in `ios/Packages/ReaderPodCore/Tests/LibraryStoreTests.swift`

### Implementation for User Story 2
- [ ] T019 [US2] Implement `GET /library/items` (state/favorite/tag/search filters) and `PATCH /library/items/{item_id}` in `backend/apps/library/views.py`
- [ ] T020 [P] [US2] Implement iPhone native tab navigation (`Inbox`, `Queue`, `Archive`, `Search`) and Spotlight indexing in `ios/Apps/ReaderPodApp/iPhone/`
- [ ] T021 [P] [US2] Implement iPad `NavigationSplitView` multi-column sidebar, Split View ergonomics, and keyboard shortcuts in `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: User Stories 1 and 2 independently verifiable on iPhone & iPad.

---

## Phase 5: User Story 3 - Compliant RSS Subscriptions & Author Follows (Priority: P3)

**Goal**: Subscribe to RSS/Atom feeds, ingest new items into `Inbox` via Cloudflare Cron/Queues/Workflows (no always-on bots), deduplicate, handle feed errors with backoff, and unsubscribe cleanly.

**Independent Test**: Subscribe to a real RSS feed, verify new entries land deduplicated in `Inbox`, simulate 404/timeout backoff warning, and unsubscribe while preserving `Queue`/`Archive` items.

### Tests for User Story 3
- [ ] T022 [P] [US3] Contract and backoff/dedup tests for `POST /feeds/subscriptions`, `DELETE /feeds/subscriptions/{id}`, and incremental fetcher in `backend/apps/ingestion/tests/test_rss_ingestion.py`

### Implementation for User Story 3
- [ ] T023 [US3] Implement RSS/Atom feed validator, ETag/Last-Modified incremental parser, and exponential backoff scheduler in `backend/apps/ingestion/service.py`
- [ ] T024 [US3] Configure Cloudflare Cron Trigger + Queue consumer + Workflow retry/DLQ wiring in `infra/workflows/rss-ingestion.ts`
- [ ] T025 [US3] Implement subscription management & feed health UI for iPhone and iPad in `ios/Apps/ReaderPodApp/SharedUI/SubscriptionsView.swift`

---

## Phase 6: Polish, Baselines & Local Acceptance

- [ ] T026 Execute `specs/001-article-import-and-library/verification-plan.md` end-to-end on real iOS and iPadOS simulators/devices with 20 real English long-form articles, capturing screenshots/recordings and baseline latency/storage measurements
- [ ] T027 Verify accessibility (Dynamic Type, VoiceOver, Dark Mode, Reduce Motion) across all US1–US3 views on iPhone and iPad
- [ ] T028 Run `/speckit-converge` to confirm zero spec-to-implementation drift before opening feature PR
