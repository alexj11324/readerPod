# Data Model: Cross-Language Discovery, Full Translation & Bilingual Reading

**Feature**: `003-cross-language-reading` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (preferred_read_lang, preferred_audio_lang, default_reader_mode)
  ├──< (N) TranslationJob (idempotent progressive execution + cost/latency telemetry)
  ├──< (N) TranslationQuotaLedger (daily/monthly token & cost accounting)
  └──< (N) ArticleTranslationCache [visibility_zone='private', owner_user_id=User.id] (Zone C R2)

CanonicalArticle (article_id, content_version, detected_language)
  └──< (0..N) ArticleTranslationCache [visibility_zone='public', owner_user_id=NULL] (Zone A R2)
                 └──> R2 JSON: TranslatedBlock[] (1:1 aligned to blk_v1_* / trn_v1_* locator_id)

DiscoveryCatalogItem (catalog_item_id, content_version)
  └──< (0..N) DiscoverCardTranslation (Zone A bounded on-demand title/summary cache)
```

## 2. Core Entities (PlanetScale for Postgres + Cloudflare R2)

### `User` Extensions (PostgreSQL: `accounts_user` — extends `001`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `preferred_read_lang` | `VARCHAR(16)` | NOT NULL, Default `'zh-Hans'` | Language-agnostic BCP-47 tag (`zh-Hans`, `en`, `ja`, `ko`, `es`, `fr`, ...) |
| `preferred_audio_lang` | `VARCHAR(16)` | NOT NULL, Default `'zh-Hans'` | Consumed by `004` TTS |
| `default_reader_mode` | `VARCHAR(24)` | NOT NULL, Default `'original'` | `original` \| `full_translation` \| `bilingual` |
| `translate_discover_cards` | `BOOLEAN` | NOT NULL, Default `true` | Enables on-demand Discover card title/summary translation |

### `DiscoverCardTranslation` (PostgreSQL: `translation_discover_card` — Zone A)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `catalog_item_id` | `UUID` | FK -> `DiscoveryCatalogItem` | Zone A public catalog item only |
| `content_version` | `INTEGER` | NOT NULL | Invalidates cleanly when article re-extracts |
| `source_lang` | `VARCHAR(16)` | NOT NULL | BCP-47 source language |
| `target_lang` | `VARCHAR(16)` | NOT NULL, INDEX | BCP-47 target language |
| `translated_title` | `TEXT` | NOT NULL | |
| `translated_summary` | `TEXT` | Default `''` | |
| `disclosure_label` | `VARCHAR(128)` | NOT NULL | e.g., `"Machine translated from English"` (localized on client from structured metadata) |
| `provider_model` | `VARCHAR(128)` | NOT NULL | Logged via Cloudflare AI Gateway |
| `prompt_version` | `VARCHAR(16)` | NOT NULL, Default `'v1'` | |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (catalog_item_id, content_version, target_lang, prompt_version)`.

### `ArticleTranslationCache` (PostgreSQL: `translation_article_cache` — Zone A or Zone C)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `article_id` | `UUID` | FK -> `CanonicalArticle` | |
| `content_version` | `INTEGER` | NOT NULL | Must match `CanonicalArticle.content_version` |
| `source_lang` | `VARCHAR(16)` | NOT NULL | BCP-47 tag |
| `target_lang` | `VARCHAR(16)` | NOT NULL | BCP-47 tag |
| `visibility_zone` | `VARCHAR(16)` | NOT NULL | `public` (Zone A) \| `private` (Zone C) |
| `owner_user_id` | `UUID` | NULL if `public`, NOT NULL if `private` | Strict tenant isolation boundary |
| `prompt_version` | `VARCHAR(16)` | NOT NULL, Default `'v1'` | |
| `provider_model` | `VARCHAR(128)` | NOT NULL | Model routed via CF AI Gateway `/compat` |
| `status` | `VARCHAR(24)` | NOT NULL | `in_progress` \| `partial_failed` \| `completed` |
| `total_segments` | `INTEGER` | NOT NULL | |
| `completed_segments` | `INTEGER` | Default `0` | |
| `failed_segment_indices` | `JSONB` | Default `[]` | Enables targeted `retry_failed_only` without re-translating completed segments |
| `glossary_json` | `JSONB` | Default `{}` | Extracted `{ "source_term": "target_term" }` for cross-segment consistency |
| `r2_translation_key` | `TEXT` | NOT NULL | Legacy/rollback key (`public-translations/<article_id>/v<cv>/<lang>/<pv>.json` or `private/<user_id>/translations/...`) |
| `content_format` | `VARCHAR(24)` | Default `'json_v1'` | `'markdown_v1'` (authoritative target per `ADR-0033`) \| `'json_v1'` (legacy/rollback) |
| `r2_markdown_key` | `TEXT` | Default `''` | Authoritative translated UTF-8 Markdown (`.../<pv>.md`) |
| `r2_sidecar_key` | `TEXT` | Default `''` | Minimal locator/segment alignment sidecar (`.../<pv>.sidecar.json`) |
| `translation_sha256` | `CHAR(64)` | Default `''` | SHA-256 hex digest of authoritative translated UTF-8 Markdown |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness Constraints**:
- Partial unique index on `(article_id, content_version, target_lang, prompt_version)` WHERE `visibility_zone = 'public'`
- Partial unique index on `(owner_user_id, article_id, content_version, target_lang, prompt_version)` WHERE `visibility_zone = 'private'`

**Zone Isolation Invariant**: If `CanonicalArticle.visibility_zone = 'private'` OR `access_state != 'public_full'`, `ArticleTranslationCache` MUST be stored with `visibility_zone = 'private'`, `owner_user_id = request.user.id`, and under the `private/<user_id>/translations/...` R2 prefix. Queries for a private article MUST filter by `owner_user_id = request.user.id`.

### Authoritative Translated Markdown & Derived `TranslatedBlock` DTO (`ADR-0033`)
Authoritative translated body text is stored as versioned UTF-8 Markdown (`r2_markdown_key`) + minimal alignment sidecar (`r2_sidecar_key`) with 1:1 `locator_id` parity to `001`. Existing `r2_translation_key` JSON v1 objects remain untouched for instant rollback and offline conversion (zero forced re-translation). Edge block-level R2 caching writes to `cache/translations/v2/{lang}/{sha256(contentFormat|promptVersion|model|lang|contextDigest|normalizedText)}.json` after inline Markdown marker integrity verification, with read-only fallback to `cache/translations/v1/...` so pre-existing entries keep hitting without re-paying LLM inference. The `/v1/translations/articles/{id}` API envelope continues projecting backward-compatible `blocks[]` alongside additive `content_format`, `translated_markdown`, and `content_sha256`:
```json
{
  "schema_version": 1,
  "article_id": "uuid",
  "content_version": 1,
  "source_lang": "en",
  "target_lang": "zh-Hans",
  "prompt_version": "v1",
  "glossary": {
    "Cloudflare Workers": "Cloudflare Workers",
    "Liquid Glass": "Liquid Glass"
  },
  "blocks": [
    {
      "locator_id": "blk_v1_0000_a1b2c3d4",
      "segment_index": 0,
      "status": "completed",
      "is_passthrough": false,
      "translated_text": "示例长文标题",
      "translated_rich_spans": []
    },
    {
      "locator_id": "blk_v1_0005_9f8e7d6c",
      "segment_index": 1,
      "status": "skipped_passthrough",
      "is_passthrough": true,
      "translated_text": "let locator = \"blk_v1_0005_9f8e7d6c\"",
      "translated_rich_spans": []
    }
  ]
}
```
- **Allowed `status` values**: `pending`, `completed`, `failed`, `skipped_passthrough`.
- **1:1 Locator Parity**: Every `locator_id` matches the exact `ContentBlock.locator_id` (`blk_v1_*`) or `TranscriptSegment.locator_id` (`trn_v1_*`) from `001`.

### `TranslationJob` (PostgreSQL: `translation_job` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `idempotency_key` | `VARCHAR(128)` | NOT NULL | `UNIQUE (user_id, idempotency_key)` |
| `user_id` | `UUID` | NOT NULL, INDEX | |
| `article_id` | `UUID` | FK -> `CanonicalArticle` | |
| `cache_id` | `UUID` | FK -> `ArticleTranslationCache` | |
| `target_lang` | `VARCHAR(16)` | NOT NULL | |
| `priority_locator_id` | `VARCHAR(48)` | NULL | Translates segment containing this locator first |
| `status` | `VARCHAR(24)` | NOT NULL | `queued` \| `in_progress` \| `partial_failed` \| `completed` \| `cancelled` \| `failed` |
| `first_segment_latency_ms` | `INTEGER` | NULL | Measured baseline (`SC-005`) |
| `total_latency_ms` | `INTEGER` | NULL | |
| `input_tokens` | `INTEGER` | Default `0` | From CF AI Gateway `/compat` response usage |
| `output_tokens` | `INTEGER` | Default `0` | |
| `estimated_cost_microusd` | `INTEGER` | Default `0` | Cost observability per article |
| `error_category` | `VARCHAR(64)` | NULL | `provider_timeout` \| `rate_limited` \| `quota_exceeded` \| `validation_failed` \| `cancelled` |
| `created_at` / `completed_at` | `TIMESTAMPTZ` | | |

### `TranslationQuotaLedger` (PostgreSQL: `translation_quota_ledger` — Zone B)
- `id` (UUID PK), `user_id` (UUID, INDEX), `period_key` (VARCHAR 16, e.g., `2026-12`), `input_tokens` (BIGINT), `output_tokens` (BIGINT), `estimated_cost_microusd` (BIGINT), `updated_at` (TIMESTAMPTZ).
- `UNIQUE (user_id, period_key)`.

## 3. Local iOS/iPadOS Schema (`GRDB.swift` SQLite WAL)

Stored in the shared App Group SQLite database alongside `001`'s `local_content_blocks`:
- `local_translation_state` (`article_id`, `content_version`, `target_lang`, `status`, `completed_segments`, `total_segments`, `disclosure_label`, `updated_at`, PRIMARY KEY `(article_id, content_version, target_lang)`)
- `local_translated_blocks` (`article_id`, `content_version`, `target_lang`, `locator_id`, `segment_index`, `status`, `is_passthrough`, `translated_text`, `translated_rich_spans_json`, PRIMARY KEY `(article_id, content_version, target_lang, locator_id)`)

This allows instant offline rendering of **Original**, **Full Translation**, and **Paragraph-by-Paragraph Bilingual** views by joining `local_content_blocks` and `local_translated_blocks` on `(article_id, locator_id)`.

## 4. Translation Job State Machine

```text
  POST /v1/translations/articles/{id}
         │
         ├──(full R2 cache hit)──────────────────► [ completed ] (200 OK, 0 provider calls)
         │
         └──(cache miss / partial)──► [ queued ] ──► [ in_progress ]
                                                          │
                              ┌───────────────────────────┼───────────────────────────┐
                              ▼                           ▼                           ▼
                       [ completed ]              [ partial_failed ]            [ cancelled ]
                                                          │
                                            (retry_failed_only = true)
                                                          │
                                                          └──► [ in_progress ] (only failed segments)
```
