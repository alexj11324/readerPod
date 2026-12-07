# Data Model: Multi-Source Content Import & Unified Reading Library

**Feature**: `001-article-import-and-library` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (clerk_user_id) (1) ────< (N) LibraryItem (N) >──── (1) CanonicalArticle (1) ──┬──< (N) ContentBlock (R2 JSON)
  │                                                                                  └──< (0..N) TranscriptDocument (R2 JSON)
  ├──────────────────────────< (N) ImportJob
  └──────────────────────────< (N) FeedSubscription (N) >──── (1) FeedSource (1) ────< (N) FeedEntry
```

## 2. Core Entities (PlanetScale for Postgres + Cloudflare R2)

### `User` (PostgreSQL: `accounts_user`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Internal immutable user ID (decoupled from auth vendor) |
| `clerk_user_id` | `VARCHAR(128)` | UNIQUE, NOT NULL | Mapped from verified Clerk JWT `sub` claim (`ADR 0003`) |
| `email` | `VARCHAR(255)` | NULL, INDEX | Synced from Clerk profile |
| `preferred_read_lang` | `VARCHAR(16)` | Default `'zh-Hans'` | Language-agnostic BCP-47 preference |
| `preferred_audio_lang` | `VARCHAR(16)` | Default `'zh-Hans'` | |
| `pro_entitlement_active` | `BOOLEAN` | Default `false` | Synced via RevenueCat webhook |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

### `CanonicalArticle` (PostgreSQL: `library_canonical_article`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Immutable internal identifier |
| `source_type` | `VARCHAR(24)` | NOT NULL | `web` \| `x_post` \| `x_article` \| `wechat` \| `youtube` \| `podcast` |
| `canonical_url` | `TEXT` | NOT NULL, INDEX | Redirect-resolved, tracking-stripped URL |
| `url_hash` | `CHAR(64)` | NOT NULL, INDEX | SHA-256 of `canonical_url` |
| `external_media_id` | `VARCHAR(128)` | NULL, INDEX | Normalized YouTube video ID or Podcast episode GUID |
| `visibility_zone` | `VARCHAR(16)` | `public` \| `private` | Zone A (`public`) vs. Zone C (`private`) |
| `owner_user_id` | `UUID` | NULL if `public`, NOT NULL if `private` | Enforces tenant isolation for Zone C items |
| `source_domain` | `VARCHAR(255)` | NOT NULL | e.g., `paulgraham.com`, `mp.weixin.qq.com`, `x.com` |
| `title` | `TEXT` | NOT NULL | Original-language title |
| `authors` | `JSONB` | Default `[]` | Array of `{ "name": string, "url"?: string }` |
| `published_at` | `TIMESTAMPTZ` | NULL | Parsed publish date if available |
| `detected_language` | `VARCHAR(16)` | NOT NULL | BCP-47 tag (e.g., `en`, `zh-Hans`, `ja`) |
| `content_version` | `INTEGER` | Default `1` | Incremented on re-extraction |
| `access_state` | `VARCHAR(24)` | NOT NULL | `public_full` \| `authorized_full` \| `paywall_preview` \| `partial_extraction` \| `fetch_failed` \| `unsupported_format` |
| `fallback_reason` | `VARCHAR(64)` | NULL | `paywall_401_403` \| `http200_incomplete` \| `unsupported_mime` \| `parse_failed` \| `timeout` |
| `r2_content_key` | `TEXT` | NULL | `public-catalog/<id>/v<n>.json` or `private/<user_id>/<id>/v<n>.json` |
| `word_count` | `INTEGER` | Default `0` | Supports reading time estimation |
| `duration_seconds` | `INTEGER` | NULL | For YouTube / Podcast sources |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | Audit timestamps |

**Uniqueness Constraints**:
- Partial unique index on `(url_hash)` WHERE `visibility_zone = 'public'`
- Partial unique index on `(owner_user_id, url_hash)` WHERE `visibility_zone = 'private'`

### `ContentBlock` (R2 Canonical JSON Payload, Schema `v1`)
Stored as immutable versioned JSON in Cloudflare R2 (`r2_content_key`) and mirrored into the local iOS/iPadOS `GRDB.swift` offline cache:
```json
{
  "schema_version": 1,
  "article_id": "uuid",
  "content_version": 1,
  "detected_language": "en",
  "blocks": [
    {
      "locator_id": "blk_v1_0000_a1b2c3d4",
      "position": 0,
      "block_type": "heading",
      "level": 1,
      "plain_text": "Example Essay Title",
      "rich_spans": [],
      "media_ref": null
    }
  ]
}
```
- **Allowed `block_type` values**: `heading`, `paragraph`, `blockquote`, `list_item`, `code`, `table`, `formula`, `image`, `divider`.
- **Locator Contract**: `locator_id` is deterministic (`blk_v1_<4-digit-pos>_<sha256(normalized_plain_text)[:8]>`) and referenced by `LibraryItem.progress_locator_id`, highlights, notes, translations (`003`), audio timestamps (`004`), and AI citations (`005`).

### `TranscriptDocument` (PostgreSQL metadata + R2 Canonical JSON, Schema `v1`)
- **PostgreSQL (`extraction_transcript_document`)**: `id`, `article_id` (FK), `audio_language`, `transcript_language`, `source_kind` (`manual_caption` \| `auto_caption` \| `rss_transcript` \| `authorized_provider` \| `stt`), `is_translated_track` (BOOLEAN, prevents mislabeling translated captions as original), `audio_version_hash`, `r2_transcript_key`, `visibility_zone`, `owner_user_id`, `created_at`.
- **R2 JSON Payload**: Ordered `segments[]`, each with `{ "locator_id": "trn_v1_0000_<hash8>", "start_ms": 0, "end_ms": 4200, "speaker": "Host" | null, "text": "..." }`.

### `LibraryItem` (PostgreSQL: `library_item` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict row-level tenant boundary |
| `article_id` | `UUID` | FK -> `CanonicalArticle` | |
| `state` | `VARCHAR(16)` | `inbox` \| `queue` \| `archive` | Unified Matter-style lifecycle |
| `queue_order` | `DOUBLE PRECISION` | NOT NULL, Default `0` | Fractional index for drag-to-reorder |
| `is_pinned` | `BOOLEAN` | Default `false` | Pin to top of Queue |
| `is_favorite` | `BOOLEAN` | Default `false` | |
| `tags` | `JSONB` | Default `[]` | Normalized lowercase tag strings |
| `note` | `TEXT` | Default `''` | Optional article-level note (including save-time note) |
| `progress_locator_id` | `VARCHAR(48)` | NULL | Last read `ContentBlock` or `TranscriptDocument` `locator_id` |
| `progress_ratio` | `FLOAT` | `0.0`..`1.0` | Normalized scroll/reading progress |
| `saved_via` | `VARCHAR(24)` | `manual` \| `share_extension` \| `authorized_web` \| `rss` | Determines initial state (`rss` -> `inbox`; others -> `queue`) |
| `import_status` | `VARCHAR(24)` | `queued` \| `processing` \| `ready` \| `fallback` \| `failed` | Async ingestion state surfaced in UI |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | Deduplicates retried client/offline imports |
| `saved_at` | `TIMESTAMPTZ` | NOT NULL | |
| `archived_at` | `TIMESTAMPTZ` | NULL | |

**Uniqueness**: `UNIQUE (user_id, article_id)`.

### `ImportJob` (PostgreSQL: `extraction_import_job`)
- `id` (UUID PK), `idempotency_key` (VARCHAR 128, UNIQUE per user), `user_id`, `submitted_url`, `source_type`, `provider_used` (`defuddle` \| `readability` \| `firecrawl` \| `alexandria` \| `rss_transcript` \| `stt`), `status` (`queued` \| `fetching` \| `parsing` \| `completed` \| `fallback` \| `failed`), `retry_count`, `error_category`, `latency_ms`, `cost_units`, `created_at`, `completed_at`.

### `FeedSource` & `FeedSubscription` (PostgreSQL: `ingestion_feed_source`, `ingestion_feed_subscription`)
- `FeedSource`: `id`, `canonical_feed_url` (UNIQUE), `title`, `site_url`, `etag`, `last_modified`, `poll_interval_minutes`, `next_poll_at`, `consecutive_failures`, `last_error_code`, `last_polled_at`.
- `FeedSubscription`: `id`, `user_id`, `feed_id` (FK), `status` (`active` \| `paused` \| `error`), `created_at`. `UNIQUE (user_id, feed_id)`.

## 3. Local iOS/iPadOS Schema (`GRDB.swift` SQLite WAL + FTS5)
Stored in the shared App Group container so both `ReaderPodApp` and `ShareExtension` access it safely:
- `local_library_items` (mirrors `LibraryItem` + `CanonicalArticle` metadata + `queue_order`, `is_pinned`, `tags_json`, `access_state`)
- `local_content_blocks` (`article_id`, `locator_id`, `position`, `block_type`, `plain_text`, `rich_spans_json`, `local_media_path`)
- `local_transcript_segments` (`article_id`, `locator_id`, `start_ms`, `end_ms`, `speaker`, `text`)
- `local_search_fts` (SQLite **FTS5** virtual table indexing `title`, `authors`, `tags`, `plain_text`, `transcript_text` for instant offline search)
- `pending_import_queue` (`idempotency_key`, `submitted_url`, `tags_json`, `note`, `x_save_mode`, `created_at`, `retry_count`) — written synchronously by `ShareExtension` in < 1s and flushed automatically on reconnect.

## 4. Library State Transitions

```text
  RSS Ingestion ──► [ inbox ] ──(save to queue)──► [ queue ] ──(archive)──► [ archive ]
                       │                              ▲                         │
                       └──────────(archive)───────────┼─────────────────────────┘
                                                      └────(unarchive)──────────┘
  Manual / Share Extension / Authorized Web ─────────► [ queue ]
```
- Re-importing an existing `CanonicalArticle` already in `queue` or `archive` does NOT duplicate the row and preserves `tags`, `note`, `is_favorite`, `is_pinned`, and `progress_locator_id`.
