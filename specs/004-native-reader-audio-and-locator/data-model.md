# Data Model: Native Long-Form Reader, Original/Translated TTS & Audio Locator

**Feature**: `004-native-reader-audio-and-locator` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (1) ──┬──< (N) Annotation (Zone B) ──────────> (1) LibraryItem ──> (1) CanonicalArticle (content_version)
           ├──< (1) ReadingPreferences (Zone B)
           ├──< (N) AudioPlaybackQueueItem (Zone B) ──> (1) LibraryItem
           ├──< (N) TTSUsageLedger (Zone B) ──────> (1) AudioTrack (Zone A or Zone C)
           └──────────────────────────────────────< (N) AudioTrack (1) ────< (N) AudioSegment (R2 Audio + Cues)
```

## 2. Core Entities (PlanetScale for Postgres + Cloudflare R2)

### `ReadingPreferences` (PostgreSQL: `library_reading_preferences` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `user_id` | `UUID` | PK, FK -> `User` | One row per user |
| `font_family` | `VARCHAR(64)` | Default `'new_york'` | System (`sf_pro`, `pingfang`, `new_york`) or on-demand downloaded font key |
| `font_size_pt` | `FLOAT` | Default `18.0` | Base size scaled by iOS Dynamic Type |
| `line_spacing` | `FLOAT` | Default `1.5` | Multiplier (`1.2`..`2.0`) |
| `theme` | `VARCHAR(16)` | Default `'light'` | `light` \| `dark` \| `sepia` \| `pure_black` |
| `margin_width` | `VARCHAR(16)` | Default `'regular'` | `compact` \| `regular` \| `wide` |
| `preferred_audio_speed` | `FLOAT` | Default `1.0` | `0.75`..`2.5` |
| `default_voices_by_lang` | `JSONB` | Default `{}` | e.g., `{"en": "voice_en_01", "zh-Hans": "voice_zh_01"}` |
| `updated_at` | `TIMESTAMPTZ` | NOT NULL | LWW sync timestamp |

### `Annotation` (PostgreSQL: `library_annotation` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Client-generated UUID for offline idempotency |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict tenant boundary |
| `library_item_id` | `UUID` | FK -> `LibraryItem`, INDEX | |
| `article_id` | `UUID` | FK -> `CanonicalArticle`, INDEX | |
| `content_version` | `INTEGER` | NOT NULL | Version of `CanonicalArticle` when anchored |
| `kind` | `VARCHAR(16)` | NOT NULL | `highlight` \| `note` \| `bookmark` |
| `start_locator_id` | `VARCHAR(48)` | NOT NULL, INDEX | Canonical `blk_v1_*` or `trn_v1_*` start anchor |
| `end_locator_id` | `VARCHAR(48)` | NOT NULL | Canonical `blk_v1_*` or `trn_v1_*` end anchor |
| `start_offset` | `INTEGER` | NOT NULL, Default `0` | UTF-16 code-unit offset inside `start_locator_id` |
| `end_offset` | `INTEGER` | NOT NULL, Default `0` | UTF-16 code-unit offset inside `end_locator_id` |
| `quoted_text` | `TEXT` | Default `''` | Snapshot of selected text for Notebook preview & re-anchoring |
| `note_body` | `TEXT` | Default `''` | User note markdown/plain text |
| `color` | `VARCHAR(16)` | Default `'yellow'` | `yellow` \| `blue` \| `green` \| `pink` \| `purple` |
| `view_language` | `VARCHAR(16)` | NOT NULL | BCP-47 language of the text layer where selection occurred |
| `view_mode` | `VARCHAR(16)` | Default `'original'` | `original` \| `translated` \| `bilingual` |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | Deduplicates offline retries |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |
| `deleted_at` | `TIMESTAMPTZ` | NULL | Soft-delete tombstone for cross-device sync (`006`) |

**Indexes**: `(user_id, library_item_id, deleted_at)`, `(user_id, updated_at DESC)` for Notebook queries.

### `AudioTrack` (PostgreSQL: `audio_track` — Zone A or Zone C)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `article_id` | `UUID` | FK -> `CanonicalArticle`, INDEX | |
| `content_version` | `INTEGER` | NOT NULL | Invalidates alignment if article re-extracted |
| `translation_version` | `INTEGER` | NULL | Set when `audio_mode = 'translated'`; links to `003` translation |
| `audio_mode` | `VARCHAR(16)` | NOT NULL | `original` \| `translated` |
| `language` | `VARCHAR(16)` | NOT NULL | BCP-47 audio language (e.g., `en`, `zh-Hans`, `ja`) |
| `voice_id` | `VARCHAR(64)` | NOT NULL | Provider-neutral voice identifier |
| `provider_name` | `VARCHAR(32)` | NOT NULL | Configured `TTSProvider` adapter key |
| `provider_version` | `VARCHAR(32)` | NOT NULL | Model/voice revision for cache invalidation |
| `visibility_zone` | `VARCHAR(16)` | NOT NULL | `public` (authorized only) \| `private` (Zone C) |
| `owner_user_id` | `UUID` | NULL if `public`, NOT NULL if `private` | Enforces strict Zone C tenant isolation |
| `status` | `VARCHAR(16)` | NOT NULL | `queued` \| `synthesizing` \| `partial` \| `ready` \| `failed` \| `cancelled` |
| `total_segments` | `INTEGER` | Default `0` | Total ordered chunks for this article |
| `ready_segments` | `INTEGER` | Default `0` | Count of segments with playable R2 audio |
| `total_duration_ms` | `INTEGER` | Default `0` | Sum of ready segment durations |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness Constraints**:
- Partial unique index on `(article_id, content_version, COALESCE(translation_version, 0), audio_mode, language, voice_id, provider_version)` WHERE `visibility_zone = 'public'`
- Partial unique index on `(owner_user_id, article_id, content_version, COALESCE(translation_version, 0), audio_mode, language, voice_id, provider_version)` WHERE `visibility_zone = 'private'`

### `AudioSegment` (PostgreSQL: `audio_segment` + Cloudflare R2 Binary)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `track_id` | `UUID` | FK -> `AudioTrack`, INDEX | |
| `segment_index` | `INTEGER` | NOT NULL | Zero-based sequential order (`UNIQUE (track_id, segment_index)`) |
| `locator_ids` | `JSONB` | NOT NULL | Ordered array of `blk_v1_*` / `trn_v1_*` covered by this chunk |
| `r2_audio_key` | `TEXT` | NULL | `public-audio/<track_id>/<idx>.m4a` or `private/<user_id>/audio/<track_id>/<idx>.m4a` |
| `audio_format` | `VARCHAR(16)` | Default `'aac'` | `aac` \| `mp3` \| `opus` |
| `duration_ms` | `INTEGER` | Default `0` | |
| `char_count` | `INTEGER` | Default `0` | Input characters billed/synthesized |
| `status` | `VARCHAR(16)` | NOT NULL | `queued` \| `synthesizing` \| `ready` \| `failed` \| `cancelled` |
| `retry_count` | `INTEGER` | Default `0` | Bounded retry counter |
| `error_code` | `VARCHAR(64)` | NULL | e.g., `provider_timeout`, `provider_rate_limit` |
| `timestamp_cues` | `JSONB` | Default `[]` | Array of `{ "locator_id": "blk_v1_...", "start_ms": 0, "end_ms": 3400, "word_cues"?: [...] }` |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

### `AudioPlaybackQueueItem` (PostgreSQL: `audio_playback_queue` — Zone B)
- `id` (UUID PK), `user_id` (UUID INDEX), `library_item_id` (UUID FK), `audio_mode` (`original` \| `translated`), `language` (BCP-47), `voice_id` (VARCHAR 64), `queue_order` (DOUBLE PRECISION fractional index), `last_locator_id` (VARCHAR 48, NULL), `last_offset_ms` (INTEGER Default 0), `updated_at` (TIMESTAMPTZ).
- `UNIQUE (user_id, library_item_id)`.

### `TTSUsageLedger` (PostgreSQL: `audio_tts_usage_ledger` — Zone B / Ops Telemetry)
- `id` (UUID PK), `user_id` (UUID INDEX), `track_id` (UUID FK), `segment_id` (UUID FK, NULL), `provider_name` (VARCHAR 32), `language` (VARCHAR 16), `char_count` (INTEGER), `duration_ms` (INTEGER), `cache_hit` (BOOLEAN), `latency_ms` (INTEGER), `estimated_cost_usd` (NUMERIC(10,6)), `billing_period` (CHAR(7), e.g., `'2026-12'`, INDEX), `created_at` (TIMESTAMPTZ).

## 3. Local iOS/iPadOS Schema (`GRDB.swift` SQLite WAL + FTS5)

Stored in the shared App Group container alongside `001` tables:
- `local_reading_preferences` (single-row mirror of `ReadingPreferences`)
- `local_annotations` (mirrors `Annotation` + `sync_status`: `synced` \| `pending_upsert` \| `pending_delete`)
- `local_annotations_fts` (SQLite **FTS5** virtual table indexing `quoted_text`, `note_body`, and parent article `title` for instant offline Notebook search)
- `local_audio_tracks` (cached `AudioTrack` metadata + `last_locator_id`, `last_offset_ms`)
- `local_audio_segments` (`track_id`, `segment_index`, `locator_ids_json`, `timestamp_cues_json`, `local_file_path`, `size_bytes`, `last_accessed_at` for LRU disk eviction)
- `local_audio_queue` (mirrors `AudioPlaybackQueueItem` for instant queue display and offline resume of cached segments)

## 4. Bidirectional `locator_id` Text-Audio Mapping

```text
  Reader Viewport (top visible blk_v1_0012_a9f01b2c)
       │                                      ▲
       │ Tap "Listen from here" / Tap block   │ Active audio time (segment_index + elapsed_ms)
       ▼                                      │ resolves timestamp_cues -> blk_v1_0012_a9f01b2c
  AudioPlaybackController ────────────────────┘
       │
       └──► Persists (progress_locator_id, audio_offset_ms) to GRDB + PATCH /v1/library/items/{id}/progress
```

- When switching `Original` <-> `Translated` TTS mid-article, the controller takes the current active `locator_id`, resolves the corresponding `AudioSegment` in the target language track containing that `locator_id`, and seeks to its cue `start_ms`.
- **Markdown-First Invariant (`ADR-0033`)**: Under `content_format = "markdown_v1"`, both native TextKit 2 paragraph rendering (`TextKit2ParagraphView`) and TTS chunk synthesis (`AudioPlayerController` / `audio/service.py`) operate on the AST-projected plain text (`plain_text` with Markdown syntax stripped and inline formatting represented as `NSAttributedString` attributes via `rich_spans`), guaranteeing exact UTF-16 `start_offset`/`end_offset` highlight anchoring, zero spoken Markdown delimiters, and unified `ArticleContentRepository` reads for translated TTS. Cross-revision re-anchoring uses explicit W3C quote/prefix/suffix verification (never silent re-anchoring).
