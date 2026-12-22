# Data Model: Global Content Discovery, Cold Start & Explainable Ranking

**Feature**: `002-discover-and-cold-start` | **Date**: 2026-12-09 (Discover V2 Revision) | **Spec**: [spec.md](spec.md)

**FR-019 refresh.** No schema change. The two-rail projection uses an additional `:personalized` suffix in the existing per-user, per-limit snapshot scope. Both summaries follow the same preference, dismissal and reset invalidations; neither is a source of authorization.

> **2026-12-09 Discover V2 Schema Delta (`0004_discover_v2_jev_and_supply`)**:
> - `DiscoverySource`: adds `source_category`, `display_scope`, `discovery_method`, `feed_verified_at`, `daily_candidate_budget`, `is_withdrawn` (no license metadata or license gate; activation is operational only); `poll_interval_minutes` default raised to `1440` (24h).
> - `CatalogItem`: `published_at` is now nullable (never backfilled with ingestion time; `discovered_at` tracks discovery timestamp separately), `quality_score` is now nullable (unassessed = `NULL`, never fabricated `0.92`), adds `quality_score_source`, `content_kind` (`article|x_article|x_post|podcast_episode|video`), `rights_state` (`metadata_only|public_or_licensed_full|authorized_private_full|partial_preview|access_restricted|transient_error|withdrawn`), `rights_basis`, `content_hash`, `content_version`, `external_guid`, `audio_enclosure_url`, `duration_seconds`, `triage_action`, `canonical_duplicate_of`, `event_cluster_id`. Legacy embedding vector runtime paths and schema columns are removed; Discover uses bounded SQL + persisted TypeSafe Jev decisions only.
> - New Zone A / Governance tables: `CuratorProfile`, `ArticleDiscoveryEvidence`, `ArticleDecision` (persisted Jev classification/triage/composite score keyed by `(catalog_item, content_version, evidence_level, question_set_version)`), `ArticlePairRelation` (semantic dedup & directed related-value judgements), `DiscoverRecommendationSnapshot`, `DiscoverDailyRunLedger` (7-day zero-background-AI & cost audit), `ProviderCallLedger`.

> **2026-12-09 Author Registry V2 Schema Delta (`0005_author_registry_v2`, `ADR-0020`)**:
> - `PublisherProfile` (`discovery_publisher_profile`): adds `is_multi_author` (`BOOLEAN`, default `false`) and `rsshub_namespace` (`VARCHAR`, default `""`).
> - `AuthorProfile` (`discovery_author_profile`): adds `enrichment_layer` (`VARCHAR`, default `"pending"`), `enrichment_status` (`VARCHAR`, default `"pending"`), `last_enriched_at` (`TIMESTAMPTZ`, nullable), and `article_count` (`INTEGER`, default `0`).
> - New Zone A Author Registry tables: `AuthorIdentity` (`discovery_author_identity`), `AuthorArticle` (`discovery_author_article`), and `AuthorEnrichmentJob` (`discovery_author_enrichment_job`).
> - `DiscoveryCatalogItem.authors` and Discover card payloads carry optional additive `author_id` + `avatar_url` per author plus top-level `primary_author_id` + `author_avatar_url` hydrated from `AuthorProfile` for Frame-0 avatar rendering.
> - Edge R2 Read-Through Index (`authors/by-id/<author_id>.json`, `authors/by-key/<domain>::<normalized_name>.json`), R2 Avatar Mirror/CDN (`authors/avatars/<sha256>.<ext>` via `GET /v1/authors/avatar/{key}`), `IMPORT_QUEUE` `kind="author_enrich"`, and iOS `author_directory_v3.json` enforce strict multi-author isolation with zero bare-domain cache poisoning.

## 1. Entity Relationship Overview

```text
[Zone A: Public Discovery Catalog & Aggregates]
DiscoverySource (1) ────< (N) DiscoveryCatalogItem (1) ──── (1) CanonicalArticle [visibility_zone='public']
                                   │
                                   ├──< (0..N) EditorialPick (Django Admin curated)
                                   ├──< (0..N) ExternalTrendSignal (HN API / permitted hotlists)
                                   └──< (0..N) PlatformEngagementSignal (aggregated, non-PII)

[Zone A: Author & Publisher Registry V2 (ADR-0020)]
PublisherProfile (domain UNIQUE, is_multi_author, rsshub_namespace)
AuthorProfile (author_id PK, enrichment_layer, enrichment_status, article_count)
   ├──< (0..N) AuthorIdentity (domain, platform, profile_slug, profile_url_hash, rsshub_route, feed_url)
   ├──< (0..N) AuthorArticle (canonical_url, url_hash, acquisition_layer -> optional CatalogItem / CanonicalArticle)
   └──< (0..N) AuthorEnrichmentJob (idempotency_key UNIQUE, status, layer_used, firecrawl_endpoints_used)

[Zone B: User-Private Personalization & Feedback]
User (1) ──── (0..1) UserDiscoveryPreference (personalization_enabled)
  │
  ├──────────< (N) UserDiscoveryFeedback (not_interested: article | author | source | topic)
  └──────────< (N) EngagementEventDedup (unique user+article+event_type guard, Zone B internal only)
```

## 2. Core Entities (PlanetScale for Postgres bounded SQL indexes)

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
| `article_id` | `UUID` | UNIQUE, FK -> `CanonicalArticle` | References a public article. Metadata and preview rows do not grant full-text access. |
| `source_id` | `UUID` | NULL, FK -> `DiscoverySource` | Primary originating source |
| `canonical_url` | `TEXT` | NOT NULL | Mirrored for fast projection |
| `url_hash` | `CHAR(64)` | UNIQUE, NOT NULL | SHA-256 of `canonical_url` for Zone A dedup |
| `title` | `TEXT` | NOT NULL | Original-language title |
| `summary` | `TEXT` | Default `''` | Clean original-language excerpt (<= 320 chars) |
| `cover_image_url` | `TEXT` | NULL | Sanitized/proxied Zone A R2 artwork URL |
| `authors` | `JSONB` | Default `[]` | `[{ "name": string, "slug": string, "author_id"?: UUID, "avatar_url"?: string }]` (hydrated from `AuthorProfile` in Discover responses alongside card-level `primary_author_id` and `author_avatar_url`) |
| `source_name` | `VARCHAR(255)` | NOT NULL | Publication display name |
| `source_domain` | `VARCHAR(255)` | NOT NULL, INDEX | Used for per-domain diversity caps |
| `detected_language` | `VARCHAR(16)` | NOT NULL, INDEX | BCP-47 tag (e.g., `en`, `zh-Hans`, `ja`) |
| `topics` | `JSONB` | Default `[]`, GIN INDEX | Normalized topic slugs |
| `reading_time_minutes` | `INTEGER` | Default `5` | Derived from `CanonicalArticle.word_count` |
| `published_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | Used for freshness decay |
| `quality_score` | `FLOAT` | `0.0`..`1.0`, INDEX | Extraction completeness & editorial quality gate |
| `is_timeless_classic` | `BOOLEAN` | Default `false`, INDEX | Eligible for `Timeless Classics` carousel |
| `is_dead_link` | `BOOLEAN` | Default `false`, INDEX | Admin or intake hold. No probing after article admission. |
| `is_suppressed` | `BOOLEAN` | Default `false`, INDEX | Manual Django Admin suppression switch |
| `last_checked_at` | `TIMESTAMPTZ` | NULL | Historical observation only. Never schedules a check. |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Zone A integrity.** Catalog metadata can reference a public `CanonicalArticle` with `public_full`, `metadata_only` or `paywall_preview` access. A preview never authorizes full-text publication. First admission requires independent public evidence. A subsequent feed failure does not change an admitted article's status.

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

---

## 2B. Author & Publisher Registry V2 Entities (Migration `0005_author_registry_v2` — Zone A, `ADR-0020`)

All Author & Publisher Registry tables store strictly **Zone A public metadata** (never Zone B private user records or Zone C paywalled article bodies).

### `PublisherProfile` (PostgreSQL: `discovery_publisher_profile` — Zone A)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `domain` | `VARCHAR(255)` | UNIQUE, NOT NULL, INDEX | Normalized lowercase host without `www.` |
| `display_name` | `VARCHAR(255)` | NOT NULL | Canonical publication display name |
| `is_multi_author` | `BOOLEAN` | Default `false` | **V2 (`0005`)**: Derived from web/schema/feed signals (never hardcoded editorial whitelists); blocks bare-domain author fallback |
| `rsshub_namespace` | `VARCHAR(128)` | Default `''` | **V2 (`0005`)**: Resolved RSSHub community namespace (when applicable) |
| `logo_source_url` | `VARCHAR(1000)` | Default `''` | Publisher logo (never substituted as a human author portrait per `ADR-0012`) |
| `logo_r2_key` | `VARCHAR(512)` | Default `''` | R2-cached first-party publisher logo key |
| `logo_source` | `VARCHAR(64)` | Default `''` | Provenance (`json_ld_org_logo`, `apple_touch_icon`, etc.) |
| `logo_cache_allowed` | `BOOLEAN` | Default `false` | |
| `feed_url` | `VARCHAR(1000)` | Default `''` | Canonical publication RSS/Atom/JSON feed URL |
| `verified_at` | `TIMESTAMPTZ` | NULL | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

### `AuthorProfile` (PostgreSQL: `discovery_author_profile` — Zone A)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Canonical `author_id` exposed across Django, Edge Worker, and iOS |
| `display_name` | `VARCHAR(255)` | NOT NULL, INDEX | Human display name |
| `normalized_name` | `VARCHAR(255)` | NOT NULL, INDEX | NFKC lowercase whitespace-collapsed canonical key |
| `bio` | `TEXT` | Default `''` | Author bio / description |
| `personal_website` | `VARCHAR(1000)` | Default `''` | Verified personal homepage (empty for multi-author-only staff writers) |
| `primary_domain` | `VARCHAR(255)` | Default `''`, INDEX | Primary normalized host; paired with `normalized_name` in `idx_author_norm_name_domain` |
| `same_as_urls` | `JSONB` | Default `[]` | Canonicalized cross-domain identity URLs (GitHub, Mastodon, X, Wikipedia, personal site) |
| `social_handles` | `JSONB` | Default `{}` | Structured handle map (`{"github": "...", "x": "..."}`) |
| `avatar_source_url` | `VARCHAR(1000)` | Default `''` | Upstream verified portrait source URL |
| `avatar_r2_key` | `VARCHAR(512)` | Default `''` | R2 mirrored portrait key (`authors/avatars/<sha256>.<ext>`) |
| `avatar_source` | `VARCHAR(64)` | Default `''` | Provenance (`json_ld_author_image`, `rss_author_avatar`, `firecrawl_json`, `wikipedia_portrait`, etc.) |
| `avatar_license` | `VARCHAR(128)` | Default `''` | `first_party` \| `cc0` \| `public_domain` \| `cc_by` \| `cc_by_sa` \| `platform_profile` \| `unknown` |
| `avatar_attribution` | `VARCHAR(255)` | Default `''` | Required attribution string for CC/Wikimedia portraits |
| `avatar_cache_allowed` | `BOOLEAN` | Default `false` | `true` only for cache-permitted licenses (`ADR-0012`) |
| `feed_url` | `VARCHAR(1000)` | Default `''` | Canonical author RSS/Atom/JSON/RSSHub feed URL |
| `identity_conflict` | `BOOLEAN` | Default `false`, INDEX | `true` when same-name cross-domain ambiguity cannot be resolved safely (fail-closed) |
| `enrichment_layer` | `VARCHAR(32)` | Default `'pending'` | **V2 (`0005`)**: `pending` \| `rsshub` \| `native_rss` \| `firecrawl_cloud` \| `hybrid` \| `registry_cache` |
| `enrichment_status` | `VARCHAR(32)` | Default `'pending'` | **V2 (`0005`)**: `pending` \| `completed` \| `partial` \| `stale_refreshing` \| `failed` |
| `last_enriched_at` | `TIMESTAMPTZ` | NULL | **V2 (`0005`)**: Records last enrichment; age does not authorize re-enrichment of a complete author |
| `article_count` | `INTEGER` | Default `0` | **V2 (`0005`)**: Denormalized count of deduplicated `AuthorArticle` rows |
| `verified_at` | `TIMESTAMPTZ` | NULL | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Lookup Priority & Multi-Author Isolation Invariant**:
1. Lookup order is strictly: (a) `author_id` UUID -> (b) `AuthorIdentity` `(domain, profile_url_hash / profile_slug)` -> (c) `same_as_urls` overlap -> (d) exact `(normalized_name, primary_domain)` match.
2. Bare-domain lookup MUST NEVER resolve an individual writer on a multi-author publication (`is_multi_author = true` / `is_personal_site = false`) or return a profile whose `display_name` conflicts with the requested author.
3. Cross-domain same-name merges without overlapping `same_as_urls` MAY invoke TypeSafe Jev (`is_same_person`); if unconfigured, over budget, or uncertain, records remain separate with `identity_conflict = true`.

### `AuthorIdentity` (PostgreSQL: `discovery_author_identity` — Zone A, New in `0005`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `author_id` | `UUID` | NOT NULL, FK -> `AuthorProfile` (`CASCADE`) | Owning canonical person entity |
| `domain` | `VARCHAR(255)` | NOT NULL, INDEX | Normalized host for this identity surface |
| `platform` | `VARCHAR(64)` | Default `'web'` | e.g., `web`, `substack`, `medium`, `github`, `x`, `rsshub` |
| `profile_slug` | `VARCHAR(255)` | Default `''` | Publication-scoped author slug (e.g., `/profile/oliver-bullough`) |
| `profile_url` | `TEXT` | Default `''` | Canonical author profile URL on `domain` |
| `profile_url_hash` | `CHAR(64)` | Default `''`, INDEX | SHA-256 of normalized `profile_url` |
| `rsshub_route` | `VARCHAR(512)` | Default `''` | Resolved RSSHub route path (Layer 1) |
| `feed_url` | `TEXT` | Default `''` | Per-identity RSS/Atom/JSON feed URL |
| `verified_at` | `TIMESTAMPTZ` | NULL | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: Partial `UNIQUE (domain, profile_url_hash)` where `profile_url_hash <> ''`.

### `AuthorArticle` (PostgreSQL: `discovery_author_article` — Zone A, New in `0005`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `author_id` | `UUID` | NOT NULL, FK -> `AuthorProfile` (`CASCADE`) | Owning canonical author |
| `canonical_url` | `TEXT` | NOT NULL | Normalized article URL |
| `url_hash` | `CHAR(64)` | NOT NULL, INDEX | SHA-256 of `canonical_url` |
| `title` | `TEXT` | NOT NULL | Original-language article title |
| `summary` | `TEXT` | Default `''` | Original publisher/feed excerpt (never AI-synthesized) |
| `source_domain` | `VARCHAR(255)` | NOT NULL, INDEX | Normalized host of the article |
| `cover_image_url` | `TEXT` | Default `''` | Optional article artwork URL |
| `published_at` | `TIMESTAMPTZ` | NULL | Honest publish timestamp (`NULL` when unknown) |
| `reading_time_minutes` | `INTEGER` | Default `5` | Estimated reading time |
| `acquisition_layer` | `VARCHAR(32)` | Default `'rsshub'` | `rsshub` \| `native_rss` \| `firecrawl_cloud` \| `discover` \| `extract` |
| `catalog_item_id` | `UUID` | NULL, FK -> `DiscoveryCatalogItem` (`SET NULL`) | Optional link to Discover catalog entry |
| `canonical_article_id` | `UUID` | NULL, FK -> `CanonicalArticle` (`SET NULL`) | Optional link to Zone A canonical article |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | NOT NULL | |

**Uniqueness**: `UNIQUE (author_id, url_hash)`.

### `AuthorEnrichmentJob` (PostgreSQL: `discovery_author_enrichment_job` — Zone A, New in `0005`)
| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | |
| `author_id` | `UUID` | NULL, FK -> `AuthorProfile` (`SET NULL`) | Populated once resolved/upserted |
| `requested_name` | `VARCHAR(255)` | NOT NULL | Author name requested for enrichment |
| `requested_domain` | `VARCHAR(255)` | NOT NULL | Normalized host requested for enrichment |
| `requested_article_url` | `TEXT` | Default `''` | Optional triggering article URL |
| `status` | `VARCHAR(24)` | NOT NULL | `queued` \| `running` \| `completed` \| `partial` \| `failed` |
| `layer_used` | `VARCHAR(32)` | Default `''` | `rsshub` \| `native_rss` \| `firecrawl_cloud` \| `hybrid` |
| `firecrawl_endpoints_used` | `JSONB` | Default `[]` | Subset of `["search", "scrape_json", "map", "batch_scrape", "crawl", "monitor"]` |
| `articles_discovered` | `INTEGER` | Default `0` | Count of deduplicated articles discovered in this run |
| `error_message` | `TEXT` | Default `''` | Non-fatal failure diagnostics |
| `idempotency_key` | `VARCHAR(160)` | UNIQUE, NOT NULL | Prevents duplicate concurrent/daily enrichment runs |
| `started_at` | `TIMESTAMPTZ` | NULL | |
| `completed_at` | `TIMESTAMPTZ` | NULL | |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | |

## 3. Caching, Queue & Local iOS/iPadOS Schema

### Cloudflare KV Edge Cache (Zone A Cold-Start Only)
- Key: `discover:cold_start:v1:<lang_or_orig>` (TTL: 5 minutes) — caches the non-personalized cold-start `Top Picks`, `Trending`, and `Timeless Classics` section payloads so anonymous and first-launch users get sub-100ms edge responses without waking Django Containers unnecessarily.

### Cloudflare R2 Author Registry Index & Avatar Mirror/CDN (Zone A, `ADR-0020`)
- `authors/by-id/<author_id>.json` — Full `AuthorRegistryRecord` JSON for `< 100ms` O(1) read-through (`GET /v1/authors/{author_id}` and `GET /v1/authors/resolve`), with 24h freshness classification, not age-triggered enrichment. Detail and resolve keep the `stale_while_revalidate` field false on cached responses, even when the HTTP cache policy is `STALE`. The read-only batch response retains its existing age-derived bit. A direct read of a failed cold-start stub (`source=cold_start_zero_verification`) may queue a non-forced repair only after the freshness window, at most once per 24-hour dedup window, independent of the article URL through which the profile was found. Registry articles carry canonical `content_kind` (`article|book|podcast|newsletter|x_article|video`); textual bibliography targets count only `article`, `newsletter`, and verified long-form `x_article` entries.
- `authors/by-key/<domain>::<normalized_name>.json` — Composite writer index record guaranteeing strict multi-author isolation (never keyed by bare domain for multi-author publications).
- `authors/avatars/<sha256>.<ext>` — R2-mirrored author portraits (permitted licenses only per `ADR-0012`, image magic-byte & `Content-Type` validated, `<= 2 MB` size cap), served via `GET /v1/authors/avatar/{key}` with `Cache-Control: public, max-age=604800, immutable`.

### Substack feed retention (Issue #12)

The current public RSS response is a rolling input window. The existing `AuthorArticle` key and canonical catalog URL remain the deduplication keys. Missing entries in a later response do not imply deletion. Preserve previously stored articles and their attribution even when their original source was a historical archive. A legacy Substack cursor in `next_archive_urls` carries no authority to resume remote acquisition. Ignore it when deciding whether more work is available, without discarding unrelated source cursors or the verified RSS URL.

### Cloudflare Queue (`IMPORT_QUEUE`) Async Enrichment Message
- Discriminator: `kind: "author_enrich"`
- Schema: `{ "kind": "author_enrich", "author_id"?: UUID, "author_name": string, "domain": string, "article_url"?: string, "profile_url"?: string, "force_refresh"?: boolean, "idempotency_key": string, "enqueued_at": ISO8601 }`
- For Substack bibliography updates, use native RSS and the persistent registry only. Previously queued jobs must honor the current acquisition rules.
- Scope invariant for other sources: Strictly resolves author metadata, avatar mirror, identities, and bibliography via Layer 1 (`RSSHub / Native RSS`) -> Layer 2 (`Firecrawl Cloud`) -> Layer 3 (`R2 + Django POST /v1/authors/upsert`) + optional Jev `is_same_person` disambiguation. Zero translation, summary, TTS, STT, or embedding calls.

### Local iOS/iPadOS `GRDB.swift` Snapshot & Author Directory Schema
- `local_discover_sections` (`section_key` PK, `position`, `title`, `subtitle`, `layout`, `fetched_at`)
- `local_discover_cards` (`section_key`, `position`, `catalog_item_id`, `article_id`, `payload_json`, `is_dismissed_locally`) — stores pre-resolved `authors[].author_id`, `authors[].avatar_url`, `primary_author_id`, and `author_avatar_url` for Frame-0 avatar display offline and on cold open.
- `author_directory_v3.json` (migrated from `author_directory_v2.json`): caches `AuthorEntityProfile` keyed by `"id:<author_id>"` and composite `"writer:<domain>:<normalized_author_name>"` (and bare domain ONLY when `isPersonalSite == true`). First-load v2 -> v3 migration explicitly purges any legacy bare-domain entry where `isPersonalSite == false` to eliminate cross-author cache poisoning permanently.

## 4. Section Assembly & Fallback Rules

```text
Section              | Personalized Source (when enabled + history)         | Cold-Start / Fallback (Honest Labels)
---------------------+------------------------------------------------------+-----------------------------------------------
top_picks            | Active EditorialPick (section='top_picks')           | Same ("Editorial Pick")
for_you              | bounded SQL + Jev/topic/author affinity + diversity cap     | Omitted if anonymous/disabled; or explicit preferred_topics
because_you_read     | bounded SQL + persisted Jev relatedness to recent anchor article  | Omitted if no eligible anchor article
trending             | PlatformEngagementSignal (meets_min_threshold=true)  | ExternalTrendSignal ("External Trending: HN") or EditorialPick
favorite_authors     | Recent Zone A articles from followed/read authors    | Omitted if user has no followed/read authors
timeless_classics    | EditorialPick (section='timeless_classics') + flags  | Same ("Timeless Classic")
```
- **Diversity Cap**: Within any single carousel (default 10–12 cards), at most 2 cards (<= 25%) may come from the same `source_domain` or author.
- **Suppression Rule**: Any card matching `UserDiscoveryFeedback` (`article`, `author`, `source`, or `topic`), `is_dead_link = true`, or `is_suppressed = true` is filtered out before response assembly.

### Recovery spend records (#11)

The public catalog retains the classifier version, timestamp, normalized evidence digest and answers. An R2 object under `ops/firecrawl-recovery/v1/recent/<url-digest>` holds the last attempt time. A conditional write prevents repeated attempts for seven days, even across UTC midnight. Daily reservations remain keyed by UTC day and shared across all aliases. Only public bodies with valid publisher access proof may enter the existing reading cache. No new database columns.

### FR-020 · Cycle state

A UTC day identifies one daily cycle. Durable selection holds bounded public catalog records, independent source identity, acquisition lane and continuation. URL digests join free and recovery outcomes to the shared reservation ledger. An approved reading projection stores public metadata only. First publication binds the existing public body to the approved article without an expiry. Catalog history is read under Worker authentication and never changes ownership of existing records. No schema migration.

For author arrivals use existing source, identity, author article and catalog relationships. Append validated new metadata through the existing registry. The private R2 daily feed plan, per-feed receipt and reusable validators are independent of the serving projection.

Only the priority and archive fields in acquisition progress are continuation tokens. The recent count remains in daily scan receipts. The server orders the recent window by descending discovered_at, descending published_at and ascending catalog ID. Per-day frozen selections remain replayable.

The author intake stores a host digest and an absolute retry-until time when the publisher responds with HTTP 429. It keeps that state separate from acknowledged per-feed validators. A skipped feed records origin_cooldown and leaves the article ledger unchanged.

Truncation is a transient property of the bounded transport. It neither creates a new record nor changes stored dates. Persist a feed validator only when the bounded document parses and existing ingestion checks acknowledge it. Keep daily receipts and the previously published snapshot unchanged on a failed parse.

Editorial seed and author-bibliography source rows remain durable catalog provenance. The publishing directory does not convert a placeholder URL into an RSS adapter. Real inactive or withdrawn feeds remain visible to the internal lifecycle check.

### D11 · Recent review

An optional recent_limited_origins array in the private immutable selection and report lists at most 50 exact www-normalized origins. Old selections without it use the initial five-distinct-URL threshold. Existing progress, article rows, history continuation and client projections stay unchanged.

### D12–D13 · Reading evidence and source restrictions

Keep the existing title, summary, source, Jev version, answers and evidence hash together. A free receipt may record editorial_skip without an origin request. It is not an availability observation. A compact positive set of normalized custom RSS-only hosts in R2 complements curated source classifications and the existing publisher and author identities. Never put article text, credentials or user data in this policy. An optional is_substack signal in the private author append request may only tighten the existing attribution and path rules.

D15. The optional internal feed_trailing_slash hint records the publisher’s own HTTPS permalink representation. Missing means use the canonical URL as before. Never persist arbitrary request targets, raw tracking strings or URL aliases in a public card or a charge receipt. No change to PostgreSQL, IDs or URL hashes.

### FR-021 · Durable publication

The official `discover/publication/v1/current.json` owns accepted articles and their original evidence. An optional `withdrawn_article_digests` array records explicit withdrawals using lowercase SHA-256 digests of the exact canonical URLs. Preserve it even if the final article is withdrawn. See [catalog admission and withdrawal](contracts/discovery-catalog-admission.md). No source or article status poll or database migration is required.

## Joined reading lifecycle

A selection is not an eligibility catalog. Before admission, the held reviewer requires durable intake and sweep cursors, atomic receipts, stable work identity, current-policy identity and an expiring decision. Personal exclusions are a private intersection. A null UserSignal.published_body_verified cannot establish that a metadata-only article was readable. Verified visits are in Spec 006, not an analytics timestamp.
