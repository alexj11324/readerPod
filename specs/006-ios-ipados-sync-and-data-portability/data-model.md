# Data Model: iPhone/iPad Delta Sync, Cross-Device Search, Entitlements & Data Portability

**Feature**: `006-ios-ipados-sync-and-data-portability` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (1) ──┬──< (N) SyncDevice
           ├──< (N) SyncChangeLog (monotonic BIGSERIAL seq)
           ├──< (N) LibraryItem (from 001) ──┬──< (N) Highlight (1) ──< (0..N) Note
           │                                 ├──< (N) Note (article-level)
           │                                 ├──< (0..1) ListeningProgress
           │                                 └──< (N) ReadingHistoryEvent
           ├──< (1) UserEntitlement (1) ──< (N) EntitlementWebhookEvent
           ├──< (N) ExportJob ──> R2: exports/<user_id>/<job_id>.zip
           └──< (0..1) ErasureRequest ──> ErasureAuditReceipt (non-PII)
```

## 2. PlanetScale for Postgres Entities (Zone B & Audit)

### `SyncDevice` (`sync_device` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | FK -> `User`, NOT NULL, INDEX | Tenant isolation |
| `device_id` | `VARCHAR(128)` | NOT NULL | Stable per-install vendor UUID |
| `platform` | `VARCHAR(16)` | `ios` \| `ipados` | |
| `device_name` | `VARCHAR(128)` | NULL | Redacted display label for conflict markers (e.g., `iPhone`, `iPad`) |
| `app_version` | `VARCHAR(32)` | NOT NULL | |
| `last_synced_cursor` | `BIGINT` | Default `0` | Last acknowledged `SyncChangeLog.seq` |
| `last_seen_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (user_id, device_id)`.

### `SyncChangeLog` (`sync_change_log` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `seq` | `BIGSERIAL` | PK | Strictly monotonic server cursor |
| `user_id` | `UUID` | NOT NULL, INDEX | Partitioned query key `(user_id, seq)` |
| `entity_type` | `VARCHAR(32)` | NOT NULL | `library_item` \| `highlight` \| `note` \| `reading_progress` \| `listening_progress` \| `history_event` |
| `entity_id` | `UUID` | NOT NULL | Target record UUID |
| `operation` | `VARCHAR(16)` | `upsert` \| `delete` | Tombstones retained >= 30 days |
| `entity_version` | `INTEGER` | NOT NULL | Post-mutation optimistic version |
| `payload_json` | `JSONB` | NOT NULL | Canonical serialized snapshot of entity (or tombstone metadata) |
| `origin_device_id` | `VARCHAR(128)` | NOT NULL | Originating device |
| `mutation_id` | `UUID` | NOT NULL | Client-generated idempotency UUID |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | Server commit timestamp |

**Indexes & Constraints**:
- `UNIQUE (user_id, mutation_id)` — guarantees idempotent push replay.
- Composite index `(user_id, seq ASC)` for fast paginated delta pulls.
- Tombstone retention watermark `min_valid_cursor` computed from 30-day retention window; cursors older than `min_valid_cursor` trigger `resync_required: true`.

### `Highlight` (`sync_highlight` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Client-generated UUID (additive, offline-safe) |
| `user_id` | `UUID` | NOT NULL, INDEX | Tenant isolation |
| `library_item_id` | `UUID` | FK -> `LibraryItem`, NOT NULL | |
| `article_id` | `UUID` | FK -> `CanonicalArticle`, NOT NULL | |
| `locator_id` | `VARCHAR(48)` | NOT NULL, INDEX | Deterministic `blk_v1_*` or `trn_v1_*` |
| `start_offset` | `INTEGER` | NOT NULL, `>= 0` | UTF-16/Unicode scalar start offset in `plain_text` |
| `end_offset` | `INTEGER` | NOT NULL, `> start_offset` | End offset in `plain_text` |
| `quoted_text` | `TEXT` | NOT NULL | Snapshot of highlighted substring for export & search |
| `color` | `VARCHAR(24)` | Default `'yellow'` | `yellow` \| `blue` \| `green` \| `pink` \| `purple` |
| `version` | `INTEGER` | Default `1` | Optimistic concurrency version |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |
| `deleted_at` | `TIMESTAMPTZ` | NULL | Soft-delete tombstone for sync propagation |

### `Note` (`sync_note` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Client-generated UUID |
| `user_id` | `UUID` | NOT NULL, INDEX | Tenant isolation |
| `library_item_id` | `UUID` | FK -> `LibraryItem`, NOT NULL | |
| `highlight_id` | `UUID` | FK -> `Highlight`, NULL | NULL for article-level note; set for highlight-bound note |
| `locator_id` | `VARCHAR(48)` | NULL | Inherited from highlight or anchored block |
| `body` | `TEXT` | NOT NULL | Markdown/plain user-authored note text |
| `version` | `INTEGER` | Default `1` | Incremented on every write/merge |
| `has_conflict` | `BOOLEAN` | Default `false` | Set `true` when non-destructive conflict merge occurs |
| `conflict_merged_at` | `TIMESTAMPTZ` | NULL | Timestamp of last automated conflict preservation |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |
| `deleted_at` | `TIMESTAMPTZ` | NULL | Tombstone |

### `ListeningProgress` (`sync_listening_progress` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | |
| `library_item_id` | `UUID` | FK -> `LibraryItem`, NOT NULL | |
| `locator_id` | `VARCHAR(48)` | NOT NULL | Synchronized `blk_v1_*` or `trn_v1_*` |
| `audio_language` | `VARCHAR(16)` | NOT NULL | BCP-47 tag (e.g., `en`, `zh-Hans`) |
| `audio_position_ms` | `INTEGER` | NOT NULL, `>= 0` | Playback offset in milliseconds |
| `playback_rate` | `FLOAT` | Default `1.0` | `0.5`..`3.0` |
| `is_explicit_seek` | `BOOLEAN` | Default `false` | Honors intentional user rewind over stale background flush |
| `version` | `INTEGER` | Default `1` | |
| `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (user_id, library_item_id)`.

### `ReadingHistoryEvent` (`sync_reading_history_event` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Client-generated UUID (append-only, idempotent) |
| `user_id` | `UUID` | NOT NULL, INDEX | |
| library_item_id | UUID | FK → LibraryItem, NULL | Require exact save when saved. No synthetic record for unsaved public work. |
| verified_article_id | UUID | FK → CanonicalArticle, NULL | Positively verified current work. Legacy rows remain NULL. |
| `event_type` | `VARCHAR(24)` | NOT NULL | `opened` \| `read_session` \| `completed` \| `listened_session` |
| `locator_id` | `VARCHAR(48)` | NULL | Position at session end |
| `duration_seconds` | `INTEGER` | Default `0` | |
| `occurred_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | |

### `UserEntitlement` & `EntitlementWebhookEvent` (`accounts_user_entitlement`, `accounts_entitlement_webhook_event`)
- `UserEntitlement`: `user_id` (UUID PK, FK -> `User`), `tier` (`free` \| `pro`), `status` (`active` \| `grace_period` \| `billing_retry` \| `expired` \| `revoked`), `revenuecat_app_user_id` (VARCHAR 128, UNIQUE), `product_id` (VARCHAR 128, NULL), `store` (`app_store` \| `promotional` \| `none`), `expires_at` (TIMESTAMPTZ NULL), `grace_period_expires_at` (TIMESTAMPTZ NULL), `last_event_id` (VARCHAR 128), `last_event_timestamp_ms` (BIGINT Default 0), `updated_at`.
- `EntitlementWebhookEvent`: `event_id` (VARCHAR 128 PK — idempotency guard), `user_id` (UUID NULL), `event_type` (VARCHAR 64), `event_timestamp_ms` (BIGINT), `processed_status` (`applied` \| `ignored_stale` \| `ignored_duplicate` \| `failed`), `received_at`.

### `ExportJob` (`portability_export_job` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | |
| `idempotency_key` | `VARCHAR(128)` | NOT NULL | `UNIQUE (user_id, idempotency_key)` |
| `format` | `VARCHAR(32)` | Default `'zip_json_markdown'` | |
| `include_markdown` | `BOOLEAN` | Default `true` | |
| `status` | `VARCHAR(24)` | NOT NULL | `queued` \| `running` \| `ready` \| `expired` \| `failed` |
| `r2_object_key` | `TEXT` | NULL | `exports/<user_id>/<job_id>.zip` |
| `file_size_bytes` | `BIGINT` | NULL | |
| `sha256_checksum` | `CHAR(64)` | NULL | Integrity verification |
| `expires_at` | `TIMESTAMPTZ` | NULL | 24h after `completed_at` |
| `created_at` / `completed_at` | `TIMESTAMPTZ` | | |

### `ErasureRequest` & `ErasureAuditReceipt` (`accounts_erasure_request`, `accounts_erasure_audit_receipt`)
- `ErasureRequest` (deleted/anonymized upon completion): `id` (UUID PK), `user_id` (UUID UNIQUE), `clerk_user_id` (VARCHAR 128), `status` (`pending` \| `purging_pg` \| `purging_r2` \| `verifying_r2` \| `deleting_clerk` \| `completed` \| `failed`), `workflow_instance_id` (VARCHAR 128), `requested_at`, `updated_at`.
- `ErasureAuditReceipt` (retained non-PII compliance proof): `receipt_id` (UUID PK), `erasure_request_id` (UUID UNIQUE), `user_id_sha256` (CHAR 64 — salted/hashed non-reversible identifier), `pg_rows_deleted_json` (JSONB counts per table), `r2_objects_deleted` (INTEGER), `r2_verified_empty` (BOOLEAN), `clerk_deleted` (BOOLEAN), `completed_at` (TIMESTAMPTZ).

## 3. Cloudflare R2 Object Layout & Lifecycle

| Prefix | Zone | Retention / Erasure Rule |
| :--- | :--- | :--- |
| `public-catalog/<article_id>/...` | Zone A | Shared public catalog; NEVER deleted by single-user erasure |
| `private/<user_id>/...` | Zone C | Private/authorized full text, transcripts, TTS audio; 100% deleted + verified empty on erasure |
| `exports/<user_id>/<job_id>.zip` | Zone B/C Export | 24-hour R2 lifecycle rule; immediately deleted + verified empty on erasure |

## 4. Local iOS/iPadOS Schema Extensions (`GRDB.swift` App Group SQLite WAL)

Extends `001`'s `GRDB.swift` database with:
- `local_highlights` (mirrors `Highlight`, indexed by `(library_item_id, locator_id)`)
- `local_notes` (mirrors `Note`, including `version`, `has_conflict`, `deleted_at`)
- `local_listening_progress` (mirrors `ListeningProgress`, unique on `library_item_id`)
- `local_reading_history` (mirrors `ReadingHistoryEvent`)
- `sync_outbox` (`mutation_id` PK, `entity_type`, `entity_id`, `operation`, `base_version`, `payload_json`, `client_ts`, `retry_count`, `last_error`, `created_at`)
- `sync_state` (singleton row: `device_id`, `last_synced_cursor`, `last_sync_at`, `resync_in_progress`, `cached_entitlement_tier`, `cached_entitlement_status`, `cached_entitlement_expires_at`, `cached_entitlement_verified_at`)
- `local_search_fts` (FTS5 virtual table extended with `highlight_quotes` and `note_bodies` columns, kept synchronized via GRDB triggers/observers)

## 5. Conflict Resolution Matrix

| Entity / Field | Concurrent Offline Rule | Data Loss Risk |
| :--- | :--- | :--- |
| `Note.body` | Non-destructive conflict merge (`server + divider + client`, `has_conflict = true`) when `base_version < server.version` and text differs | Zero text loss |
| `Highlight` | Additive by client UUID; overlapping ranges coexist; `deleted_at` tombstone | Zero highlight loss |
| `LibraryItem.tags` | Tombstone-aware set union (add-wins on concurrent add/remove) | Zero unintended tag drop |
| `LibraryItem.state`, `is_pinned`, `is_favorite`, `queue_order` | Field-level LWW using `(clamped_client_ts, device_id)` | Deterministic convergence |
| ReadingProgress | Strictly newer non-future observation and current revision. Seek may move back, not reset completion. | Reconcile stale or ambiguous commands |
| `ListeningProgress` | Explicit seek (`is_explicit_seek: true`) wins by timestamp; otherwise furthest progress wins for active sessions | No stale regression |
| ReadingHistoryEvent | Append once by session UUID. Retry never updates observation time. | Unverified legacy events cannot supply verified chronology |

## Joined reading lifecycle

Only verified sessions populate recent_read. Use the latest occurrence then UUID descending per work, scoped to one owner. Bind continuation to the private stream revision and an opaque preceding event boundary; a shifted prefix returns 409. A null save is JSON null, not a literal string. Existing deletion cascades remain unchanged. Archive is not deletion. The local outbox retains its originating owner and stable identities across retries.
