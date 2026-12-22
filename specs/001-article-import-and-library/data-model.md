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
| `content_version` | `INTEGER` | Default `1` | Fixed after the first successful save. Only a reviewed administrative correction can publish a successor. |
| `access_state` | `VARCHAR(24)` | NOT NULL | `public_full` \| `authorized_full` \| `paywall_preview` \| `partial_extraction` \| `fetch_failed` \| `unsupported_format` |
| `fallback_reason` | `VARCHAR(64)` | NULL | `paywall_401_403` \| `http200_incomplete` \| `unsupported_mime` \| `parse_failed` \| `timeout` |
| `r2_content_key` | `TEXT` | NULL | Legacy rollback key (`public-catalog/<id>/v<n>.json` or `private/<user_id>/<id>/v<n>.json`) |
| `content_format` | `VARCHAR(24)` | Default `'json_v1'`, INDEX | `'markdown_v1'` (authoritative target per `ADR-0033`) \| `'json_v1'` (legacy/rollback) |
| `r2_markdown_key` | `TEXT` | Default `''` | Authoritative UTF-8 Markdown body (`public-catalog/<id>/v<n>.md` or `private/<user_id>/<id>/v<n>.md`) |
| `r2_sidecar_key` | `TEXT` | Default `''` | Minimal structured sidecar (`public-catalog/<id>/v<n>.sidecar.json` or `private/<user_id>/<id>/v<n>.sidecar.json`) |
| `content_sha256` | `CHAR(64)` | Default `''` | SHA-256 hex digest of authoritative UTF-8 `markdown_body` |
| `word_count` | `INTEGER` | Default `0` | Supports reading time estimation |
| `duration_seconds` | `INTEGER` | NULL | For YouTube / Podcast sources |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | Audit timestamps |

**Uniqueness Constraints**:
- Partial unique index on `(url_hash)` WHERE `visibility_zone = 'public'`
- Partial unique index on `(owner_user_id, url_hash)` WHERE `visibility_zone = 'private'`

### Authoritative Body (`markdown_v1`) & Derived `ContentBlock` Projection (`ADR-0033`)
Authoritative article body text is stored **once** as immutable versioned UTF-8 CommonMark+GFM Markdown in Cloudflare R2 (`r2_markdown_key`, dialect `gfm+math+footnotes+controlled-html`), accompanied by a minimal structured sidecar (`r2_sidecar_key`, zero duplicated prose) holding stable `locator_id` indices, UTF-16 `md_start`/`md_end` ranges, UTF-16 `rich_spans`, structured media/embed metadata (`cover`, `video`, `tweet`, captions), and cross-version `legacy_v1_locator_id` / `locator_aliases`.

Legacy `r2_content_key` (`v<n>.json`) is retained strictly as an untouched rollback asset during phased rollout (`CONTENT_READ_PREFER_MARKDOWN`). `GET /v1/library/items/{id}/content` continues returning backward-compatible `schema_version: 1` `blocks[]` projected deterministically from `(markdown_body, sidecar)` via mature AST parsers (`markdown-it` on Edge, `markdown-it-py` on Django, `swift-markdown` on iOS), alongside additive `content_format`, `markdown_body`, `content_sha256`, and `sidecar`:
```json
{
  "schema_version": 1,
  "article_id": "uuid",
  "content_version": 1,
  "detected_language": "en",
  "content_format": "markdown_v1",
  "content_sha256": "64-char-sha256-hex",
  "markdown_body": "# Example Essay Title\n\nBody paragraph with **bold** and [link](https://example.org).",
  "sidecar": {
    "schema_version": 1,
    "content_format": "markdown_v1",
    "dialect": "gfm+math+footnotes+controlled-html",
    "offset_encoding": "utf16",
    "content_sha256": "64-char-sha256-hex",
    "blocks": [
      {
        "locator_id": "blk_v1_0000_a1b2c3d4",
        "position": 0,
        "block_type": "heading",
        "level": 1,
        "md_start": 0,
        "md_end": 21
      }
    ],
    "locator_aliases": {}
  },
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
- **Allowed `block_type` values**: `heading`, `paragraph`, `blockquote`, `list_item`, `code`, `table`, `formula`, `image`, `cover`, `video`, `tweet`, `divider`.
- **Locator Contract**: `locator_id` is deterministic (`blk_v1_<4+-digit-pos>_<sha256(normalized_plain_text_or_media_ref)[:8]>`) with explicit `utf16` span offsets, locked across Edge/Django/iOS by `evals/markdown-v1-conformance.json`, and referenced by `LibraryItem.progress_locator_id`, highlights, notes, translations (`003`), audio timestamps (`004`), and Folio citations (`005`).
- **Historical Migration Ledger (`library_content_migration_ledger`)**: Records `run_id`, `entity_kind`, `entity_id`, `visibility_zone`, `source_sha256`, `target_md_key`, `target_sidecar_key`, `locator_parity_ok`, `loss_report_json`, and `rollback_pointer_json` for auditable, idempotent, zero-network historical conversion.

### `TranscriptDocument` (PostgreSQL metadata + R2 Canonical JSON, Schema `v1`)
- **PostgreSQL (`extraction_transcript_document`)**: `id`, `article_id` (FK), `audio_language`, `transcript_language`, `source_kind` (`manual_caption` \| `auto_caption` \| `rss_transcript` \| `authorized_provider` \| `stt`), `is_translated_track` (BOOLEAN, prevents mislabeling translated captions as original), `audio_version_hash`, `r2_transcript_key`, `visibility_zone`, `owner_user_id`, `created_at`.
- **R2 JSON Payload**: Ordered `segments[]`, each with `{ "locator_id": "trn_v1_0000_<hash8>", "start_ms": 0, "end_ms": 4200, "speaker": "Host" | null, "text": "..." }`.

### `LibraryItem` (PostgreSQL: `library_item` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict row-level tenant boundary |
| `article_id` | `UUID` | FK -> `CanonicalArticle` | |
| `state` | `VARCHAR(16)` | `inbox` \| `queue` \| `archive` | Library item lifecycle |
| `queue_order` | `DOUBLE PRECISION` | NOT NULL, Default `0` | Fractional index for drag-to-reorder |
| `is_pinned` | `BOOLEAN` | Default `false` | Pin to top of Queue |
| `is_favorite` | `BOOLEAN` | Default `false` | |
| `tags` | `JSONB` | Default `[]` | Normalized lowercase tag strings |
| `note` | `TEXT` | Default `''` | Optional article-level note (including save-time note) |
| `progress_locator_id` | `VARCHAR(48)` | NULL | Last read `ContentBlock` or `TranscriptDocument` `locator_id` |
| `progress_ratio` | `FLOAT` | `0.0`..`1.0` | Normalized scroll/reading progress |
| read_completed | BOOLEAN | Nullable | Authoritative completion independent of mutable position |
| read_revision | BIGINT | NULL projects as 0 | Compare and advance on explicit read or unread |
| progress_observed_at | TIMESTAMPTZ | Nullable | Strictly monotonic accepted position/status time |
| `saved_via` | `VARCHAR(24)` | `manual` \| `share_extension` \| `authorized_web` \| `rss` | Determines initial state (`rss` -> `inbox`; others -> `queue`) |
| `import_status` | `VARCHAR(24)` | `queued` \| `processing` \| `ready` \| `fallback` \| `failed` | Async ingestion state surfaced in UI |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | Deduplicates retried client/offline imports |
| `saved_at` | `TIMESTAMPTZ` | NOT NULL | |
| `archived_at` | `TIMESTAMPTZ` | NULL | |

**Uniqueness**: `UNIQUE (user_id, article_id)`.

### `ImportJob` (PostgreSQL: `extraction_import_job`)
- `id` (UUID PK), `idempotency_key` (VARCHAR 128, UNIQUE per user), `user_id`, `submitted_url`, `source_type`, `provider_used` (`defuddle` \| `readability` \| `firecrawl` \| `alexandria` \| `rss_transcript` \| `stt`), `status` (`queued` \| `fetching` \| `parsing` \| `completed` \| `fallback` \| `failed`), `retry_count`, `processing_started_at` (short crash-recoverable queue-processing lease), `error_category`, `latency_ms`, `cost_units`, `created_at`, `completed_at`.

### `FeedSource` & `FeedSubscription` (PostgreSQL: `ingestion_feed_source`, `ingestion_feed_subscription`)
- `FeedSource`: `id`, `canonical_feed_url` (UNIQUE), `title`, `site_url`, `etag`, `last_modified`, `poll_interval_minutes`, `next_poll_at`, `consecutive_failures`, `last_error_code`, `last_polled_at`.
- `FeedSubscription`: `id`, `user_id`, `feed_id` (FK), `status` (`active` \| `paused` \| `error`), `created_at`. `UNIQUE (user_id, feed_id)`.

## 3. Local iOS/iPadOS Schema (`GRDB.swift` SQLite WAL + FTS5)
Stored in the shared App Group container so both `ReaderPodApp` and `ShareExtension` access it safely:
- `local_library_items` (mirrors `LibraryItem` + `CanonicalArticle` metadata + `queue_order`, `is_pinned`, `tags_json`, `access_state`)
- `local_article_documents` (GRDB `v5`: `article_id`, `content_version`, `content_format`, `markdown_body`, `content_sha256`, `sidecar_json`, `updated_at` — caches authoritative Markdown + minimal sidecar for off-hot-path `swift-markdown` AST projection)
- `local_content_blocks` (`article_id`, `locator_id`, `position`, `block_type`, `plain_text`, `rich_spans_json`, `local_media_path` — derived/cached render blocks with populated UTF-16 `rich_spans_json`)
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

## Joined reading lifecycle

Only an exact legacy ratio of 1 supplies completion when the authoritative flag is unset. The scope is the owner and actual save, not an address. Mark Read preserves position. Mark Unread resets position and locator. Do not fabricate a history timestamp from any of these fields.
