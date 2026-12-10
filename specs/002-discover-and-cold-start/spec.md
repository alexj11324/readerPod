# Feature Specification: Global Content Discovery, Cold Start & Explainable Ranking

**Feature Branch**: `002-discover-and-cold-start`

**Created**: 2026-12-07

**Last Updated**: 2026-12-09

**Status**: Active — Updated with 2026-12-09 Discover V2 Product Contract (Issues `#1`, `#5`, `#7`, `#8`, `#9`, `#11`, `#14`; `ADR-0011` & `ADR-0014`)

> **2026-12-09 Discover V2 Superseding Contract (Binding)**:
> 1. **24-Hour Uniform Collection Cadence**: All active public Discover sources run **once every 24 hours** (single daily Cron + bounded Queue fan-out, idempotent per `source_id + daily_run_date`). Discover source collection has no license metadata or license gate; operational activation is controlled only by `is_active` / `is_withdrawn`.
> 2. **Full Qualified Metadata Retention**: Budget assumption is **420–700 raw daily candidates** (articles + popular podcast episodes, including duplicates). All qualified, permitted metadata is stored in the shared catalog rather than truncating to 20–30 items; `Top Picks` (5–10 diverse picks/day) is a display subset and NEVER the sole candidate pool for `For You`. **PostgreSQL is the authoritative long-term searchable catalog**; the Edge R2 `discover/catalog_v1.json` object is only a bounded serving snapshot/cache. Edge-to-PostgreSQL replication uses bounded idempotent authenticated upsert batches through the existing shared queue, preserving historical rows across successful refreshes.
> 3. **Free-First Supply & Extraction**: RSS/Atom/JSON feeds, Kagi Small Web, HN API + HN Algolia public historical hot search, Lobsters, Techmeme, Mediagazer, Longreads, Arts & Letters Daily, The Sunday Long Read free public feed, verified Medium topic RSS, mainstream-media public RSS (NYT/BBC/NPR/New Yorker/Atlantic), curated Substack/Medium/traditional publishers, Apple Podcasts Top Episodes, and free **FxTwitter** (`api.fxtwitter.com`) for X Articles/Posts come first. Every entrance is registered with URL, type, cost, reuse condition, verification state, and failure reason; MediumAPI, Letterstats, paid/member-only entrances, Firecrawl Cloud/Exa/Apify/Alexandria as default discovery, and any overage-prone path are explicitly excluded. `Workers fetch + the shared Defuddle/LinkeDOM metadata/full-content contract` → `Firecrawl Local` (on-demand Linux Container, cloud disabled) → bounded `CF Browser Run` when dynamic rendering is required. Paid web search / Firecrawl Cloud / Exa / Apify / TwitterAPI.io / X Paid API / Google Ranking / Embedding are **disabled by default** in Discover with zero automatic paid fallback. XWorkMind is a required always-enabled supply source and MUST NOT carry license metadata or license gating.
> 4. **SQL Bounded Recall + TypeSafe Jev (Replaces `pgvector`/Embedding/Google Ranking)**: Discover V2 removes `pgvector` HNSW, Vertex/Gemini Embeddings, user interest vectors, and Google Ranking API as Discover dependencies. Bounded SQL queries (`LIMIT <= 150`, indexed columns, zero full-table Python scans) + **TypeSafe Jev** (`POST /v1/systemone`, `typesafe-sdk`, `$5/mo` initial shared hard budget cap) handle semantic classification, anti-slop quality triage, semantic dedup (`ArticlePairRelation`), related recommendations, and optional selective personalized reranking, degrading cleanly to deterministic SQL rules when unconfigured or over budget.
> 5. **Zero Background Generative AI in Discover**: Discover cards render original-language titles and original publisher descriptions (omitted when absent — never synthesized). Discover background jobs, save, open, refresh, and sync MUST generate **0** calls to translation (including Batch API), AI summary generation, TTS (including free Aria, Fish, MiMo, Edge TTS), STT, Embedding, or paid search/X APIs. User-initiated on-demand Reader/Folio translation, summary, Q&A, TTS, and STT remain intact under `#5`/`#7`/`#8`/`#14`.

**Input**: Issue #1 Section P0.1 ("全球内容发现、冷启动与可解释推荐") and Constitution v1.1.0 Principle I — Deliver ReaderPod's Matter-first **Discover** experience using the **Section-based Editorial Layout** (outer vertical scroll with per-section horizontal carousels for `Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, and `Timeless Classics`), zero-user cold-start ingestion (compliant RSS, Hacker News API, and Django Admin editorial picks), truthful reason labels, privacy-respecting trending aggregation, explainable lightweight personalization with `"Not Interested"` and personalization reset, and strict 4-tab IA across native iOS and iPadOS.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Browse Section-Based Editorial Discover on iPhone & iPad (Priority: P1)

As a reader opening ReaderPod on iPhone or iPad, I want a calm, magazine-like **Discover** tab organized into clearly labeled vertical sections with horizontally snapping carousels (`Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics`) so that I can effortlessly discover high-signal long-form articles, see why each article is recommended, and save interesting pieces to my `Queue` in one tap.

**Why this priority**: Discover is the primary differentiation surface of a Matter-first reader (Constitution Principle I) and the first tab in ReaderPod's strict 4-entrypoint navigation (`Discover`, `Inbox`, `Queue`, `Search`).

**Independent Test**: Open `Discover` on real iPhone and iPad simulators/devices with both a brand-new account and a seeded reading history; verify outer vertical scrolling with per-section horizontal carousels (`scrollTargetBehavior`, natural snapping, partial next-item peek), real artwork with minimal legibility scrims (no decorative gradients, heavy shadows, meaningless badges, or fake AI scores), truthful reason labels on every card, one-tap save to `Queue`, "See All" section drill-down, and strict separation from `Inbox`/`Queue` vertical lists.

**Acceptance Scenarios**:

1. **Given** a user opens the `Discover` tab on iPhone or iPad, **When** the feed loads, **Then** Discover renders an outer vertical scroll containing populated editorial sections (`Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics` — omitting any section that has zero real candidates rather than fabricating filler), each using a horizontally scrolling carousel with natural item snapping and a visible partial peek of the next card.
2. **Given** any recommendation card in Discover, **When** displayed to the user, **Then** the card presents real article artwork (or clean typographic fallback when no cover image exists), source/publication, author, title, concise summary, reading time, and an explicit, truthful recommendation reason label — with zero decorative gradients, fake popularity badges, or fabricated AI scores.
3. **Given** a user taps the save action on a Discover card, **When** the action completes, **Then** the article is added idempotently to the user's `Queue` (via `001` library semantics) with immediate optimistic UI confirmation and offline persistence.
4. **Given** the user switches between primary tabs on iPhone or iPad, **When** inspecting navigation, **Then** primary navigation remains strictly 4 entrypoints (`Discover`, `Inbox`, `Queue`, `Search` with native standalone search role), and `Inbox`/`Queue` remain clean vertical lists without duplicating Discover's carousel architecture.

---

### User Story 2 - Zero-User Cold-Start Catalog Ingestion & Curation (Priority: P1)

As a product operator and first-day reader when ReaderPod has zero existing user history, I want Discover to be immediately populated with fresh, high-quality, deduplicated public articles from compliant RSS feeds, independent author/publication feeds, the official Hacker News API, and curated editorial picks so that Discover feels alive and trustworthy from day one without violating publisher rights or scraping paywalled content.

**Why this priority**: Without a reliable zero-user cold-start ingestion pipeline, new users encounter an empty Discover tab and no real candidates exist for ranking or cross-language reading (`003`).

**Independent Test**: Run the Cloudflare Cron/Queue ingestion pipeline against a curated seed directory of compliant public RSS feeds, the official Hacker News API, and Django Admin editorial picks with zero user accounts in the database; verify canonical URL deduplication, language detection, topic categorization, quality filtering, dead-link checks, and strict Zone A public-only isolation.

**Acceptance Scenarios**:

1. **Given** a freshly deployed database with zero users and a curated seed directory of compliant RSS feeds, Hacker News API endpoints, and Django Admin `EditorialPick` records, **When** the scheduled ingestion workflow runs, **Then** Discover immediately serves populated, fresh, deduplicated `Top Picks`, `Trending` (explicitly labeled as External Trending), and `Timeless Classics` sections.
2. **Given** the same canonical article appears across multiple RSS feeds and Hacker News simultaneously, **When** ingestion processes both sources, **Then** the catalog deduplicates by canonical URL hash into a single Zone A `DiscoveryCatalogItem` while preserving all permitted external trend signals.
3. **Given** a catalog URL returns HTTP 404/410, fails extraction quality checks (e.g., HTTP 200 cookie wall or truncated teaser), or is classified as paywalled/private, **When** quality and dead-link checks run, **Then** the item is excluded or demoted from public Discover carousels and never leaks Zone B/C private user content into Zone A.

---

### User Story 3 - Honest Trending Aggregation & Truthful Reason Labels (Priority: P2)

As a reader browsing Discover, I want every recommendation card and trending list to reflect real, verifiable signals — distinguishing external hotlists and editorial curation from ReaderPod community activity — so that I can trust why an article is surfaced and never encounter fabricated popularity numbers.

**Why this priority**: Constitution Principle V explicitly prohibits fabricated trending rankings, recommendation reasons, or popularity scores; honesty is a non-negotiable trust boundary.

**Independent Test**: Query `GET /v1/discover/feed` under two states: (a) below the internal signal threshold (cold start) and (b) above the internal signal threshold with valid unique-user engagement events plus simulated bot burst events; verify that cold-start cards explicitly display `"External Trending"` or `"Editorial Pick"`, bot bursts are filtered out, and active platform trending uses time-decayed unique-user engagement counts.

**Acceptance Scenarios**:

1. **Given** internal platform unique-user engagement volume is below the configured minimum threshold, **When** the `Trending` section is generated, **Then** ReaderPod falls back to permitted external hotlists (e.g., Hacker News API) or editorial picks and explicitly labels each card `"External Trending"` or `"Editorial Pick"` rather than claiming internal platform popularity.
2. **Given** sufficient unique-user valid engagement events (valid read, completion, favorite, highlight, share, valid listen), **When** the trending aggregation job runs, **Then** it deduplicates per `(user, article, signal_type)`, applies exponential time decay, filters anomalous/bot bursts, and labels qualifying cards `"Trending on ReaderPod"`.
3. **Given** an article is surfaced in `Because You Read`, `Favorite Authors`, or `For You`, **When** rendered, **Then** the reason label references the exact real trigger (e.g., `"Because you read <Article Title>"`, `"New from <Author Name>"`, `"Topics: <Topic>"`) and never invents a synthetic match percentage or fake AI score.

---

### User Story 4 - Explainable Personalization, "Not Interested" & Reset Controls (Priority: P2)

As a reader with evolving interests, I want lightweight, explainable personalization powered by my reading/saving history and topic preferences, paired with instant `"Not Interested"` controls (for an article, author, source, or topic) and a one-tap option to clear or disable personalization, so that Discover adapts without trapping me in an opaque filter bubble.

**Why this priority**: Explainable personalization with immediate user agency differentiates Matter-style curation from opaque algorithmic feeds while staying lean (bounded SQL rules + TypeSafe Jev, no bespoke deep-learning recommender at P0).

**Independent Test**: Save and complete several articles on a specific topic/author, verify `For You`, `Because You Read`, and `Favorite Authors` reflect those signals with diversity/freshness caps; tap `"Not Interested"` on an article and on a source/author, refresh Discover, and verify immediate suppression; then disable or reset personalization and verify immediate fallback to non-personalized cold-start editorial/external sections.

**Acceptance Scenarios**:

1. **Given** an authenticated user with reading/saving history and `personalization_enabled = true`, **When** Discover refreshes, **Then** `For You` and `Because You Read` combine topic/author affinity, bounded SQL recall, and TypeSafe Jev relatedness with freshness decay and per-source diversity caps so no single domain dominates a carousel.
2. **Given** a user taps `"Not Interested"` on a Discover card (choosing this article, this author, this source, or this topic), **When** the feedback is submitted, **Then** the card is immediately dismissed from the current view with an Undo option and excluded from all subsequent Discover responses.
3. **Given** a user disables personalization or triggers `"Reset Personalization"` in Discover settings, **When** Discover refreshes, **Then** the user's interest profile is cleared or bypassed immediately and Discover cleanly falls back to cold-start editorial and external trending sections without losing saved `Queue`/`Inbox`/`Archive` items.
4. **Given** an anonymous user or a signed-in user with zero reading history, **When** they open Discover, **Then** Discover degrades gracefully to cold-start `Top Picks`, `Trending` (External), and `Timeless Classics` without errors or empty skeleton loops.

---

### Edge Cases

- **External Feed / Hacker News API Outage**: If Hacker News API or a subset of RSS feeds is unreachable or rate-limited, scheduled ingestion logs the error with exponential backoff and serves the last valid cached catalog and `EditorialPick` slots without breaking Discover.
- **Zero Candidates for a Personalized Section**: If a user follows no authors or has no reading history for `Because You Read` or `Favorite Authors`, those sections are omitted cleanly rather than rendering empty carousels or fake placeholders.
- **Dead Links & Content Drift**: Periodic dead-link probes detect HTTP 404/410/5xx or paywall conversion on previously public Zone A items and automatically suppress them from active carousels.
- **Spam / Bot Engagement Bursts**: Rapid repeated engagement events from a single user/IP or newly created accounts are deduplicated per unique user and filtered by anomaly thresholds before entering platform trending scores.
- **Offline Discover Browsing**: When the device is offline, Discover displays the last locally cached `GRDB.swift` section snapshot with a subtle offline indicator and allows queueing saves to `Queue` via `001`'s offline queue.
- **Zone A / Zone C Isolation**: Paywalled or private articles imported by a user in `001` (`visibility_zone = 'private'`) MUST NEVER be indexed into `DiscoveryCatalogItem`, public SQL recall, or platform trending.
- **Competitive Research Epistemic Hygiene**: Any Matter competitive benchmark referenced by Discover design MUST explicitly separate promotional App Store imagery, observed live app behavior, official disclosures, and inferences (Constitution Principle I).

## Clarifications

### Session 2026-12-09 (Discover V2 — Free-First Supply, TypeSafe Jev & Zero Background AI)

- **Q4: Are `pgvector`, Gemini Embeddings, or Google Ranking API still required for Discover personalization/related?**
  - **Resolved (Supersedes Q2)**: No. Per Issue `#11` (2026-12-09) and `ADR-0011`, Discover V2 replaces `pgvector` ANN / embeddings / Google Ranking API with **bounded SQL candidate recall** + **TypeSafe Jev** (`ArticleDecision`, `ArticlePairRelation`) and deterministic code truth tables/composite scoring. Legacy `embedding` / `interest_embedding` runtime code and schema columns are removed rather than kept as a parallel path.
- **Q5: Does Discover pre-translate titles/summaries or pre-warm AI summaries/TTS/STT in the background?**
  - **Resolved (Supersedes FR-011 background assumptions)**: Strictly NO. Discover cards keep original-language titles and original publisher descriptions (`translate_discover_cards` defaults to `false`). Background translation (including Batch), AI summaries, TTS (even free Aria/Fish/MiMo/Edge TTS), and Podcast STT are disabled across Discover Cron, Queues, save, open, refresh, and sync (`ADR-0014`).
- **Q6: How are missing publish dates and unassessed quality scores handled?**
  - **Resolved**: Unknown publish dates MUST remain `null` (`discovered_at` recorded separately — never use ingestion timestamp as `published_at`). Unassessed items keep `quality_score = null` (never hardcode `0.92` or display fake AI quality scores in the UI).

### Session 2026-12-07 (Constitution v1.1.0 & ADRs 0001–0005 Alignment)

- **Q1: Should Discover use a pure vertical Mixed Editorial Feed or Section-based Editorial Layout?**
  - **Resolved**: Per the 2026-12-07 Constitution v1.1.0 decision, Discover MUST use the **Section-based Editorial Layout** (outer vertical scroll + per-section horizontal carousels for `Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics`).
- **Q2: Which database and vector engine powers semantic recall at P0?**
  - **Resolved**: Per ADR 0004, **PlanetScale for Postgres** with native **`pgvector` / `vectorscale`** powers semantic recall alongside rule-based topic/author/freshness ranking. Google Agent Search / Ranking API / Media Recommendations remain unverified candidates and MUST NOT be assumed or enabled without a dedicated ADR and cost/SKU verification.
- **Q3: Can anonymous users browse Discover before signing in?**
  - **Resolved**: Yes — `GET /v1/discover/feed` supports optional Clerk Bearer JWT authentication; unauthenticated requests receive the Zone A cold-start editorial & external trending feed (`personalization_state = cold_start_anonymous`), while saving, feedback, and personalization require Clerk auth.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (Section-Based Editorial Layout)**: Discover MUST render an outer vertical scroll containing horizontally scrolling carousels for `Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, and `Timeless Classics`, using native SwiftUI snapping (`scrollTargetBehavior`) and partial next-item peek (`containerRelativeFrame`) on iPhone and adaptive multi-column / carousel presentation on iPad.
- **FR-002 (Visual Restraint & Real Metadata)**: Every Discover card MUST display real cover artwork (or restrained typographic fallback), publication/source, author (including Frame-0 pre-resolved `author_id` / `author_avatar_url` from the Author Registry when available, obeying `AGENTS.md` §7 D8 with zero Liquid Glass on content cards), title, concise summary, reading time, and a truthful recommendation reason label. Decorative gradients, heavy drop shadows, meaningless badges, fabricated popularity metrics, fake AI scores, invented covers, publisher logos, and author portraits masquerading as editorial covers are strictly prohibited. Cover completion MUST use the shared `001`/`#9` metadata-only origin extraction contract and MUST NOT maintain a Discover-specific regex HTML parser.
- **FR-003 (Strict 4-Entrypoint Navigation)**: Primary navigation MUST remain strictly `Discover`, `Inbox`, `Queue`, and `Search` (with native standalone search role). `Inbox` and `Queue` MUST remain clean vertical lists and MUST NOT replicate Discover's carousel architecture.
- **FR-004 (Zero-User Cold-Start Ingestion)**: The backend MUST ingest public Zone A articles from a Django Admin-managed directory of compliant RSS/Atom feeds, independent author/media feeds, the official Hacker News API, and curated `EditorialPick` records via event-driven Cloudflare Cron Triggers, Queues, and Workflows (no always-on polling bots).
- **FR-005 (Catalog Hygiene & Quality Filtering)**: Cold-start ingestion MUST perform canonical URL deduplication, language detection (BCP-47), topic tagging, extraction quality verification (`HTTP 200` != completeness), periodic dead-link checks, and automatic suppression of dead or paywalled items.
- **FR-006 (Strict Zone A Isolation)**: Only items with `visibility_zone = 'public'` and an explicit public-safe access state (`public_full`, `paywall_preview`, or `metadata_only`) MAY enter `DiscoveryCatalogItem` or platform trending aggregates. `metadata_only` means links plus lawful public metadata only; it does not imply full-text rights. Zero Zone B private library records or Zone C paywalled/private full texts may ever leak into Discover.
- **FR-007 (Privacy-Respecting Trending & Honest Fallback)**: Platform trending MUST aggregate deduplicated unique-user valid engagement signals (`valid_read`, `completion`, `favorite`, `highlight`, `share`, `valid_listen`) with time decay and bot/anomaly filtering. When internal signal volume is below threshold, `Trending` MUST explicitly surface permitted external hotlists or editorial picks with honest labels (`"External Trending"` or `"Editorial Pick"`).
- **FR-008 (Explainable Lightweight Personalization — SQL + Jev)**: For authenticated users with `personalization_enabled = true`, Discover MUST combine bounded SQL candidate recall (indexed freshness/topic/author windows, zero full-table Python scans), persisted TypeSafe Jev `ArticleDecision` features, deterministic topic/author affinity + freshness decay + per-source diversity caps, and optional budget-capped selective Jev personalized reranking (anonymized interest profile only — zero PII/user_id), attaching a truthful human-readable `reason` payload to every card.
- **FR-013 (24h Daily Cadence, Zero Background AI & Free-First Supply)**: Public Discover collection MUST execute at most once every 24 hours per active source (retaining all qualified metadata from daily 420–700 raw candidates, including Apple Podcasts Top Episodes, XWorkMind ranking articles, and free FxTwitter X Articles). Discover source collection MUST NOT implement license metadata, license gates, or license-based skipping. Discover Cron, Queues, save, open, refresh, and sync MUST emit `0` calls to translation, summary, TTS, STT, embedding, Google Ranking API, paid search, and paid X APIs, with zero automatic paid fallback on free-channel failure.
- **FR-014 (Persistent Origin Metadata Completion)**: Incomplete origin title/author/publisher/date/summary/cover metadata MUST be completed through the shared `#9` metadata-only extraction contract using deterministic task keys, domain-grouped bounded queue fan-out, conditional R2 leases/catalog patches, exponential backoff, terminal negative states, and DLQ visibility. The old fixed `.slice(0, 18)` / `.slice(0, 150)` backlog behavior is prohibited. Transient failures stay retryable; access-restricted and truly absent covers are distinct terminal states.
- **FR-015 (Honest Provenance & Discovery Timing)**: Aggregator/curator links (Techmeme, Mediagazer, Longreads editor picks) MUST resolve to the original publisher canonical URL before identity/dedup. Curator publication/observation time is stored separately as curation evidence; original `published_at` remains `null` until verified by origin metadata. HN submission time is likewise discovery evidence, not article publication time.
- **FR-016 (Cover-Quality Decoupling & Cross-Section Diversity)**: Missing/unproven covers MUST NOT exclude otherwise qualified articles from Discover; restrained typographic cards remain eligible while real cover recovery continues asynchronously. Qualified covers may receive only a bounded presentation/ranking bonus. One rendered Discover page MUST prevent cross-section duplicate articles whenever enough distinct qualified candidates exist, alongside per-publisher diversity caps.
- **FR-017 (PostgreSQL Long-Term Catalog Sync)**: Edge catalog snapshots and asynchronous metadata completions MUST replicate to PostgreSQL through authenticated `/v1/discover/catalog/upsert-batch` batches (maximum 100 items), keyed idempotently by canonical URL hash. Later refreshes MUST NOT delete still-valid historical PostgreSQL rows, and sparse/incomplete Edge snapshots MUST NOT erase previously recovered truthful metadata.

- **FR-009 (User Agency — "Not Interested" & Reset)**: Users MUST be able to mark any card `"Not Interested"` (by article, author, source, or topic) with Undo, toggle `personalization_enabled`, and reset personalization history/dismissals — taking effect immediately on subsequent feed refreshes without affecting saved library items.
- **FR-010 (One-Tap Save & Offline Snapshot)**: Tapping save on any Discover card MUST invoke `001`'s idempotent `Queue` import flow (or local offline queue when disconnected). The iOS/iPadOS client MUST cache the latest Discover section snapshot in `GRDB.swift` for instant cold open and offline viewing.
- **FR-011 (Cross-Language Readiness)**: Discover cards MUST expose `detected_language` and support optional translated title/summary fields populated by `003-cross-language-reading` without breaking schema compatibility.
- **FR-012 (Accessibility & Observability)**: Discover MUST support Dynamic Type, VoiceOver (accessible carousel navigation & card labels), Dark/Light themes, and Reduce Motion, while logging honest baseline telemetry (freshness, diversity, p95 feed latency, cache hit rate) via PostHog.
- **FR-014 (Author Registry V2 — Two-Layer Acquisition, Strict Multi-Author Isolation & Frame-0 Avatars, `ADR-0020`)**:
  - **Two-Layer Acquisition + Layer 3 Persistent Registry**: Author metadata, portraits, and bibliographies MUST be resolved via a three-layer architecture:
    1. **Layer 1 (Primary — Open-Source Ecosystem)**: `RSSHub` (`RSSHUB_BASE_URL` when configured), `RSSHub Radar` route discovery, and signal-driven Native RSS/Atom/JSON Feed auto-discovery (`<link rel="alternate">` and JSON-LD `Person`/`ProfilePage` author links).
    2. **Layer 2 (Unified Fallback — Firecrawl Cloud)**: Invoked ONLY when Layer 1 is unsupported or returns insufficient data (e.g., missing `avatar_url` or `< 3` discovered articles), using **Firecrawl Cloud** (`https://api.firecrawl.dev/v2/`: Search, Scrape + JSON Mode, Map, Batch Scrape, Crawl, and Monitor metadata) as the single fallback provider. Fails closed cleanly when `FIRECRAWL_API_KEY` is unset or rate-limited.
    3. **Layer 3 (Persistent Author Registry & <100ms SWR Read-Through)**: Persists canonical identities, portraits, and bibliographies in PostgreSQL (`AuthorProfile`, `PublisherProfile`, `AuthorIdentity`, `AuthorArticle`, `AuthorEnrichmentJob`) mirrored to Cloudflare R2 (`authors/by-id/<author_id>.json`, `authors/by-key/<domain>::<normalized_name>.json`) and R2 Avatar Mirror/CDN (`GET /v1/authors/avatar/{key}`, license-checked per `ADR-0012`, magic-byte validated, `<= 2 MB`, `Cache-Control: public, max-age=604800, immutable`). Read endpoints (`GET /v1/authors/resolve`, `GET /v1/authors/{author_id}`) MUST serve R2 Registry hits in `< 100ms` with Stale-While-Revalidate (`stale_while_revalidate: true` on `>= 24h` entries) and dispatch non-blocking async enrichment on Cloudflare Queue `IMPORT_QUEUE` (`kind: "author_enrich"`).
  - **Strict Multi-Author Isolation & Jev Disambiguation**: Writers on multi-author publications MUST be keyed strictly by canonical `author_id` or composite `(domain, normalized_name)` / `AuthorIdentity` — NEVER by bare publication domain. Bare-domain lookups MUST fail closed for non-personal sites (`is_personal_site = false`) across Django, Edge Worker, and iOS (`author_directory_v3.json` migration purging poisoned bare-domain keys). Cross-domain same-name merges without overlapping `same_as` URLs MAY consult TypeSafe Jev (`is_same_person`) and MUST fail closed (`identity_conflict = true`, kept separate) when uncertain or unconfigured.
  - **Frame-0 Discover & Reader Hydration (Canonical Wire Contract)**:
    - `GET /v1/authors/resolve` and `GET /v1/authors/{author_id}` MUST return all canonical keys: `author_id`, `domain`, `display_name`, `is_personal_site`, `avatar_url`, `avatar_source`, `avatar_license`, `avatar_attribution`, `feed_url`, `bio`, `same_as`, `articles`, `article_count`, `source`, `enrichment_layer`, `enrichment_status`, `stale_while_revalidate`, `cached_at`, and `identity_conflict`.
    - Discover feed/section cards (`GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`) MUST expose optional additive author registry fields: `authors[].author_id`, `authors[].avatar_url`, `primary_author_id`, and `author_avatar_url` so iOS renders real author avatars on Frame 0 without blocking feed latency.
    - Article extraction (`POST /v1/extract`) MUST expose optional additive author registry fields: `author_id`, `author_avatar_url`, and `author_profile_url`, enqueueing async `kind: "author_enrich"` via `ctx.waitUntil` on misses/stale records.
    - Queue messages on `IMPORT_QUEUE` for author enrichment MUST use discriminator `kind: "author_enrich"`.
  - **Explicit Cancellations & Zero-Background-AI Boundary**: The Author module MUST have **zero Exa dependency**, **zero Firecrawl Local**, **zero per-publisher API applications** (no Guardian/NYT APIs), **zero hand-rolled per-site HTML scrapers or hardcoded editorial domain whitelists** (`AGENTS.md` §7 D9), and **zero AWS services**. Async `kind: "author_enrich"` jobs ONLY resolve author metadata, avatars, identities, and bibliographies (via RSSHub + Firecrawl Cloud + Jev entity disambiguation) and MUST NEVER trigger translation, AI summary generation, TTS, STT, embeddings, or paid Discover search (`ADR-0011`, `ADR-0014`).

### Key Entities

- **DiscoverySource**: Curated public ingestion source managed in Django Admin (`id`, `source_kind`: `rss|hn_api|editorial`, `name`, `feed_url`, `default_topics`, `language_hint`, `is_active`, `consecutive_failures`, `last_polled_at`).
- **DiscoveryCatalogItem**: Zone A public discovery projection linked to a public `CanonicalArticle` (`id`, `article_id`, `title`, `summary`, `cover_image_url`, `authors` with optional `author_id` & `avatar_url`, `source_name`, `source_domain`, `detected_language`, `topics`, `reading_time_minutes`, `published_at`, `quality_score`, `is_timeless_classic`, `is_dead_link`).
- **AuthorProfile**: Zone A canonical person entity in the Author Registry (`id`/`author_id`, `display_name`, `normalized_name`, `bio`, `personal_website`, `primary_domain`, `same_as_urls`, `social_handles`, attribution-safe `avatar_*` + `avatar_r2_key`, `feed_url`, `identity_conflict`, `enrichment_layer`, `enrichment_status`, `last_enriched_at`, `article_count`).
- **PublisherProfile**: Zone A canonical publication entity keyed by normalized `domain` (`id`, `domain`, `display_name`, `is_multi_author`, `rsshub_namespace`, `logo_*`, `feed_url`, `verified_at`).
- **AuthorIdentity**: Zone A per-domain/per-platform identity link bound to an `AuthorProfile` (`id`, `author_id`, `domain`, `platform`, `profile_slug`, `profile_url`, `profile_url_hash`, `rsshub_route`, `feed_url`, `verified_at`), preventing cross-author collisions on multi-author publications.
- **AuthorArticle**: Zone A discovered bibliography entry linked to an `AuthorProfile` (`id`, `author_id`, `canonical_url`, `url_hash`, `title`, `summary`, `source_domain`, `cover_image_url`, `published_at`, `reading_time_minutes`, `acquisition_layer`, optional `catalog_item_id` & `canonical_article_id`).
- **AuthorEnrichmentJob**: Zone A idempotent audit/execution record for two-layer author enrichment (`id`, `author_id`, `requested_name`, `requested_domain`, `requested_article_url`, `status`, `layer_used`, `firecrawl_endpoints_used`, `articles_discovered`, `error_message`, `idempotency_key`, `started_at`, `completed_at`).
- **EditorialPick**: Django Admin curated entry (`id`, `catalog_item_id`, `section_key`: `top_picks|timeless_classics`, `curator_note`, `priority`, `starts_at`, `ends_at`, `is_active`).
- **ExternalTrendSignal**: Snapshot of permitted external hotlists (`id`, `catalog_item_id`, `provider`: `hacker_news`, `external_rank`, `external_score`, `captured_at`).
- **PlatformEngagementSignal**: Privacy-preserving per-article aggregate (`catalog_item_id`, `window_bucket`, `unique_valid_reads`, `unique_completions`, `unique_favorites`, `unique_highlights`, `unique_shares`, `unique_valid_listens`, `decayed_score`, `anomaly_filtered`).
- **UserDiscoveryPreference**: Zone B per-user personalization state (`user_id`, `personalization_enabled`, `preferred_topics`, `last_reset_at`).
- **UserDiscoveryFeedback**: Zone B per-user negative feedback (`id`, `user_id`, `target_type`: `article|author|source|topic`, `target_value`, `created_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Zero-User Cold Start)**: With zero user accounts and zero reading history, running the ingestion pipeline populates at least 3 active Discover sections (`Top Picks`, `Trending` [External], `Timeless Classics`) with >= 25 fresh, deduplicated, dead-link-free public articles.
- **SC-002 (Truthful Reason Coverage)**: 100% of rendered Discover cards carry a non-empty, truthful `reason` label backed by a verifiable signal (`editorial_pick`, `external_trending`, `platform_trending`, `because_you_read`, `favorite_author`, `topic_match`, `timeless_classic`) with 0 fabricated popularity counts or fake AI scores.
- **SC-003 (Immediate Feedback & Reset)**: 100% of `"Not Interested"` actions (article, author, source, or topic) and personalization reset/disable actions exclude suppressed targets on the very next `GET /v1/discover/feed` response without modifying user `Queue`/`Inbox`/`Archive` items.
- **SC-004 (Zone A Isolation & Quality Gate)**: Security and ingestion tests confirm 0 Zone B/C private or paywalled articles appear in `DiscoveryCatalogItem`, and 100% of simulated HTTP 404/410 or paywall-converted URLs are suppressed by dead-link/quality checks.
- **SC-005 (Observable Baselines)**: Reproducible baselines for catalog freshness (median article age), section diversity (max share from a single domain <= 25% per carousel), and `GET /v1/discover/feed` p50/p95 latency are measured and recorded before locking production SLAs.
- **SC-006 (Native iPhone & iPad Acceptance)**: Real iPhone and iPad simulator/device verification confirms smooth outer vertical scroll + horizontal carousel snapping with next-item peek, strict 4-tab IA, Dark/Light + Dynamic Type + VoiceOver + Reduce Motion compliance, and offline snapshot rendering.

- **SC-007 (7-Day Zero-Background-AI & Budget Compliance Gate)**: Production-equivalent 7-day daily run trace + client action verification proves `0` Discover calls to translation, summary, TTS, STT, embedding, Google Ranking API, paid search, and paid X APIs; once-per-24h idempotent source collection; zero duplicate Jev classifications on duplicate candidates; all active sources (including XWorkMind) collected without license gates; shared Jev spend bounded under the `$5/mo` hard cap; and all user-initiated on-demand Reader/Folio/TTS/STT/translation flows working with authorized R2 cache hits.

## Assumptions

- Canonical article extraction, URL canonicalization, SSRF protection, and `Queue` saving are provided by `001-article-import-and-library`.
- On-demand full-text translation (`003-cross-language-reading`), TTS (`004`), STT (`#7`), and Folio (`005`) are triggered ONLY by explicit user requests inside the Reader and NEVER by Discover background jobs, save, open, refresh, or sync.
- TypeSafe Jev (`typesafe-sdk`, `POST https://api.typesafe.ai/v1/systemone`, `jev-1.14.0`) is the sole default paid API for Discover semantic decisions (`$5/mo` initial shared budget cap); when unconfigured, rate-limited, or over budget, Discover degrades cleanly to deterministic SQL rules and persisted `DiscoverRecommendationSnapshot` without any paid fallback.
- `pgvector` HNSW, Vertex/Gemini Embeddings, Google Ranking API, Exa Search, Firecrawl Cloud, Apify, TwitterAPI.io, and X Paid API are explicitly excluded from Discover V2 P0 defaults (`ADR-0011`).
