# Data Model: Article Import & Unified Reading Library

**Feature**: `001-article-import-and-library` | **Date**: 2026-12-06 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (1) ────< (N) LibraryItem (N) >──── (1) CanonicalArticle (1) ────< (N) ContentBlock (stored in R2 JSON)
  │
  └──────────< (N) FeedSubscription (N) >──── (1) FeedSource (1) ────< (N) FeedEntry
```

## 2. Core Entities (PostgreSQL + Cloudflare R2)

### `CanonicalArticle` (PostgreSQL: `library_canonical_article`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Immutable internal identifier |
| `canonical_url` | `TEXT` | NOT NULL, INDEX | Redirect-resolved, tracking-stripped URL |
| `url_hash` | `CHAR(64)` | NOT NULL, INDEX | SHA-256 of `canonical_url` |
| `visibility_zone` | `VARCHAR(16)` | `public` \| `private` | Zone A (`public`) vs. Zone C (`private`) |
| `owner_user_id` | `UUID` | NULL if `public`, NOT NULL if `private` | Enforces tenant isolation for Zone C articles |
| `source_domain` | `VARCHAR(255)` | NOT NULL | e.g., `paulgraham.com` |
| `title` | `TEXT` | NOT NULL | Original-language title |
| `authors` | `JSONB` | Default `[]` | Array of `{ "name": string, "url"?: string }` |
| `published_at` | `TIMESTAMPTZ` | NULL | Parsed publish date if available |
| `detected_language` | `VARCHAR(16)` | NOT NULL | BCP-47 tag (e.g., `en`, `zh-Hans`, `ja`) |
| `content_version` | `INTEGER` | Default `1` | Incremented on re-extraction |
| `extraction_status` | `VARCHAR(24)` | `pending` \| `ready` \| `fallback_web` \| `failed` | `fallback_web` triggers `SFSafariViewController` |
| `fallback_reason` | `VARCHAR(64)` | NULL | `paywall_401_403` \| `unsupported_mime` \| `parse_failed` \| `timeout` |
| `r2_content_key` | `TEXT` | NULL | `public-catalog/<id>/v<n>.json` or `private/<user_id>/<id>/v<n>.json` |
| `word_count` | `INTEGER` | Default `0` | Supports reading time estimation |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | Audit timestamps |

**Uniqueness Constraints**:
- Partial unique index on `(url_hash)` WHERE `visibility_zone = 'public'`
- Partial unique index on `(owner_user_id, url_hash)` WHERE `visibility_zone = 'private'`

### `ContentBlock` (R2 Canonical JSON Payload, Schema `v1`)
Stored as immutable versioned JSON in Cloudflare R2 (`r2_content_key`) and mirrored into the local iOS/iPadOS offline cache:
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
- **Allowed `block_type` values**: `heading`, `paragraph`, `blockquote`, `list_item`, `code`, `image`, `divider`.
- **Locator Contract**: `locator_id` is deterministic (`blk_v1_<4-digit-pos>_<sha256(normalized_plain_text)[:8]>`) and referenced by `LibraryItem.progress_locator_id`, highlights, notes, translations (`003`), audio timestamps (`004`), and AI citations (`005`).

### `LibraryItem` (PostgreSQL: `library_item` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict row-level tenant boundary |
| `article_id` | `UUID` | FK -> `CanonicalArticle` | |
| `state` | `VARCHAR(16)` | `inbox` \| `queue` \| `archive` | Unified Matter-style lifecycle |
| `is_favorite` | `BOOLEAN` | Default `false` | |
| `tags` | `JSONB` | Default `[]` | Normalized lowercase tag strings |
| `progress_locator_id` | `VARCHAR(48)` | NULL | Last read `ContentBlock.locator_id` |
| `progress_ratio` | `FLOAT` | `0.0`..`1.0` | Normalized scroll/reading progress |
| `saved_via` | `VARCHAR(24)` | `manual` \| `share_extension` \| `rss` | Determines initial state (`rss` -> `inbox`; others -> `queue`) |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | Deduplicates retried client/offline imports |
| `saved_at` | `TIMESTAMPTZ` | NOT NULL | |
| `archived_at` | `TIMESTAMPTZ` | NULL | |

**Uniqueness**: `UNIQUE (user_id, article_id)`.

### `FeedSource` & `FeedSubscription` (PostgreSQL: `ingestion_feed_source`, `ingestion_feed_subscription`)
- `FeedSource`: `id`, `canonical_feed_url` (UNIQUE), `title`, `site_url`, `etag`, `last_modified`, `poll_interval_minutes`, `next_poll_at`, `consecutive_failures`, `last_error_code`, `last_polled_at`.
- `FeedSubscription`: `id`, `user_id`, `feed_id` (FK), `status` (`active` \| `paused` \| `error`), `created_at`. `UNIQUE (user_id, feed_id)`.

## 3. Library State Transitions

```text
  RSS Ingestion ──► [ inbox ] ──(save to queue)──► [ queue ] ──(archive)──► [ archive ]
                       │                              ▲                         │
                       └──────────(archive)───────────┼─────────────────────────┘
                                                      └────(unarchive)──────────┘
  Manual / Share Extension ──────────────────────────► [ queue ]
```
- Re-importing an existing `CanonicalArticle` that is already in `queue` or `archive` does NOT duplicate the row and preserves `tags`, `is_favorite`, and `progress_locator_id`.
