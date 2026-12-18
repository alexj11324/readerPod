# Feature Specification: iPhone/iPad Delta Sync, Cross-Device Search, Entitlements & Data Portability

**Feature Branch**: `006-ios-ipados-sync-and-data-portability`

**Created**: 2026-12-07

**Last Updated**: 2026-12-07

**Status**: Draft (Aligned with Constitution v1.1.0 & Accepted ADRs `0001`–`0005`)

**Input**: Roadmap `006-ios-ipados-sync-and-data-portability` (P0) — Deterministic iPhone/iPad delta sync (`GRDB.swift` <-> PlanetScale Postgres) for library state, queue order, highlights, notes, reading/listening `locator_id` progress, and history with conflict resolution preserving user notes; cross-device search; RevenueCat StoreKit 2 server-verified Pro entitlements with zero data loss on offline or subscription changes; open JSON/Markdown personal data export; verifiable permanent account and Zone B/C PostgreSQL & Cloudflare R2 erasure.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Deterministic iPhone & iPad Delta Sync with Note-Preserving Conflict Resolution (Priority: P1)

As a reader switching fluidly between iPhone (commuting, quick triage, audio listening) and iPad (long-form reading, Split View, highlighting, and note-taking), I want my library state (`Inbox`/`Queue`/`Archive`, queue order, pins, favorites, tags), highlights, notes, reading `locator_id` progress, listening `locator_id`/timestamp progress, and reading history to synchronize reliably and incrementally — even after extended offline edits on both devices — without ever silently losing a highlight or note.

**Why this priority**: Seamless multi-device continuity between iPhone and iPad is a core P0 promise of ReaderPod's native Apple experience; silent data loss or state drift destroys user trust immediately.

**Independent Test**: Sign into the same Clerk account on a real iPhone and iPad; put both devices in Airplane Mode; perform overlapping edits (triage items, reorder Queue, add tags, advance reading/listening progress, create overlapping highlights, and edit the same article/highlight note differently on both devices); reconnect both devices; verify deterministic convergence of library state, queue order, highlights, progress, and non-destructive preservation of both note edits.

**Acceptance Scenarios**:

1. **Given** an authenticated user signed in on both iPhone and iPad with network connectivity, **When** the user moves an item from `Inbox` to `Queue`, pins it, reorders the queue, creates a highlight with a note on `blk_v1_0012_a1b2c3d4`, and advances reading or TTS listening progress on iPhone, **Then** the iPad receives the incremental delta via monotonic `sync_cursor` pull and reflects the exact library state, queue order, highlight, note, and `locator_id` reading/listening position without requiring a full re-download.
2. **Given** both iPhone and iPad go offline and the user edits the **same** note differently on both devices against the same `base_version`, **When** both devices reconnect and push their outbox mutations, **Then** the server detects the version conflict and resolves it non-destructively by preserving **both** user-authored note bodies (deterministic merged conflict block with device/timestamp markers and `has_conflict: true` flag for one-tap cleanup) — zero user-written characters are silently discarded.
3. **Given** both devices go offline and create different or overlapping highlights on the same paragraph (`locator_id`), **When** both devices sync, **Then** all distinct highlights (keyed by client-generated UUID) are preserved without overwriting each other, and deletions are propagated via tombstones (`deleted_at`).
4. **Given** a device's delta sync is interrupted mid-batch by a network drop or app termination, **When** connectivity resumes, **Then** the client resumes idempotently using the same `mutation_id`s and last committed `sync_cursor` without duplicating mutations or skipping server deltas.
5. **Given** a device has been offline longer than the server's tombstone retention window (`cursor < min_valid_cursor`), **When** it attempts a delta pull, **Then** the server returns `resync_required: true` and the client performs a safe snapshot reconciliation that preserves any unpushed local outbox mutations before applying the authoritative snapshot.

---

### User Story 2 - Consistent Cross-Device Search (Offline FTS5 + Server Search) (Priority: P1)

As a reader accumulating hundreds of articles, transcripts, highlights, and notes across iPhone and iPad, I want to search by title, author, tag, full article/transcript text, highlight excerpt, or note text from the standalone Search tab (or iOS/iPadOS Spotlight) and receive consistent, accurate results across both devices whether online or offline.

**Why this priority**: Search is one of the 4 primary navigation entrypoints (Constitution Principle I) and is essential for retrieving saved knowledge and annotations across devices.

**Independent Test**: Save English and Chinese (`en` / `zh-Hans`) articles with highlights and notes on iPhone, sync to iPad, and execute identical queries across titles, authors, tags, body phrases, and note text on both devices — both online (including archived items not locally hydrated) and in Airplane Mode (all locally cached items). Verify identical top matches, snippet highlights, and direct jump to the matching `locator_id`.

**Acceptance Scenarios**:

1. **Given** an authenticated user with synced articles, transcripts, highlights, and notes across `Inbox`, `Queue`, and `Archive`, **When** they search in the native Search tab on iPhone or iPad while offline, **Then** `GRDB.swift` FTS5 returns ranked matches across locally cached titles, authors, tags, body/transcript text, highlights, and notes in under 150ms, and tapping a highlight/note match jumps directly to its `locator_id`.
2. **Given** the user is online and searches for an older archived item whose full text was evicted from the local device cache, **When** they execute the search query, **Then** the client merges local FTS5 results with server-side PlanetScale Postgres search (`GET /v1/search`, strictly scoped to the user's Zone B + authorized Zone C items) and deduplicates results by `library_item_id`.
3. **Given** a highlight or note is edited or deleted on iPhone and synced to iPad, **When** the user searches on iPad for the deleted text or new note text, **Then** the local FTS5 index and Spotlight (`CoreSpotlight`) index reflect the synced change automatically without manual re-indexing.

---

### User Story 3 - RevenueCat StoreKit 2 Server-Verified Pro Entitlements with Zero Data Loss (Priority: P1)

As a ReaderPod user upgrading to Pro, managing my subscription in the App Store, going offline on a flight, or canceling/downgrading to Free, I want my Pro entitlement to be verified authoritatively on the server via RevenueCat and StoreKit 2 across iPhone and iPad, while guaranteeing that offline states or subscription changes NEVER lock me out of or delete any of my saved articles, highlights, notes, or history.

**Why this priority**: Constitution Principle IV explicitly mandates server-side StoreKit 2 entitlement verification and zero data loss on offline or subscription changes; ADR 0003 locks RevenueCat as the monetization layer.

**Independent Test**: In a controlled StoreKit/Sandbox fixture, read the same signed-in account’s verified RevenueCat entitlement through the backend without a webhook receipt. An incompatible purchase environment, different account, or unavailable provider must not grant paid access. Check that subscription changes leave saved articles, highlights, notes, tags, and history readable, searchable, synced, and exportable.

**Acceptance Scenarios**:

1. **Given** the signed-in user has an active purchase verified by RevenueCat in the server’s selected environment, **When** a device checks or syncs its entitlement, **Then** the server returns that account’s Free, Plus or Pro status even if no webhook was ever delivered. Only Pro unlocks Pro-only actions and a provider failure reports temporary unavailability without changing stored data.
2. **Given** a Pro user enables Airplane Mode, **When** they open ReaderPod on iPhone or iPad, **Then** all locally cached articles, highlights, notes, and offline sync queueing remain 100% functional, and the client honors the cached signed entitlement state within the offline grace window without spurious downgrade banners.
3. **Given** a Pro user's subscription expires, is canceled, enters billing grace/retry, or is refunded, **When** the entitlement status transitions to `free` or `grace_period` on the server, **Then** ALL user-owned data (library items, highlights, notes, tags, history, locally cached articles, and data export) remains 100% accessible and intact; only new Pro-gated cloud actions (e.g., high-quota AI TTS/translation/Co-Reader requests) are restricted with clear, non-destructive messaging.
4. **Given** a client sends a spoofed or stale client-side `isPro` flag without a verified RevenueCat server entitlement, **When** requesting a Pro-gated backend endpoint, **Then** the server rejects the request based solely on PlanetScale Postgres authoritative entitlement state (`403 entitlement_required`).

---

### User Story 4 - Open JSON & Markdown Personal Data Export (Priority: P2)

As a user who owns my reading archive and annotations, I want to request a complete export of my personal data (library metadata, reading/listening history, RSS subscriptions, highlights, and notes) in documented open formats (JSON + human-readable Markdown + OPML) so I can back up or migrate my knowledge library at any time without vendor lock-in.

**Why this priority**: Constitution Principle IV requires user data portability; open JSON/Markdown exports build long-term trust with knowledge workers and satisfy regulatory portability expectations.

**Independent Test**: Request an export on an account populated with `Inbox`/`Queue`/`Archive` items, tags, reading/listening progress, highlights, notes, and RSS subscriptions; wait for async Cloudflare Workflow completion; download the ZIP archive via the time-limited signed R2 URL; validate `manifest.json`, `library.json`, `annotations.json`, `subscriptions.opml`, and per-article Markdown files against schema and checksums, and verify the signed URL expires and R2 object is cleaned up after TTL.

**Acceptance Scenarios**:

1. **Given** an authenticated user requests a personal data export from iPhone or iPad Settings, **When** `POST /v1/portability/exports` is accepted, **Then** the backend enqueues an idempotent Cloudflare Workflow export job that packages Zone B library metadata, reading/listening progress & history, highlights, notes (bound to `locator_id` and canonical URL), and RSS subscriptions into a structured ZIP (`manifest.json`, `library.json`, `annotations.json`, `subscriptions.json`, `subscriptions.opml`, and `markdown/*.md`) stored under `exports/<user_id>/<job_id>.zip` in Cloudflare R2.
2. **Given** the export job completes, **When** the user polls status or taps the optional Cloudflare Email Sending notification link, **Then** the API returns a short-lived signed R2 download URL (15-minute URL expiry; 24-hour R2 artifact TTL) and SHA-256 checksum, and the user can save or share the ZIP via the native iOS/iPadOS share sheet (`UIActivityViewController` / SwiftUI `ShareLink`).
3. **Given** a user has paywalled/private items in Zone C, **When** the export runs, **Then** the archive includes all user-owned metadata, highlights, quoted excerpts, and notes without leaking other tenants' data or redistributing unauthorized third-party publisher full text outside permitted personal notes/excerpts.

---

### User Story 5 - Verifiable Permanent Account & Zone B/C Erasure (Priority: P2)

As a user exercising my right to leave ReaderPod, I want to permanently delete my account and all personal data — with verifiable confirmation that every Zone B library/sync/annotation row in PlanetScale Postgres, every Zone C private artifact in PostgreSQL and Cloudflare R2, my Clerk authentication identity, and my local device databases are completely purged.

**Shipped iOS client behavior (#610):** ReaderPod requests permanent erasure through the backend once. Only a completed receipt confirming the Clerk identity was deleted authorizes the local completion UI; the app does not issue a second Clerk user deletion. Local sign-out and erasure apply to the deleted account, not another account selected while that request was pending.

**Why this priority**: Constitution Principle IV makes verifiable permanent deletion of Zone B/C personal data and R2 artifacts non-negotiable; orphaned R2 objects or lingering database rows are a critical privacy compliance failure.

**Independent Test**: Create a test account populated with Zone B rows (library items, highlights, notes, history, subscriptions, sync logs, export artifacts) and Zone C private full-text/transcript/audio objects in PlanetScale Postgres and Cloudflare R2; execute the two-step confirmed erasure flow; verify the Cloudflare Workflow completes with an erasure receipt, confirm 0 remaining PostgreSQL rows across all user-scoped tables, confirm 0 remaining R2 objects under `private/<user_id>/` and `exports/<user_id>/`, confirm Clerk user deletion, and verify the iOS/iPadOS client wipes its local `GRDB.swift` App Group DB and Spotlight index.

**Acceptance Scenarios**:

1. **Given** an authenticated user initiates permanent account deletion in Settings, **When** they complete explicit re-authentication/confirmation (typing confirmation phrase or Clerk recent-auth step-up) and submit `POST /v1/account/erasure-requests`, **Then** the account is immediately marked `erasure_pending`, all active API tokens for that user are rejected (`401 account_erased`), and a durable Cloudflare Workflow erasure job is triggered.
2. **Given** the erasure workflow executes, **When** it purges user data, **Then** it atomically deletes all Zone B PostgreSQL rows, all Zone C private PostgreSQL rows (`owner_user_id = user_id`), all Cloudflare R2 objects under `private/<user_id>/` and `exports/<user_id>/` (with a post-delete R2 prefix verification scan confirming 0 objects remain), and deletes the external Clerk user record — recording a non-PII `ErasureAuditReceipt` (`erasure_receipt_id`, `user_id_sha256`, `pg_tables_purged`, `r2_objects_deleted`, `r2_verified_empty`, `clerk_deleted`, `completed_at`).
3. **Given** any step in the erasure workflow encounters a transient failure (e.g., R2 or Clerk rate limit), **When** Cloudflare Workflows retries with exponential backoff, **Then** every purge step is idempotent and resumes safely until `r2_verified_empty = true` and `clerk_deleted = true`, never marking the erasure `completed` while orphaned Zone C R2 objects remain.
4. **Given** the user's iPhone and iPad were signed into the erased account, **When** either device receives `401 account_erased` (or initiates deletion locally), **Then** it immediately signs out, wipes the local `GRDB.swift` App Group database, clears downloaded media caches, and deletes all ReaderPod entries from `CoreSpotlight`.

---

### Edge Cases

- **Clock Skew Between iPhone and iPad**: A device with a drifted system clock pushes offline mutations. Server assigns authoritative monotonic `server_seq` (`BIGSERIAL`) and clamps extreme future client timestamps against server receipt time when evaluating LWW tie-breakers, while always preserving conflicting note bodies regardless of clock skew.
- **Duplicate / Retried Webhook Delivery from RevenueCat**: RevenueCat delivers the same renewal/cancellation webhook multiple times or out of order. Backend deduplicates by `revenuecat_event_id` and compares `event_timestamp_ms` before mutating entitlement state so stale out-of-order webhooks never overwrite newer renewals.
- **Concurrent Export and Account Erasure**: User starts a data export and then immediately triggers account deletion. Erasure cancels/invalidates any in-flight export job and purges `exports/<user_id>/` so no orphaned export ZIP remains in R2.
- **Share Extension + Main App Concurrent Sync**: User saves a URL from the iOS Share Extension while the main app is running a background delta sync. `GRDB.swift` SQLite WAL mode in the shared App Group container serializes writes cleanly without `SQLITE_BUSY` data loss; `pending_import_queue` and `sync_outbox` flush independently with idempotency keys.
- **Deleted Article Still Referenced by Offline Highlight**: User deletes/archives an item on iPhone while adding a highlight to it offline on iPad. On sync, the highlight is preserved or resurfaces the item cleanly (note/highlight creation un-deletes soft-deleted `LibraryItem` or attaches safely) rather than failing with a foreign-key violation.
- **Zone A Public Data Untouched by Erasure**: Account deletion MUST purge 100% of Zone B and Zone C (`owner_user_id = user_id`) records while leaving shared Zone A public catalog `CanonicalArticle` records intact for other users (with zero PII references back to the deleted user).

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (Monotonic Delta Sync Protocol)**: System MUST provide incremental bidirectional delta sync (`POST /v1/sync/push`, `GET /v1/sync/pull`) between local `GRDB.swift` (iOS/iPadOS) and PlanetScale Postgres using a server-assigned monotonic `sync_cursor` (`BIGINT`), per-mutation client `mutation_id` idempotency keys, and `device_id` provenance across `LibraryItem` (state, `queue_order`, `is_pinned`, `is_favorite`, `tags`, `note`), `Highlight`, `Note`, `ReadingProgress`, `ListeningProgress`, and `HistoryEvent`. These are the only delta-sync paths, with `GET /v1/sync/snapshot` for cursor recovery.
- **FR-002 (Deterministic Note-Preserving Conflict Resolution)**: System MUST resolve concurrent offline mutations deterministically without ever silently dropping user-authored notes or highlights:
  - `Note` conflicts against a stale `base_version` MUST preserve both versions via a deterministic non-destructive conflict merge (`has_conflict: true` + `conflict_resolved_at`) surfaced in the UI.
  - `Highlight` records are UUID-keyed and additive; overlapping highlights coexist and deletions propagate via tombstones (`deleted_at`).
  - `Tags` MUST merge using tombstone-aware set semantics (add-wins on concurrent add/remove).
  - Scalar `LibraryItem` fields (`state`, `is_pinned`, `is_favorite`, `queue_order`) MUST resolve via deterministic field-level LWW `(clamped_client_ts, device_id)`.
  - `ReadingProgress` and `ListeningProgress` MUST preserve exact `locator_id` (`blk_v1_*` / `trn_v1_*`) and audio millisecond position, preventing stale background flushes from regressing active sessions while honoring explicit user seeks.
- **FR-003 (Offline Outbox, Resumability & Snapshot Fallback)**: Apple client MUST persist all local mutations in a durable `GRDB.swift` `sync_outbox` inside the shared App Group WAL database, flush automatically on reconnect/foreground/background refresh with bounded batching and exponential backoff, and support safe `resync_required` snapshot reconciliation when a device's cursor precedes the server's tombstone retention watermark (`min_valid_cursor`).
- **FR-004 (Cross-Device Search Convergence)**: System MUST provide unified search across titles, authors, tags, full cached article/transcript text, highlights, and notes via local `GRDB.swift` FTS5 (offline-first, including `en` and `zh-Hans` tokenization) merged with server-side PlanetScale Postgres search (`GET /v1/search`, strictly tenant-scoped to Zone B + authorized Zone C) for non-hydrated items, plus automatic `CoreSpotlight` index updates on sync.
- **FR-005 (Server-Verified RevenueCat StoreKit 2 Entitlements)**: The gateway reads the already-authenticated Clerk subject’s current subscriptions with RevenueCat v2 (read-only, no automatic billing-customer creation) and forwards it over the existing trusted service boundary to Django. The account’s entitlement reads and Pro-gated cloud actions use that verification, not client assertions, a dormant webhook projection, or the app’s local subscription state. Production accepts production purchase evidence; sandbox is only an explicit server-side test setting. Before explicit activation, existing behavior is unchanged; that deployment has not enabled RevenueCat synchronization. After activation, a missing read-only key or temporary verification failure never re-enables the old projection, grants paid access, or downgrades stored data.
- **FR-006 (Zero Data Loss on Offline or Subscription Transitions)**: Offline states, subscription cancellations, expirations, billing grace periods, or refunds MUST NEVER delete, hide, or block reading, searching, syncing, or exporting of any user-owned library items, highlights, notes, tags, history, or locally cached content.
- **FR-007 (Open Personal Data Export)**: System MUST allow authenticated users to trigger an async personal data export (`POST /v1/portability/exports`) executed via Cloudflare Workflows that generates a verifiable ZIP archive (`manifest.json`, `library.json`, `annotations.json`, `subscriptions.json`, `subscriptions.opml`, and per-item `markdown/*.md`) stored in R2 (`exports/<user_id>/<job_id>.zip`), delivered via a short-lived signed download URL (15-minute expiry) with SHA-256 integrity hash, automatic 24-hour R2 lifecycle cleanup, and optional Cloudflare Email Sending readiness notification.
- **FR-008 (Verifiable Permanent Account & Zone B/C Erasure)**: System MUST provide a re-authenticated two-step permanent account deletion workflow (`POST /v1/account/erasure-requests`, `GET /v1/account/erasure-requests/{job_id}`) executed via durable Cloudflare Workflows that atomically purges all Zone B and Zone C (`owner_user_id = user_id`) PostgreSQL rows, deletes all R2 objects under `private/<user_id>/` and `exports/<user_id>/` followed by a mandatory empty-prefix verification pass, deletes the Clerk user account, emits a non-PII `ErasureAuditReceipt`, and triggers local `GRDB.swift` + `CoreSpotlight` + cache wipe on iOS/iPadOS devices.
- **FR-009 (Three-Zone Tenant Isolation & Security)**: Every sync, search, entitlement, export, and erasure endpoint MUST enforce Clerk Bearer JWT verification (except the RevenueCat webhook, which verifies its dedicated signed Bearer webhook secret), strict `user_id` row-level scoping, rate limiting, and zero cross-tenant reads or mutations.
- **FR-010 (Observability & PostHog Telemetry)**: System MUST emit structured PostHog telemetry (ADR 0003) for sync batch latency, conflict rates, tombstone resync events, entitlement webhook lag, export generation time/size, and erasure verification outcomes — without logging PII, note bodies, or private article content.

- **FR-011 (Native Account Setup Receipt, #307)**: For initial online setup of the signed-in native library, `POST /v1/users/session/initialize` MUST verify a genuine non-delegated Clerk session, the new Django setup capability, and the exact paired Django artifact whenever that mode is configured. The ordinary deploy has neither artifact pin, while partial or mismatched pins MUST fail. The route MUST accept only the empty setup request, and return the private `readerpod-account-v1` readiness receipt only for an existing or safely initialized account. The action MUST be idempotent and MUST NOT recreate a known erased identity or assume that a missing identity is new when older erased records cannot be attributed. This receipt does not certify issuer deletion, billing, Apple signing, or production deployment.
- **FR-012 (Production Clerk Instance Isolation, #397)**: Production ReaderPod MUST use one exact production Clerk issuer and its same-instance JWKS in the native Release app, edge verifier, and Django verifier. Production MUST deny development-issued sessions; never disable the issuer pin, treat a shared email as account ownership, or relink existing accounts as part of the cut. Keep production Google, native Apple, and email-code sign-in available; separately verify each during the authorized internal test, including native Apple returning to the expected account, not a duplicated or exposed library. A development build pointed at the production Worker (including its workers.dev alias) is not an independent development service. (#397.)

- **FR-013 (Product Owner Admission, #307)**: Product requests MUST have a verified active ReaderPod account before any product read, cached response, or provider call. Ordinary product traffic MUST NOT create accounts. The private Edge admission check and direct Django access MUST consult the same existing-authority record and deny held or removed owners; they MUST NOT perform erasure or certify issuer deletion. A verified session does not waive the resource's existing owner/entitlement check. Public support, privacy, health and auth entry, independently authenticated services, and erasure-receipt lookup keep their established authority. See [ADR-0307](../../docs/adr/ADR-0307-signed-in-product-access.md).

### Key Entities

- **SyncDevice**: Registered Apple client device (`id`, `user_id`, `device_id`, `platform`: `ios|ipados`, `app_version`, `last_synced_cursor`, `last_seen_at`).
- **SyncChangeLog**: Append-only monotonic delta log in PlanetScale Postgres (`seq` BIGSERIAL PK, `user_id`, `entity_type`: `library_item|highlight|note|reading_progress|listening_progress|history_event`, `entity_id`, `operation`: `upsert|delete`, `version`, `payload_json`, `origin_device_id`, `mutation_id`, `created_at`).
- **Highlight**: User-owned annotation (`id` UUID PK, `user_id`, `library_item_id`, `article_id`, `locator_id`, `start_offset`, `end_offset`, `quoted_text`, `color`, `version`, `created_at`, `updated_at`, `deleted_at`).
- **Note**: User-owned note attached to a `LibraryItem` or `Highlight` (`id` UUID PK, `user_id`, `library_item_id`, `highlight_id` NULLABLE, `body`, `version`, `has_conflict`, `conflict_merged_at`, `created_at`, `updated_at`, `deleted_at`).
- **ListeningProgress**: User-owned audio playback state (`id`, `user_id`, `library_item_id`, `locator_id`, `audio_language`, `audio_position_ms`, `playback_rate`, `explicit_seek_at`, `updated_at`).
- **ReadingHistoryEvent**: Private observation (id, user_id, optional library_item_id, optional verified_article_id, event_type, locator_id, duration_seconds, occurred_at). Only verified work-backed reading enters Recently read.
- **UserEntitlement**: Historical webhook projection, not an authorization source (`user_id` PK, `tier`: `free|pro`, `status`: `active|grace_period|billing_retry|expired|revoked`, `revenuecat_app_user_id`, `product_id`, `store`: `app_store`, `expires_at`, `last_event_id`, `last_event_timestamp_ms`, `updated_at`).
- **ExportJob**: Async personal data export record (`id` UUID PK, `user_id`, `idempotency_key`, `format`: `zip_json_markdown`, `status`: `queued|running|ready|expired|failed`, `r2_object_key`, `file_size_bytes`, `sha256_checksum`, `expires_at`, `created_at`, `completed_at`).
- **ErasureRequest & ErasureAuditReceipt**: Two-step deletion job (`id` UUID PK, `user_id_sha256`, `status`: `pending|purging_pg|purging_r2|verifying_r2|deleting_clerk|completed|failed`, `pg_rows_deleted_json`, `r2_objects_deleted`, `r2_verified_empty`, `clerk_deleted`, `requested_at`, `completed_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Deterministic Multi-Device Convergence)**: Across real iPhone + iPad end-to-end sync scenarios (including simultaneous offline edits to library state, queue order, tags, reading/listening `locator_id`, overlapping highlights, and conflicting notes), 100% of runs converge to identical state on both devices with 0 lost highlights and 0 silently lost note characters.
- **SC-002 (Sync Idempotency & Interruption Resilience)**: Replaying the same `mutation_id` batch N times or interrupting delta sync mid-flight produces 0 duplicate highlights/notes/history events and 0 skipped deltas upon reconnection.
- **SC-003 (Cross-Device Search Parity)**: Identical queries across `en` and `zh-Hans` titles, authors, tags, body text, highlights, and notes return consistent results across iPhone and iPad; local offline FTS5 search baselines are measured and verified under 150ms p95 on a 500-article local library.
- **SC-004 (Entitlement Integrity & Zero Data Loss)**: 100% of Pro-gated backend requests enforce PlanetScale Postgres RevenueCat state (0 client-flag bypasses); 100% of user library items, highlights, notes, tags, history, and export capabilities remain intact across Airplane Mode, expiration, cancellation, and refund transitions.
- **SC-005 (Complete Open Data Export)**: Exported ZIP archives pass schema and SHA-256 validation, contain 100% of the user's Zone B library items, highlights, notes (`locator_id` preserved), reading/listening progress, and RSS OPML, and expire automatically from R2 within 24 hours.
- **SC-006 (Verifiable Complete Erasure)**: Post-erasure audit checks confirm 0 remaining PostgreSQL rows across all Zone B/Zone C user tables, 0 remaining R2 objects under `private/<user_id>/` and `exports/<user_id>/`, Clerk user deletion confirmed, Zone A public catalog intact, and local iOS/iPadOS `GRDB.swift` + `CoreSpotlight` wiped clean.
  - **First-party application-storage verification (#336)**: Isolated synthetic multi-account verification covers private translations (`TranslationArtifact`, `TranslationSegment`, `TranslationJob`, `TranslationQuotaLedger`, `UserLanguagePreference`, and R2 `.json`/`.md`/`.sidecar.json`), private PDF/EPUB/audio binaries, library/sync rows, and export ZIPs, failing closed (rolling back PG) if any owner storage key remains, while leaving peer accounts, Zone A public catalog/translations, and unattributable historical shared cache entries untouched.
  - **Release hold (#336)**: First-party storage verification is NOT evidence of Clerk deletion, Sign in with Apple token revocation (TN3194), or third-party processor zero retention (see `account-erasure-verification.md`). Until the end-to-end IdP-backed workflow and signed iOS release are verified, `POST /v1/sync/account/erasure-requests` and `GET /v1/sync/account/erasure-requests/{job_id}` require an authenticated existing account, never auto-provision missing profiles, return non-cacheable `503` (`Cache-Control: private, no-store`, `Vary: Authorization`), perform no deletion, and never fabricate or reissue unverified completion receipts. The end-to-end App Store 5.1.1(v) release criterion above remains open.

## Assumptions

- `001-article-import-and-library` establishes `User`, `CanonicalArticle`, `LibraryItem`, `FeedSubscription`, `GRDB.swift` App Group WAL database, and Clerk JWKS verification.
- `004-native-reader-audio-and-locator` establishes `Highlight`, `Note`, and TTS/audio `locator_id` playback semantics that this spec synchronizes across devices.
- macOS sync validation is explicitly out of scope for `006` and deferred to a separate post-MVP native macOS spec (Constitution Principle II).
- Multi-user collaborative editing or shared highlight folders are out of scope for P0.

## Joined reading lifecycle

A signed-in reader must recover the latest genuine visits on another device, including unsaved articles. A glance, automatic scroll, manual read flag and unverified old event are not visits. Re-reading moves recency; a retry does not.

Acceptance: order newest observation first, one row per work. No data for another reader or guest. Do not send pending work under a replacement login. Delta replay and fresh snapshot must agree with the authoritative save. If a previous page is no longer valid, require a fresh first page.

### Restore and purchase-environment isolation (#602)

A production install may only present a paid plan or renewal from a RevenueCat-verified entitlement active in its own store environment for the signed-in ReaderPod account. A sandbox entitlement must not become a production purchase. Conversely, TestFlight must retain its own sandbox purchases. The renewal date and period type belong to the selected plan, not a different active entitlement, and are independent of ReaderPod’s complimentary trial.

## Account onboarding (#602)

A signed-in returning ReaderPod owner on a new device skips setup; newly enrolled users are offered setup. Missing/failed cloud responses never classify an owner as new. Completion belongs to the current account, not the device or subscription.

- FR-006 offline reading still applies: only a prior cloud-completed receipt for this same still-active account, session and API environment may restore already-downloaded reading without connectivity. A different/expired session, a cloud denial, or required setup never borrows that receipt. Reconnect rechecks the cloud.
