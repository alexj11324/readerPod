# Data Model: Global Content Discovery, Cold Start & Explainable Ranking

**Feature**: `002-discover-and-cold-start` | **Date**: 2026-12-09 (Discover V2 Revision) | **Spec**: [spec.md](spec.md)

> **2026-12-09 Discover V2 Schema Delta (`0004_discover_v2_jev_and_supply`)**:
> - `DiscoverySource`: adds `source_category`, `license_status` (`verified_commercial|verified_public_feed|unverified|restricted`, default `unverified`), `license_evidence_url`, `display_scope`, `discovery_method`, `feed_verified_at`, `daily_candidate_budget`, `is_withdrawn`; `poll_interval_minutes` default raised to `1440` (24h).
> - `CatalogItem`: `published_at` is now nullable (never backfilled with ingestion time; `discovered_at` tracks discovery timestamp separately), `quality_score` is now nullable (unassessed = `NULL`, never fabricated `0.92`), adds `quality_score_source`, `content_kind` (`article|x_article|x_post|podcast_episode|video`), `rights_state` (`metadata_only|public_or_licensed_full|authorized_private_full|partial_preview|access_restricted|transient_error|withdrawn`), `license_basis`, `content_hash`, `content_version`, `external_guid`, `audio_enclosure_url`, `duration_seconds`, `triage_action`, `canonical_duplicate_of`, `event_cluster_id`. Legacy `embedding` and `UserPreference.interest_embedding` remain nullable for safe compatibility only (zero writes/reads in Discover V2).
> - New Zone A / Governance tables: `CuratorProfile`, `ArticleDiscoveryEvidence`, `ArticleDecision` (persisted Jev classification/triage/composite score keyed by `(catalog_item, content_version, evidence_level, question_set_version)`), `ArticlePairRelation` (semantic dedup & directed related-value judgements), `DiscoverRecommendationSnapshot`, `DiscoverDailyRunLedger` (7-day zero-background-AI & cost audit), `ProviderCallLedger`.

## 1. Entity Relationship Overview

```text
[Zone A: Public Discovery Catalog & Aggregates]
DiscoverySource (1) ────< (N) DiscoveryCatalogItem (1) ──── (1) CanonicalArticle [visibility_zone='public']
                                   │
                                   ├──< (0..N) EditorialPick (Django Admin curated)
                                   ├──< (0..N) ExternalTrendSignal (HN API / permitted hotlists)
                                   └──< (0..N) PlatformEngagementSignal (aggregated, non-PII)

[Zone B: User-Private Personalization & Feedback]
User (1) ──── (0..1) UserDiscoveryPreference (interest_embedding, personalization_enabled)
  │
  ├──────────< (N) UserDiscoveryFeedback (not_interested: article | author | source | topic)
  └──────────< (N) EngagementEventDedup (unique user+article+event_type guard, Zone B internal only)
```

## 2. Core Entities (PlanetScale for Postgres + `pgvector`)

### `DiscoverySource` (PostgreSQL: `discovery_source` — Zone A, Django Admin Managed)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `source_kind` | `VARCHAR(24)` | NOT NULL | `rss` \| `hn_api` \| `editorial_seed` |
| `name` | `VARCHAR(255)` | NOT NULL | Human-readable publication/source name |
| `feed_url` | `TEXT` | UNIQUE, NOT NULL | Compliant public RSS/Atom or HN API endpoint |
| `site_domain` | `VARCHAR(255)` | NOT NULL, INDEX | e.g., `paulgraham.com`, `stratechery.com`, `news.ycombinator.com` |
| `default_topics` | `JSONB` | Default `[]` | Normalized topic slugs (e.g., `["technology", "ai", "essays"]`) |
| `language_hint` | `VARCHAR(16)` | Default `'en'` | BCP-47 fallback if detector confidence is low |
| `is_active` | `BOOLEAN` | Default `true`, INDEX | Toggleable in Django Admin |
| `poll_interval_minutes` | `INTEGER` | Default `60` | Adjusted via backoff on failures |
| `etag` / `last_modified` | `VARCHAR(255)` | NULL | Conditional GET headers |
| `consecutive_failures` | `INTEGER` | Default `0` | Drives exponential backoff |
| `last_polled_at` | `TIMESTAMPTZ` | NULL | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

### `DiscoveryCatalogItem` (PostgreSQL: `discovery_catalog_item` — Zone A)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `article_id` | `UUID` | UNIQUE, FK -> `CanonicalArticle` | MUST reference `visibility_zone = 'public'` AND `access_state = 'public_full'` |
| `source_id` | `UUID` | NULL, FK -> `DiscoverySource` | Primary originating source |
| `canonical_url` | `TEXT` | NOT NULL | Mirrored for fast projection |
| `url_hash` | `CHAR(64)` | UNIQUE, NOT NULL | SHA-256 of `canonical_url` for Zone A dedup |
| `title` | `TEXT` | NOT NULL | Original-language title |
| `summary` | `TEXT` | Default `''` | Clean original-language excerpt (<= 320 chars) |
| `cover_image_url` | `TEXT` | NULL | Sanitized/proxied Zone A R2 artwork URL |
| `authors` | `JSONB` | Default `[]` | `[{ "name": string, "slug": string }]` |
| `source_name` | `VARCHAR(255)` | NOT NULL | Publication display name |
| `source_domain` | `VARCHAR(255)` | NOT NULL, INDEX | Used for per-domain diversity caps |
| `detected_language` | `VARCHAR(16)` | NOT NULL, INDEX | BCP-47 tag (e.g., `en`, `zh-Hans`, `ja`) |
| `topics` | `JSONB` | Default `[]`, GIN INDEX | Normalized topic slugs |
| `reading_time_minutes` | `INTEGER` | Default `5` | Derived from `CanonicalArticle.word_count` |
| `published_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | Used for freshness decay |
| `quality_score` | `FLOAT` | `0.0`..`1.0`, INDEX | Extraction completeness & editorial quality gate |
| `is_timeless_classic` | `BOOLEAN` | Default `false`, INDEX | Eligible for `Timeless Classics` carousel |
| `is_dead_link` | `BOOLEAN` | Default `false`, INDEX | Set `true` by dead-link probe on 404/410/paywall conversion |
| `is_suppressed` | `BOOLEAN` | Default `false`, INDEX | Manual Django Admin suppression switch |
| `last_checked_at` | `TIMESTAMPTZ` | NULL | Last dead-link verification timestamp |
| `embedding` | `vector(1536)` | NULL, HNSW/vectorscale INDEX | Optional semantic recall embedding (PlanetScale `pgvector`) |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Zone A Integrity Invariant**: A database check / application guard enforces that `DiscoveryCatalogItem` can ONLY be created for `CanonicalArticle` rows where `visibility_zone = 'public'` and `access_state = 'public_full'`. If an article is later reclassified as `paywall_preview` or `fetch_failed`, `is_dead_link` / `is_suppressed` is immediately flipped to `true`.

### `EditorialPick` (PostgreSQL: `discovery_editorial_pick` — Zone A, Django Admin Managed)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `catalog_item_id` | `UUID` | FK -> `DiscoveryCatalogItem` | |
| `section_key` | `VARCHAR(32)` | NOT NULL, INDEX | `top_picks` \| `timeless_classics` |
| `curator_note` | `VARCHAR(200)` | Default `''` | Optional concise editorial context |
| `priority` | `INTEGER` | Default `100` | Lower number = higher placement |
| `starts_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | Schedule activation window |
| `ends_at` | `TIMESTAMPTZ` | NULL, INDEX | Optional expiry |
| `is_active` | `BOOLEAN` | Default `true` | |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

### `ExternalTrendSignal` (PostgreSQL: `discovery_external_trend_signal` — Zone A)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `catalog_item_id` | `UUID` | FK -> `DiscoveryCatalogItem` | |
| `provider` | `VARCHAR(32)` | NOT NULL, INDEX | `hacker_news` (extensible to other permitted public hotlists) |
| `external_item_id` | `VARCHAR(64)` | NOT NULL | e.g., HN story ID |
| `external_rank` | `INTEGER` | NOT NULL | Rank at capture time |
| `external_score` | `INTEGER` | Default `0` | Upvotes / points at capture time |
| `captured_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | |

### `PlatformEngagementSignal` (PostgreSQL: `discovery_engagement_signal` — Zone A Aggregate)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `catalog_item_id` | `UUID` | FK -> `DiscoveryCatalogItem` | |
| `window_bucket` | `VARCHAR(16)` | NOT NULL | `24h` \| `7d` |
| `unique_valid_reads` | `INTEGER` | Default `0` | Deduplicated unique users with valid read dwell |
| `unique_completions` | `INTEGER` | Default `0` | |
| `unique_favorites` | `INTEGER` | Default `0` | |
| `unique_highlights` | `INTEGER` | Default `0` | |
| `unique_shares` | `INTEGER` | Default `0` | |
| `unique_valid_listens` | `INTEGER` | Default `0` | |
| `decayed_score` | `DOUBLE PRECISION` | Default `0.0`, INDEX | Weighted + exponentially time-decayed score |
| `meets_min_threshold` | `BOOLEAN` | Default `false`, INDEX | `true` only when unique-user threshold is met (prevents fabricated trending) |
| `computed_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (catalog_item_id, window_bucket)`.

### `EngagementEventDedup` (PostgreSQL: `discovery_engagement_dedup` — Zone B Internal)
- `id` (UUID PK), `user_id` (UUID, INDEX), `catalog_item_id` (UUID, INDEX), `event_type` (`valid_read` \| `completion` \| `favorite` \| `highlight` \| `share` \| `valid_listen`), `is_anomaly_flagged` (BOOLEAN), `created_at` (TIMESTAMPTZ).
- `UNIQUE (user_id, catalog_item_id, event_type)` — guarantees one user cannot inflate trending scores by repeating events. Purged on user account deletion (`006`).

### `UserDiscoveryPreference` (PostgreSQL: `discovery_user_preference` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `user_id` | `UUID` | PK, FK -> `User` | Strict tenant boundary |
| `personalization_enabled` | `BOOLEAN` | Default `true` | Instant disable switch |
| `preferred_topics` | `JSONB` | Default `[]` | Explicit user-selected topic slugs |
| `interest_embedding` | `vector(1536)` | NULL | Centroid of recent valid reads/favorites (cleared on reset) |
| `last_reset_at` | `TIMESTAMPTZ` | NULL | Signals prior to this timestamp are ignored for personalization |
| `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

### `UserDiscoveryFeedback` (PostgreSQL: `discovery_user_feedback` — Zone B)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `user_id` | `UUID` | NOT NULL, INDEX | Strict tenant boundary |
| `target_type` | `VARCHAR(16)` | NOT NULL | `article` \| `author` \| `source` \| `topic` |
| `target_value` | `VARCHAR(255)` | NOT NULL | UUID (for `article`) or normalized slug/domain |
| `feedback_kind` | `VARCHAR(24)` | Default `'not_interested'` | |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (user_id, target_type, target_value)`.

## 3. Caching & Local iOS/iPadOS Schema

### Cloudflare KV Edge Cache (Zone A Cold-Start Only)
- Key: `discover:cold_start:v1:<lang_or_orig>` (TTL: 5 minutes) — caches the non-personalized cold-start `Top Picks`, `Trending`, and `Timeless Classics` section payloads so anonymous and first-launch users get sub-100ms edge responses without waking Django Containers unnecessarily.

### Local iOS/iPadOS `GRDB.swift` Snapshot Tables
- `local_discover_sections` (`section_key` PK, `position`, `title`, `subtitle`, `layout`, `fetched_at`)
- `local_discover_cards` (`section_key`, `position`, `catalog_item_id`, `article_id`, `payload_json`, `is_dismissed_locally`) — enables instant cold open and offline Discover browsing without blank spinners.

## 4. Section Assembly & Fallback Rules

```text
Section              | Personalized Source (when enabled + history)         | Cold-Start / Fallback (Honest Labels)
---------------------+------------------------------------------------------+-----------------------------------------------
top_picks            | Active EditorialPick (section='top_picks')           | Same ("Editorial Pick")
for_you              | pgvector + topic/author affinity + diversity cap     | Omitted if anonymous/disabled; or explicit preferred_topics
because_you_read     | pgvector nearest neighbors to recent anchor article  | Omitted if no eligible anchor article
trending             | PlatformEngagementSignal (meets_min_threshold=true)  | ExternalTrendSignal ("External Trending: HN") or EditorialPick
favorite_authors     | Recent Zone A articles from followed/read authors    | Omitted if user has no followed/read authors
timeless_classics    | EditorialPick (section='timeless_classics') + flags  | Same ("Timeless Classic")
```
- **Diversity Cap**: Within any single carousel (default 10–12 cards), at most 2 cards (<= 25%) may come from the same `source_domain` or author.
- **Suppression Rule**: Any card matching `UserDiscoveryFeedback` (`article`, `author`, `source`, or `topic`), `is_dead_link = true`, or `is_suppressed = true` is filtered out before response assembly.
