# Data Model: Extended Ingestion Sources, Podcasts, Knowledge Exports & EPUB (P1 Post-MVP)

**Feature**: `007-extended-sources-and-epub` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (1) ──┬──< (N) NewsletterAlias ──> Inbound Email -> CanonicalArticle (source_type='newsletter', Zone C)
           ├──< (0..1) GmailConnection
           ├──< (N) BrowserExtensionToken
           ├──< (N) DocumentAsset (1) ──> CanonicalArticle (source_type='pdf'|'epub', Zone C)
           │                                 └──< (N) EpubLocatorMapping (epub_v1_* <-> EPUB CFI)
           ├──< (N) ExportIntegration (1) ──< (N) ExportDeliveryLog
           └──< (N) AiPodcastEpisode (N) >── (1) CanonicalArticle
```

## 2. Backward-Compatible Extension to `001` Entities

### `CanonicalArticle` (`library_canonical_article`) — Expand-Contract Extension
- Extend `source_type` allowed values: `web` \| `x_post` \| `x_article` \| `wechat` \| `youtube` \| `podcast` \| **`newsletter`** \| **`pdf`** \| **`epub`**.
- Extend `LibraryItem.saved_via` allowed values: `manual` \| `share_extension` \| `authorized_web` \| `rss` \| **`newsletter_forwarding`** \| **`gmail_oauth`** \| **`browser_extension`** \| **`file_import`**.
- All `newsletter`, `pdf`, `epub`, and browser-extension user-captured DOM items MUST set `visibility_zone = 'private'` and `owner_user_id = user.id` (strict Zone C isolation).

## 3. New PlanetScale for Postgres Entities (Zone B & Zone C)

### `NewsletterAlias` (`newsletters_alias` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | FK -> `User`, NOT NULL, INDEX | |
| `local_part` | `VARCHAR(64)` | UNIQUE, NOT NULL | e.g., `rp-7f3a9c2b` -> `rp-7f3a9c2b@mail.readerpod.example` |
| `status` | `VARCHAR(16)` | `active` \| `rotated` \| `disabled` | Only one `active` alias per user |
| `blocked_senders` | `JSONB` | Default `[]` | Lowercase sender emails/domains rejected at Email Worker edge |
| `forward_confirmations` | `BOOLEAN` | Default `true` | Surface or forward double-opt-in confirmation emails |
| `created_at` / `rotated_at` | `TIMESTAMPTZ` | | |

### `GmailConnection` (`newsletters_gmail_connection` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | UNIQUE, FK -> `User` | |
| `gmail_address` | `VARCHAR(255)` | NOT NULL | Connected mailbox |
| `encrypted_refresh_token` | `BYTEA` | NULL | Envelope-encrypted; set NULL immediately on revoke |
| `selected_senders` | `JSONB` | Default `[]` | Explicit user-approved newsletter sender filter |
| `selected_labels` | `JSONB` | Default `[]` | Explicit user-approved Gmail labels |
| `last_history_id` | `VARCHAR(64)` | NULL | Incremental Gmail History API cursor |
| `status` | `VARCHAR(16)` | `active` \| `revoked` \| `error` | |
| `last_error_code` | `VARCHAR(64)` | NULL | |
| `last_synced_at` | `TIMESTAMPTZ` | NULL | |

### `BrowserExtensionToken` (`accounts_browser_extension_token` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | FK -> `User`, NOT NULL, INDEX | |
| `browser` | `VARCHAR(16)` | `safari` \| `chrome` \| `firefox` | |
| `label` | `VARCHAR(128)` | NOT NULL | e.g., `MacBook Pro — Safari` |
| `token_hash` | `CHAR(64)` | UNIQUE, NOT NULL | SHA-256 of opaque import-only bearer token |
| `scopes` | `JSONB` | Default `["import:write"]` | Strictly import-only; cannot read library or export data |
| `last_used_at` | `TIMESTAMPTZ` | NULL | |
| `revoked_at` | `TIMESTAMPTZ` | NULL | |

### `DocumentAsset` (`documents_asset` — Zone C)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict Zone C owner |
| `article_id` | `UUID` | UNIQUE, FK -> `CanonicalArticle` | |
| `asset_kind` | `VARCHAR(16)` | `pdf` \| `epub` | |
| `original_filename` | `VARCHAR(255)` | NOT NULL | Sanitized filename |
| `r2_binary_key` | `TEXT` | NOT NULL | `private/<user_id>/pdfs/<id>.pdf` or `private/<user_id>/epubs/<id>.epub` |
| `file_size_bytes` | `BIGINT` | NOT NULL | Enforced ceiling (50 MB PDF / 100 MB EPUB) |
| `sha256` | `CHAR(64)` | NOT NULL | Deduplication per user (`UNIQUE (user_id, sha256)`) |
| `page_or_spine_count` | `INTEGER` | Default `0` | Page count (PDF) or spine item count (EPUB) |
| `has_text_layer` | `BOOLEAN` | Default `true` | `false` for scanned image-only PDFs (`PDFKit` fallback) |
| `drm_status` | `VARCHAR(24)` | `drm_free` \| `drm_rejected` | |
| `toc_json` | `JSONB` | Default `[]` | Hierarchical outline/TOC entries anchored to `locator_id` / CFI |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

### `EpubLocatorMapping` (R2 Sidecar JSON: `private/<user_id>/epubs/<id>/locators-v1.json`)
Stored alongside the EPUB canonical blocks in Zone C R2 and mirrored locally in `GRDB.swift`:
```json
{
  "schema_version": 1,
  "article_id": "uuid",
  "epub_version": "3.0",
  "mappings": [
    {
      "locator_id": "epub_v1_s002_0014_9f8e7d6c",
      "spine_index": 2,
      "href": "OEBPS/chapter2.xhtml",
      "cfi": "epubcfi(/6/6!/4/2/28/1:0)"
    }
  ]
}
```
- **PDF Locator Format**: `pdf_v1_p<4-digit-page>_<4-digit-pos>_<sha256(normalized_text)[:8]>` (stored in standard `ContentBlock` R2 JSON with `page_number` metadata).

### `ExportIntegration` & `ExportDeliveryLog` (`exports_integration`, `exports_delivery_log` — Zone B)
- `ExportIntegration`: `id` (UUID PK), `user_id` (UUID INDEX), `provider` (`notion` \| `readwise` \| `obsidian` \| `kindle`), `encrypted_credentials` (BYTEA NULL — purged on revoke), `config_json` (JSONB: Notion `database_id`, Kindle `email`, Obsidian template), `auto_sync_enabled` (BOOLEAN Default `false`), `status` (`active` \| `paused` \| `revoked` \| `error`), `last_synced_at`, `last_error_code`. `UNIQUE (user_id, provider)`.
- `ExportDeliveryLog`: `id` (UUID PK), `integration_id` (FK), `entity_type` (`highlight` \| `note` \| `library_item`), `entity_id` (UUID), `content_hash` (CHAR 64), `external_id` (VARCHAR 255 NULL), `status` (`synced` \| `failed`), `synced_at`. `UNIQUE (integration_id, entity_type, entity_id)`.

### `AiPodcastEpisode` (`audio_ai_podcast_episode` — Zone C)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict Zone C owner |
| `article_id` | `UUID` | FK -> `CanonicalArticle`, NOT NULL | |
| `target_language` | `VARCHAR(16)` | NOT NULL | BCP-47 tag (e.g., `en`, `zh-Hans`) |
| `status` | `VARCHAR(24)` | `queued` \| `scripting` \| `synthesizing` \| `ready` \| `failed` | |
| `disclosure_label` | `VARCHAR(128)` | NOT NULL | Fixed non-empty disclaimer: `"AI-Generated Discussion (Not a Faithful Full-Text Reading)"` |
| `r2_audio_key` | `TEXT` | NULL | `private/<user_id>/ai-podcasts/<id>.m4a` |
| `r2_script_key` | `TEXT` | NULL | `private/<user_id>/ai-podcasts/<id>-script.json` |
| `duration_seconds` | `INTEGER` | NULL | |
| `cost_units` | `NUMERIC(10,4)` | Default `0` | Logged for Pro quota & cost governance |
| `created_at` / `completed_at` | `TIMESTAMPTZ` | | |

## 4. Local iOS/iPadOS Schema Extensions (`GRDB.swift` App Group SQLite WAL)

Extends `001` & `006` local SQLite tables with:
- `local_document_assets` (`article_id` PK, `asset_kind`, `local_file_path`, `toc_json`, `has_text_layer`, `last_cfi`)
- `local_epub_locator_map` (`article_id`, `locator_id`, `spine_index`, `cfi`, indexed on `(article_id, locator_id)` and `(article_id, cfi)`)
- `local_podcast_offsets` (`article_id` PK, `offset_ms` INTEGER Default `0`, `updated_at` — user dynamic-ad calibration)
- `local_ai_podcast_episodes` (metadata + local cached audio file path + mandatory `disclosure_label`)

## 5. Account Erasure (`006`) Compatibility

All Zone B tables (`NewsletterAlias`, `GmailConnection`, `BrowserExtensionToken`, `ExportIntegration`, `ExportDeliveryLog`) and Zone C tables/R2 prefixes (`DocumentAsset`, `AiPodcastEpisode`, `private/<user_id>/newsletters/`, `private/<user_id>/pdfs/`, `private/<user_id>/epubs/`, `private/<user_id>/ai-podcasts/`) MUST be registered in `006`'s `account-erasure.ts` Cloudflare Workflow so permanent account erasure purges them with 0 orphans.
