---
description: "Actionable, user-story-sliced implementation tasks for 006-ios-ipados-sync-and-data-portability (aligned with ADRs 0001-0005)"
---

# Tasks: iPhone/iPad Delta Sync, Cross-Device Search, Entitlements & Data Portability

**Input**: Design documents from `/specs/006-ios-ipados-sync-and-data-portability/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/sync-portability-api.yaml`, and foundational `001` / `004` models

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Delta Sync & Conflict Resolution, `US2` Cross-Device Search, `US3` RevenueCat Entitlements, `US4` Open Data Export, `US5` Verifiable Account Erasure)

---

## Phase 1: Foundational Schema & Local Storage Extensions (Blocking Prerequisites)

**Purpose**: Add PlanetScale Postgres models/migrations for delta sync, entitlements, export, and erasure, and extend the shared App Group `GRDB.swift` SQLite WAL + FTS5 schema.

- [ ] T001 Implement Django models & migrations for `SyncDevice`, `SyncChangeLog`, `Highlight`, `Note`, `ListeningProgress`, and `ReadingHistoryEvent` in `backend/apps/sync/models.py`
- [ ] T002 [P] Implement Django models & migrations for `UserEntitlement`, `EntitlementWebhookEvent`, `ErasureRequest`, `ErasureAuditReceipt`, and `ExportJob` in `backend/apps/accounts/models.py` and `backend/apps/portability/models.py`
- [ ] T003 [P] Add `GRDB.swift` App Group SQLite WAL migrations (`local_highlights`, `local_notes`, `local_listening_progress`, `local_reading_history`, `sync_outbox`, `sync_state`, and extended `local_search_fts` triggers) in `ios/Packages/ReaderPodCore/Sources/Storage/SyncMigrations.swift`

**Checkpoint**: Database and local storage schemas ready; user stories can proceed independently.

---

## Phase 2: User Story 1 — Deterministic iPhone & iPad Delta Sync (Priority: P1) 🎯 MVP

### Tests for User Story 1
- [ ] T004 [P] [US1] Backend conflict-matrix and idempotency tests covering concurrent note conflict merge (zero text loss), additive overlapping highlights, tombstone-aware tag union, LWW scalar fields, explicit audio/reading seek, duplicate `mutation_id` replay, and stale-cursor `resync_required` in `backend/apps/sync/tests/test_delta_sync.py`
- [ ] T005 [P] [US1] Swift Testing suite for `GRDB.swift` outbox batching, partial sync interruption recovery, and snapshot reconciliation preserving unpushed mutations in `ios/Packages/ReaderPodCore/Tests/DeltaSyncEngineTests.swift`

### Implementation for User Story 1
- [ ] T006 [US1] Implement deterministic conflict resolver (non-destructive note merge with `has_conflict: true`, tag set-union, LWW with clock-skew clamping) and atomic `SyncChangeLog` writer in `backend/apps/sync/service.py`
- [ ] T007 [US1] Implement Django Ninja endpoints `POST /v1/sync/push`, `GET /v1/sync/pull`, and `GET /v1/sync/snapshot` in `backend/apps/sync/api.py`
- [ ] T008 [P] [US1] Implement `DeltaSyncEngine`, `SnapshotReconciler`, and `BGAppRefreshTask` background sync scheduler in `ios/Packages/ReaderPodCore/Sources/Sync/`
- [ ] T009 [US1] Implement conflicted-note banner and one-tap conflict resolution editor UI in `ios/Apps/ReaderPodApp/SharedUI/Annotations/NoteConflictView.swift`

**Checkpoint**: Two-device iPhone + iPad offline edit & convergence works end-to-end with zero lost highlights or notes.

---

## Phase 3: User Story 2 — Cross-Device Search Convergence (Priority: P1)

### Tests for User Story 2
- [ ] T010 [P] [US2] Tenant-scoped Postgres search contract tests (`en` and `zh-Hans` titles, authors, tags, body, highlights, notes; zero cross-tenant leakage) in `backend/apps/sync/tests/test_search.py`
- [ ] T011 [P] [US2] Swift Testing suite for `GRDB.swift` FTS5 search latency (<150ms on 500 articles), online+offline deduplicated result merging, and `CoreSpotlight` sync updates in `ios/Packages/ReaderPodCore/Tests/SearchTests.swift`

### Implementation for User Story 2
- [ ] T012 [US2] Implement `GET /v1/search` using PlanetScale Postgres `tsvector` + `pg_trgm` across Zone B and authorized Zone C items/annotations in `backend/apps/sync/search.py`
- [ ] T013 [P] [US2] Implement `UnifiedSearchService` (offline-first FTS5 + online remote merge) and `CoreSpotlightIndexer` wired to delta sync events in `ios/Packages/ReaderPodCore/Sources/Search/`
- [ ] T014 [US2] Connect native Search tab (`iPhone` standalone Search tab & `iPad` sidebar search) to `UnifiedSearchService` with direct `locator_id` deep-link navigation in `ios/Apps/ReaderPodApp/SharedUI/Search/`

**Checkpoint**: Offline and online search return consistent results across iPhone and iPad.

---

## Phase 4: User Story 3 — RevenueCat StoreKit 2 Server-Verified Entitlements (Priority: P1)

### Tests for User Story 3
- [ ] T015 [P] [US3] Webhook signature verification, idempotent `event_id` dedup, out-of-order `event_timestamp_ms` guard, Pro endpoint enforcement (rejecting spoofed client flags), and zero-data-loss downgrade tests in `backend/apps/accounts/tests/test_entitlements.py`

### Implementation for User Story 3
- [ ] T016 [US3] Implement `POST /v1/billing/webhooks/revenuecat`, `GET /v1/entitlements/me`, `POST /v1/entitlements/sync`, and reusable Django Ninja `require_pro_entitlement` dependency in `backend/apps/accounts/entitlements.py`
- [ ] T017 [P] [US3] Implement `RevenueCatEntitlementManager` (StoreKit 2 purchase/restore, offline grace window cache in `sync_state`, zero-data-loss UI gating) in `ios/Packages/ReaderPodCore/Sources/Billing/`
- [ ] T018 [US3] Implement Subscription & Pro Status settings screen on iPhone and iPad in `ios/Apps/ReaderPodApp/SharedUI/Settings/SubscriptionSettingsView.swift`

**Checkpoint**: StoreKit 2 sandbox purchase/expiration syncs server-side via RevenueCat with zero data loss.

---

## Phase 5: User Story 4 — Open JSON & Markdown Personal Data Export (Priority: P2)

### Tests for User Story 4
- [ ] T019 [P] [US4] Export archive schema, SHA-256 checksum, Markdown/OPML completeness, and signed URL expiry tests in `backend/apps/portability/tests/test_export.py`

### Implementation for User Story 4
- [ ] T020 [US4] Implement ZIP builder (`manifest.json`, `library.json`, `annotations.json`, `subscriptions.json`, `subscriptions.opml`, `markdown/*.md`), R2 upload (`exports/<user_id>/<job_id>.zip`), signed URL generator, and Django Ninja endpoints (`POST /v1/portability/exports`, `GET /v1/portability/exports/{job_id}`) in `backend/apps/portability/`
- [ ] T021 [P] [US4] Implement Cloudflare Workflow (`infra/workflows/personal-data-export.ts`), R2 24-hour expiration rule, and optional Cloudflare Email Sending readiness notification
- [ ] T022 [US4] Implement Settings Data Export UI with progress polling and native iOS/iPadOS share sheet download in `ios/Apps/ReaderPodApp/SharedUI/Settings/DataExportView.swift`

**Checkpoint**: Users can export and download verifiable JSON/Markdown/OPML archives on iPhone and iPad.

---

## Phase 6: User Story 5 — Verifiable Permanent Account & Zone B/C Erasure (Priority: P2)

### Tests for User Story 5
- [ ] T023 [P] [US5] End-to-end erasure verification tests confirming 0 remaining Zone B/C PG rows, 0 remaining R2 objects under `private/<user_id>/` and `exports/<user_id>/`, Clerk deletion call, Zone A preservation, and non-PII `ErasureAuditReceipt` generation in `backend/apps/accounts/tests/test_erasure.py`

### Implementation for User Story 5
- [ ] T024 [US5] Implement two-step re-authenticated `POST /v1/account/erasure-requests`, `GET /v1/account/erasure-requests/{job_id}`, immediate auth lockout (`401 account_erased`), and transactional Zone B/C PG purge + Clerk delete helper in `backend/apps/accounts/erasure.py`
- [ ] T025 [P] [US5] Implement durable Cloudflare Workflow (`infra/workflows/account-erasure.ts`) with idempotent PG purge, paginated R2 prefix delete, mandatory R2 empty-prefix verification pass, Clerk user deletion, and `ErasureAuditReceipt` persistence
- [ ] T026 [US5] Implement Settings Delete Account confirmation flow and automatic `LocalWipeService` (App Group `GRDB.swift` wipe, media cache purge, `CoreSpotlight` index clear on `401 account_erased`) in `ios/Packages/ReaderPodCore/Sources/Portability/` and `ios/Apps/ReaderPodApp/SharedUI/Settings/DeleteAccountView.swift`

---

## Phase 7: Real Multi-Device Acceptance, Telemetry & Converge

- [ ] T027 Execute real iPhone + iPad two-device offline-conflict sync acceptance, sandbox StoreKit 2 RevenueCat lifecycle test, ZIP export schema verification, and full Zone B/C PG + R2 erasure audit; record baselines in PostHog (zero PII logged)
- [ ] T028 Run `/speckit-converge` to verify zero drift between `spec.md`, `contracts/sync-portability-api.yaml`, and implementation

## Joined reading lifecycle

- [x] Define the joined acceptance contract and add deterministic offline regression cases.
- [ ] Run PostgreSQL transaction, erasure/export, replay, old-client and iPhone↔iPad [acceptance](../002-discover-and-cold-start/verification-plan.md).

## Account onboarding (#602)

Regression cases: existing record after reinstall, new profile across retries, explicit completion, separate account, and unavailable or late replies. No membership, Apple transaction, or local device bit determines onboarding.
