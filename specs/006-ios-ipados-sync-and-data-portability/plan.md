# Implementation Plan: iPhone/iPad Delta Sync, Cross-Device Search, Entitlements & Data Portability

**Branch**: `006-ios-ipados-sync-and-data-portability` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/006-ios-ipados-sync-and-data-portability/spec.md` and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver deterministic, offline-first bidirectional delta sync between iPhone and iPad (`GRDB.swift` App Group SQLite WAL <-> PlanetScale Postgres) covering library state, queue order, highlights, notes (with non-destructive conflict preservation), reading/listening `locator_id` progress, and history; converged offline FTS5 + server-side search with `CoreSpotlight` indexing; server-verified RevenueCat StoreKit 2 Pro entitlements with zero data loss across offline/subscription transitions; Cloudflare Workflow-backed open JSON/Markdown/OPML personal data export; and verifiable permanent account + Zone B/C PostgreSQL & Cloudflare R2 erasure.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workers / Workflows)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI, **`GRDB.swift`** (SQLite WAL + FTS5 in shared App Group container), `CoreSpotlight`, `BackgroundTasks` (`BGAppRefreshTask`), **Clerk iOS SDK** (auth + step-up re-auth for erasure), **RevenueCat iOS SDK** (StoreKit 2), **PostHog iOS SDK**.
- **Backend (`backend/`)**: Python + **Django + Django Ninja** (`apps/sync/` and `apps/accounts/`), **Clerk Backend API** (JWKS JWT verification + user deletion on erasure), **RevenueCat REST API & Webhook verifier**, **Cloudflare Email Sending** (export-ready notification), **PostHog Django Middleware**.
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (monotonic `BIGSERIAL` `sync_change_log`, `tsvector` + `pg_trgm` search, transactional Zone B/C purge), **Cloudflare Containers + Workers**, **Cloudflare R2** (`private/<user_id>/`, `exports/<user_id>/` with 24h lifecycle rule + signed download URLs), **Cloudflare Workflows & Queues** (durable export packaging and multi-step verified account erasure).

**Storage**: PlanetScale for Postgres (Zone B sync state, highlights, notes, history, entitlements, export/erasure jobs + Zone C private metadata) + Cloudflare R2 (Zone C private artifacts + temporary export ZIPs) + local `GRDB.swift` SQLite WAL + FTS5 in iOS/iPadOS App Group container.

**Testing**: `pytest` + `pytest-django` (delta sync conflict matrices, idempotency replay, tombstone resync, RevenueCat out-of-order webhook replay, tenant isolation, ZIP export schema validation, end-to-end PG + R2 erasure empty-prefix verification); Swift Testing / `XCTest` (`GRDB.swift` outbox/merge/FTS5/Spotlight unit tests) + real iPhone & iPad simulator/device two-device offline-conflict acceptance tests.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS). macOS sync and multi-user collaboration are out of scope.

**Performance Goals**: Local FTS5 search < 150ms p95 on 500 cached articles; delta sync push/pull batches bounded to 100 mutations / 200 changes per page; measure real two-device sync convergence latency, export build time, and erasure completion time on real datasets before locking hard SLAs.

**Constraints**: Zero silent loss of user notes or highlights; zero data loss on offline or subscription downgrade; zero AWS services; zero EOL Realm/Atlas Device Sync; zero orphaned Zone C R2 objects after erasure; zero PII in PostHog telemetry or post-erasure audit receipts.

**Scale/Scope**: P0 MVP supporting single-user to early-cohort scale (100 -> 10,000 active users) with 30-day tombstone retention window and automatic snapshot fallback for stale cursors.

## ReaderPod #549: verified backend membership

Use the ReaderPod RevenueCat V2 subscriptions read endpoint with its subscription-read permission, the existing verified Clerk subject, and the server-selected purchase environment. The existing logged-in Worker-to-Django boundary carries the per-request verdict. No new job, webhook, database projection write, dependency or workflow. The Worker credential is not forwarded. Until the existing protected deployment explicitly activates the V2 path, existing behavior is unchanged; that is not a successful cutover. The activation setting is independent of credential availability and should be tracked in the Worker configuration. Once active, missing credentials or an unverified status are unavailable rather than Free or a trigger to resume the stale projection.

The existing Backend CI runs the [gateway fixture](../../infra/workers/__tests__/django-membership.test.mjs) and the [Django HTTP regression](../../backend/apps/sync/tests/test_verified_membership.py). These cover purchase/offer access, grants, refunds, sandbox isolation, missing customer versus misconfiguration, provider failure, and legacy behavior when not yet provisioned. A live receipt and deployment are separate, authorized acceptance steps.

## ReaderPod #547: existing Worker quota consumers use the same verification

After #549, use the same RevenueCat V2 authority to resolve the paid tier for authenticated Worker quota consumers. Do not change identity admission, trial duration, caps, provider policy, cache-hit authorization or charging. A confirmed non-member can still begin the existing one-time trial, and an already active trial continues within its existing limits while membership verification is unavailable. An unknown paid tier cannot create, restart, or extend a trial or be reported to the client as Free. The quota response still shows an existing active trial, with a null paid tier. Translation and Folio use the same subject already authenticated at the product gateway. A V2 cache hit must be same account (existing per-user ledger), same verified purchase environment, and still current. Do not fall back to V1 after the explicit cutover. [Worker/ledger deployments can overlap](https://developers.cloudflare.com/durable-objects/platform/known-issues/#code-updates), so unverified membership uses the existing-trial-only protocol. A prior ledger can reject it without determining a tier, creating a trial, or charging.

Verify against the [existing Worker quota suite](../../infra/workers/__tests__/user-quota-ledger.test.mjs), including cold Nova, preview, quota display, existing trial-to-Pro, outage and upgrade, authorization, limits, and no audio-provider call on denial. No new workflow.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Syncs canonical `Inbox`/`Queue`/`Archive` + `queue_order` + annotations; Search integrates with the strict 4-entrypoint native Search tab and `CoreSpotlight`; Settings hosts Export & Account Erasure as secondary surfaces. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared `ReaderPodCore` sync engine (`GRDB.swift`) powers both iPhone and iPad with identical conflict resolution and locator semantics; macOS explicitly deferred. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Highlights, notes, reading progress, and listening progress sync via deterministic `locator_id` (`blk_v1_*` / `trn_v1_*`) and language-agnostic BCP-47 fields. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Server-verified RevenueCat StoreKit 2 entitlements with zero data loss; open JSON/Markdown/OPML export; two-step re-authenticated permanent erasure purging Zone B/C PG rows + R2 prefixes (`r2_verified_empty`) + Clerk identity without touching Zone A public catalog. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Offline-first `GRDB.swift` outbox & FTS5 search; resilient to network drops and clock skew; honest PostHog baselines measured before locking SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Uses decided `GRDB.swift`, Clerk, RevenueCat, PostHog, Django Ninja, PlanetScale Postgres, Cloudflare Containers/Workers/R2/Workflows/Email Sending; zero AWS; zero Atlas Device Sync. |

## Project Structure

### Documentation (this feature)

```text
specs/006-ios-ipados-sync-and-data-portability/
├── spec.md                         # Feature specification
├── plan.md                         # This file
├── data-model.md                   # PlanetScale Postgres + R2 + GRDB sync/export/erasure schema
├── contracts/
│   └── sync-portability-api.yaml   # OpenAPI 3.1 REST & webhook contract (Django Ninja)
└── tasks.md                        # Phased, user-story-sliced implementation tasks
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           ├── Storage/            # GRDB.swift migrations (highlights, notes, listening_progress, sync_outbox, sync_state, FTS5)
│           ├── Sync/               # DeltaSyncEngine, ConflictResolver, SnapshotReconciler, BGAppRefresh coordinator
│           ├── Search/             # UnifiedSearchService (local FTS5 + remote merge) & CoreSpotlightIndexer
│           ├── Billing/            # RevenueCatEntitlementManager (StoreKit 2 + offline grace cache)
│           └── Portability/        # ExportClient, AccountErasureCoordinator, LocalWipeService
└── Apps/
    └── ReaderPodApp/
        └── SharedUI/
            ├── Search/             # Native Search tab results (articles, transcripts, highlights, notes)
            ├── Settings/           # Sync status, Pro subscription management, Data Export, Delete Account flow
            └── Annotations/        # Conflict-resolution banner & one-tap merge UI for conflicted notes

backend/
└── apps/
    ├── sync/                       # SyncDevice, SyncChangeLog, Highlight, Note, ListeningProgress, ReadingHistoryEvent, delta push/pull, conflict merge, unified search
    ├── accounts/                   # UserEntitlement, RevenueCat webhook & sync API, ErasureRequest, ErasureAuditReceipt, Clerk delete client
    └── portability/                # ExportJob, ZIP/JSON/Markdown/OPML generator, R2 signed URL & lifecycle helper

infra/
└── workflows/
    ├── personal-data-export.ts     # Cloudflare Workflow: build ZIP -> upload R2 -> checksum -> notify via CF Email Sending
    └── account-erasure.ts          # Cloudflare Workflow: purge PG Zone B/C -> delete R2 prefixes -> verify 0 objects -> delete Clerk user -> write receipt
```

## Architecture Highlights

1. **Delta Sync Cursor & Outbox Protocol**:
   - Every committed mutation on PlanetScale Postgres appends a row to `sync_change_log` inside the same `transaction.atomic()` block as the entity write, assigning a strictly increasing `BIGSERIAL` `seq`.
   - Clients push batches of up to 100 local outbox mutations with unique `mutation_id`s (`Idempotency-Key` semantics) and receive per-mutation results (`applied`, `conflict_merged`, `duplicate_ignored`, or `rejected`) plus the authoritative merged entity state.
   - Clients then pull paginated deltas `WHERE user_id = :uid AND seq > :cursor ORDER BY seq ASC LIMIT 200`, advancing `local_sync_cursor` atomically inside a single `GRDB.swift` write transaction.
2. **Non-Destructive Note Conflict Resolution**:
   - When `mutation.base_version < server_note.version` and `mutation.body != server_note.body`, the server merges both texts deterministically (`<server_body>\n\n--- Conflict (<device_label>, <timestamp>) ---\n<client_body>`), increments `version`, sets `has_conflict = true`, emits a `sync_change_log` event, and returns `status: "conflict_merged"` so both devices display the combined note and offer one-tap resolution.
3. **Durable Verified Erasure Workflow**:
   - Triggering erasure immediately revokes user API access (`User.status = 'erasure_pending'`) and enqueues a Cloudflare Workflow (`account-erasure.ts`) with idempotent steps: (1) cancel active export jobs, (2) transactional PG purge of all Zone B + Zone C user rows, (3) paginated R2 delete of `private/<user_id>/` and `exports/<user_id>/`, (4) mandatory R2 `listObjectsV2` verification confirming `0` remaining keys, (5) Clerk Backend API `DELETE /v1/users/{clerk_user_id}`, (6) persist non-PII `ErasureAuditReceipt`.

## Complexity Tracking

No Constitution violations requiring exception justification. All dependencies align with accepted ADRs `0001`–`0005`.

## Joined reading lifecycle

Use the existing private history and authenticated snapshot. A verified work reference can stand alone without creating a Queue entry. Record visit and status independently. Check typed receipts under the current reader session before acknowledging a local intent. Follow the [joint contract](../002-discover-and-cold-start/contracts/reading-lifecycle.md).

## Account onboarding (#602)

Extend the existing authenticated ReaderPod profile with one pending-setup flag; initialize it only for newly provisioned, cloud-onboarding-capable clients. Read and clear it through the same authenticated owner boundary. Existing profiles and legacy clients require no backfill.
