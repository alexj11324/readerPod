# Data Model: Grounded AI Co-Reader & Verifiable Citations

**Feature**: `005-ai-co-reader` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

## 1. Entity Relationship Overview

```text
User (1) ──┬──< (N) CoReaderThread (Zone B) ──> (1) LibraryItem ──> (1) CanonicalArticle (content_version)
           │           │
           │           └──< (N) CoReaderMessage (JSONB citations[] & external_sources[])
           │
           └──< (N) CoReaderUsageLedger (Zone B / Ops Telemetry) ──> (1) CoReaderMessage
```

## 2. Core Entities (PlanetScale for Postgres — Zone B)

### `CoReaderThread` (PostgreSQL: `ai_companion_thread`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict Zone B tenant isolation |
| `library_item_id` | `UUID` | FK -> `LibraryItem`, INDEX | Scoped to user's saved item |
| `article_id` | `UUID` | FK -> `CanonicalArticle`, INDEX | |
| `content_version` | `INTEGER` | NOT NULL | Canonical block version used to validate `locator_id` citations |
| `title` | `VARCHAR(255)` | Default `''` | Derived from first user question or selected term |
| `allow_external_context` | `BOOLEAN` | Default `true` | `false` enforces strict "Article Only" mode |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |
| `deleted_at` | `TIMESTAMPTZ` | NULL | Soft-delete tombstone for sync & user erasure |

**Indexes**: `(user_id, library_item_id, deleted_at, updated_at DESC)`.

### `CoReaderMessage` (PostgreSQL: `ai_companion_message`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `thread_id` | `UUID` | FK -> `CoReaderThread`, INDEX | |
| `user_id` | `UUID` | NOT NULL, INDEX | Denormalized for fast row-level authorization |
| `role` | `VARCHAR(16)` | NOT NULL | `user` \| `assistant` |
| `action_kind` | `VARCHAR(24)` | NOT NULL | `qa` \| `explain_term` \| `background` \| `followup` |
| `response_language` | `VARCHAR(16)` | NOT NULL | Requested/preferred BCP-47 language (`en`, `zh-Hans`, `ja`, etc.) |
| `selected_locator_ids` | `JSONB` | Default `[]` | Ordered `blk_v1_*` / `trn_v1_*` IDs highlighted by user when asking |
| `selected_quote` | `TEXT` | Default `''` | Optional highlighted text excerpt |
| `content_markdown` | `TEXT` | Default `''` | Sanitized answer body with verified inline citation markers (`[1]`, `[2]`) |
| `answer_sections` | `JSONB` | Default `[]` | Structured array separating `evidence_kind`: `in_article` \| `external_retrieval` \| `general_context` |
| `citations` | `JSONB` | Default `[]` | Verified `CitationClaim[]` (all strictly validated against `article_id` + `content_version`) |
| `external_sources` | `JSONB` | Default `[]` | Optional `ExternalSourceRef[]` for retrieved external context |
| `status` | `VARCHAR(16)` | NOT NULL | `streaming` \| `completed` \| `cancelled` \| `failed` |
| `verification_status` | `VARCHAR(24)` | NOT NULL | `all_verified` \| `stripped_invalid` \| `no_citations` \| `not_applicable` |
| `stripped_citation_count` | `INTEGER` | Default `0` | Count of hallucinated/unmatched citations removed by Grounding Gate |
| `error_code` | `VARCHAR(64)` | NULL | e.g., `gateway_timeout`, `model_refusal`, `quota_exceeded` |
| `idempotency_key` | `VARCHAR(128)` | NULL, INDEX | Deduplicates retried submissions |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

#### Embedded JSONB Schemas

**`CitationClaim` (strictly in-article evidence)**:
```json
{
  "citation_index": 1,
  "locator_id": "blk_v1_0014_9a2c4e10",
  "evidence_kind": "in_article",
  "quoted_snippet": "The core bottleneck is memory bandwidth rather than raw FLOPs.",
  "verified": true
}
```
- **Invariant**: No `CitationClaim` with `verified: false` or an unresolvable `locator_id` may be persisted into `citations[]` or delivered to the client; invalid model citations are stripped, counted in `stripped_citation_count`, and flagged via `verification_status = "stripped_invalid"`.

**`ExternalSourceRef` (optional external context)**:
```json
{
  "ref_index": 1,
  "evidence_kind": "external_retrieval",
  "title": "Memory Wall — Computer Architecture Reference",
  "url": "https://example.org/memory-wall",
  "domain": "example.org",
  "disclaimer": "External context outside this article"
}
```

### `CoReaderUsageLedger` (PostgreSQL: `ai_companion_usage_ledger`)
- `id` (UUID PK), `user_id` (UUID INDEX), `thread_id` (UUID FK), `message_id` (UUID FK), `gateway_provider` (VARCHAR 32, e.g., `google-ai-studio`, `openai`, `anthropic`, `workers-ai`), `gateway_model` (VARCHAR 64), `prompt_tokens` (INTEGER), `completion_tokens` (INTEGER), `ttft_ms` (INTEGER, NULL), `latency_ms` (INTEGER), `stripped_citations` (INTEGER Default 0), `external_retrieval_used` (BOOLEAN Default false), `estimated_cost_usd` (NUMERIC(10,6)), `billing_period` (CHAR(7), INDEX), `created_at` (TIMESTAMPTZ).

## 3. Local iOS/iPadOS Schema (`GRDB.swift` SQLite WAL)

Stored in the shared App Group container for offline read-only history:
- `local_co_reader_threads` (`id`, `library_item_id`, `article_id`, `content_version`, `title`, `allow_external_context`, `updated_at`)
- `local_co_reader_messages` (`id`, `thread_id`, `role`, `action_kind`, `response_language`, `selected_locator_ids_json`, `content_markdown`, `answer_sections_json`, `citations_json`, `external_sources_json`, `verification_status`, `stripped_citation_count`, `status`, `created_at`)

## 4. Citation Grounding Gate Pipeline

```text
  CanonicalArticle Markdown + Sidecar (`ArticleContentRepository` -> `valid_locator_set` + `locator_aliases`)
               │
               ▼
  Compact Locator-Tagged Markdown AI Context (`[blk_v1_...] ...`) -> Cloudflare AI Gateway (/compat)
               │
               ▼
  Server Citation Grounding Gate (`grounding.py` / Edge `ai/folio-chat.ts` structured-output normalization):
    1. Parse candidate citations -> resolve `locator_aliases` & verify `locator_id` in `valid_locator_set`
    2. Verify `quoted_snippet` fuzzy/substring overlap against target AST-projected plain text
    3. Strip invalid/hallucinated citation markers from `content_markdown`
    4. Set `verification_status` (`all_verified` | `stripped_invalid` | `no_citations`)
    5. Tag every answer section with `evidence_kind` (`in_article` | `external_retrieval` | `general_context`)
               │
               ▼
  Client Defensive Validator (`FolioGroundingGate` / `CitationGroundingValidator`):
    - Re-checks every `citation.locator_id` against local `ContentBlock` / `TranscriptSegment` set
    - Drops any stale/unresolvable chip before SwiftUI render (0 broken taps possible)
```

## 5. AI SDK Structured Output Schemas (Issue #107 Migration)

These are validated generation contracts, not new persisted entities. Cache storage remains keyed by the existing translation/Summary/entity cache namespaces.

### `block_translations` (`Output.array`)

AI SDK serializes root arrays as an object containing an `elements` array. Each element is validated before use:

```json
{
  "elements": [
    {
      "locator_id": "blk_v1_0001_47000001",
      "translated_text": "完整的译文段落……"
    }
  ]
}
```

- `locator_id`: exact canonical source block locator, non-empty, max 160 chars.
- `translated_text`: complete translated block text, non-empty.
- Elements are emitted progressively only after schema validation through `elementStream`; malformed or omitted elements never enter R2 cache.

### `entity_resolution` (`Output.object`)

```json
{
  "display_name": "Example Author",
  "is_personal_site": true,
  "feed_url": "https://example.com/feed.xml",
  "avatar_url": "https://example.com/avatar.png"
}
```

- `display_name`: canonical person/publication display name, 2–80 chars.
- `is_personal_site`: boolean classification used by author/publication registry logic.
- `feed_url` / `avatar_url`: optional bounded URL strings; invalid or unavailable structured output falls back to deterministic HTML metadata extraction.
