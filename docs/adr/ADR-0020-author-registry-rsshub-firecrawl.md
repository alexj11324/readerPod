# ADR-0020: Author Registry V2 — Two-Layer Acquisition (RSSHub + Firecrawl Cloud) & Persistent Multi-Author Registry

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#20`
- **Related Spec**: `#1`, `#11`, `#12`, `specs/002-discover-and-cold-start/spec.md`, `specs/002-discover-and-cold-start/data-model.md`
- **Extends / Supersedes**: Extends `docs/adr/ADR-0012-author-publisher-registry-and-enrichment.md` (preserves 4-Class Image Separation, Wikimedia/CC licensing & attribution, and 7 PostHog events; supersedes its ad-hoc scrape/Exa enrichment path); clarifies Author-module boundary with `docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md` and `docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md`
- **Owners**: Backend Registry (`backend/apps/discovery/`), Edge Pipeline (`infra/workers/author*.ts`), & Native iOS/iPadOS Client (`ios/`)

## Context

`ADR-0012` established ReaderPod's foundational 4-Class Image Separation (Author Avatar vs. Publisher Logo vs. Cover Image vs. Inline Images), Wikimedia/CC attribution rules, and initial Edge `/v1/authors/resolve` endpoint. However, real-world production usage on multi-author publications, modern JavaScript author archives, and native iOS devices exposed four structural defects in the V1 author enrichment path:

1. **Cross-Author Domain Cache Poisoning**: Keying discovered author records by bare domain caused distinct writers on the same multi-author publication to collide — opening one writer's profile could display another writer's bio, avatar, and articles from the same domain.
2. **Slow Cold-Tap Enrichment & Monogram Flash**: Discover cards and article reader headers did not carry pre-resolved `author_id` or `author_avatar_url`, forcing users to see generic initial monograms until tapping into `AuthorDetailView` and waiting for synchronous multi-hop upstream scraping.
3. **Fragile Ad-Hoc Enrichment & Bibliography Deadlock**: V1 relied on bespoke homepage scraping, Google News RSS fallback, and an optional Exa dependency — while gating fallback behind `articles.length === 0`, leaving writers with only 1–2 discovered links stranded with incomplete bibliographies and missing avatars.
4. **D9 Anti-Hardcoding Constraint**: Maintaining hardcoded publication domain lists (`MULTI_AUTHOR_HOSTS`) or bespoke per-site HTML scrapers breaks on every newly encountered publication and directly violates `AGENTS.md` §7 D9 (Zero Hardcoded Site/Publisher Whitelists).

To fix all four failure modes structurally, we adopt **Option B: Two-Layer Acquisition (Layer 1 RSSHub/RSSHub Radar/Native RSS -> Layer 2 Firecrawl Cloud) backed by a Layer 3 Persistent Author Registry**.

## Constitution & Constraint Check

- **Matter-First & Native iOS/iPadOS Scope**: Yes. Delivers Frame-0 author portraits on Discover cards and Reader headers plus sub-100ms Author Detail loads in native Swift/SwiftUI (`DesignTokens`, zero Liquid Glass on content cards per `AGENTS.md` §7 D8).
- **Cloudflare-First / Zero-AWS Policy**: Yes. Runs entirely on Cloudflare Workers, Cloudflare R2 (Registry index + Avatar Mirror/CDN), Cloudflare Queues (`IMPORT_QUEUE`), Cloudflare AI Gateway (optional TypeSafe Jev disambiguation), and Django Ninja + PlanetScale PostgreSQL. Zero AWS services.
- **Three-Zone Privacy & Copyright Isolation**: Yes. Stores strictly Zone A public author/publisher metadata and license-verified portraits (`first_party`, `cc0`, `public_domain`, `cc_by`, `cc_by_sa`); never scrapes paywalled bodies or leaks Zone B/C user data.
- **D9 Signal-Driven & Zero Hardcoded Editorial Lists**: Yes. Multi-author vs. personal-site classification uses dynamic web/schema/feed signals — zero hardcoded newspaper/magazine domain whitelists or per-site HTML scrapers.
- **Discover V2 Zero-Background-Generative-AI Boundary (`ADR-0011`, `ADR-0014`)**: Yes. Async `kind: "author_enrich"` queue jobs strictly resolve public author metadata, avatars, identities, and article bibliographies via RSSHub + Firecrawl Cloud + optional Jev `is_same_person` entity disambiguation. They emit **0** calls to translation, AI summaries, TTS, STT, embeddings, or paid Discover search.

## Decision

### 1. Three-Layer Author Registry V2 Architecture (Option B)

```text
Discover Feed / POST /v1/extract / GET /v1/authors/{author_id} / GET /v1/authors/resolve
                                         │
                                         ▼
           ┌──────────────────────────────────────────────────────────┐
           │  Layer 3: Persistent Author Registry (<100ms Read Path)  │
           │  • Cloudflare R2 Index (authors/by-id & authors/by-key)  │
           │  • Cloudflare R2 Avatar Mirror/CDN (/v1/authors/avatar)  │
           │  • PostgreSQL SSOT (AuthorProfile, PublisherProfile,     │
           │    AuthorIdentity, AuthorArticle, AuthorEnrichmentJob)   │
           │  • Fresh (<24h): immediate hit                           │
           │  • Stale (>=24h): immediate SWR + enqueue IMPORT_QUEUE   │
           │    { kind: "author_enrich" }                             │
           └────────────────────────────┬─────────────────────────────┘
                                        │ Cold miss or async queue worker
                                        ▼
           ┌──────────────────────────────────────────────────────────┐
           │  Layer 1: Open-Source Ecosystem (Primary, Free-First)    │
           │  • RSSHub (configurable RSSHUB_BASE_URL) & RSSHub Radar  │
           │  • Signal-driven Native RSS / Atom / JSON Feed discovery │
           │    (<link rel="alternate">, JSON-LD Person/ProfilePage)  │
           │  • Feed parser -> avatar, bio, up to 30 real articles    │
           └────────────────────────────┬─────────────────────────────┘
                                        │ Unsupported OR insufficient
                                        │ (missing avatar OR <3 articles)
                                        ▼
           ┌──────────────────────────────────────────────────────────┐
           │  Layer 2: Unified Fallback — Firecrawl Cloud             │
           │  • Primary: CF AI Gateway Custom Provider BYOK           │
           │    (custom-firecrawl on readerpod-ai-gateway)            │
           │  • Fallback: direct https://api.firecrawl.dev/v2/        │
           │  • Search, Scrape (JSON Mode), Map, Batch Scrape,        │
           │    Crawl, and Monitor change-tracking metadata           │
           │  • Fail-closed cleanly when neither path is configured   │
           └────────────────────────────┬─────────────────────────────┘
                                        │ Verify, deduplicate, Jev disambiguate
                                        ▼
                       Persist to R2 + PostgreSQL SSOT
```

#### Layer 1: Open-Source Ecosystem (`RSSHub / RSSHub Radar / Native RSS`)
- **Primary Acquisition Path** (`infra/workers/author-rsshub.ts`, `backend/apps/discovery/author_enrichment.py`):
  - Queries configurable `RSSHUB_BASE_URL` when configured and matches community-maintained `RSSHub Radar` route templates to reuse upstream site adapters without writing per-site scrapers; cleanly skips remote RSSHub calls when `RSSHUB_BASE_URL` is empty or unreachable.
  - Performs signal-driven Native RSS 2.0 / Atom / JSON Feed auto-discovery from article HTML and author profile URLs (`<link rel="alternate" type="application/rss+xml|atom+xml|application/feed+json">` and standard author profile feed links discovered from JSON-LD `Person.url` / `ProfilePage` — zero hardcoded newspaper lists).
  - Parses discovered feeds to extract author portrait candidates (`itunes:image`, channel/image, author avatar), bio, and up to 30 canonical articles (`title`, `url`, `published_at`, `summary`, `source_name`, `cover_image_url`).

#### Layer 2: Unified Fallback (`Firecrawl Cloud`)
- **Bounded Fallback Policy** (`infra/workers/author-firecrawl.ts`, `backend/apps/discovery/author_enrichment.py`):
  - Invoked **exclusively** when Layer 1 is unsupported or returns insufficient data (specifically: `avatar_url` is missing OR fewer than 3 deduplicated articles were discovered). This permanently eliminates the legacy `if (articles.length === 0)` deadlock.
  - Uses **Firecrawl Cloud** as the single unified fallback provider with strict **Cloudflare AI Gateway BYOK primary routing**:
    - **Primary (CF AI Gateway Custom Provider BYOK)**: When `CF_AIG_TOKEN` and `CF_AIG_FIRECRAWL_PROVIDER` (slug `custom-firecrawl` on `readerpod-ai-gateway`, upstream base URL `https://api.firecrawl.dev`, BYOK key alias `default`) are set, requests route to `https://gateway.ai.cloudflare.com/v1/{account_id}/{gateway_id}/{provider}/v1/{endpointPath}` with `cf-aig-authorization: Bearer <CF_AIG_TOKEN>` (and optional `cf-aig-byok-alias`) — **strictly omitting the `Authorization` header** so Cloudflare AI Gateway injects the stored BYOK Firecrawl key centrally (consistent with ReaderPod's `custom-fish-audio` gateway pattern).
    - **Direct Fallback**: When AI Gateway BYOK is unconfigured but `FIRECRAWL_API_KEY` is set, requests fall back directly to `https://api.firecrawl.dev/v2/{endpointPath}` with `Authorization: Bearer <FIRECRAWL_API_KEY>`.
    - **Six Structured Capabilities**:
    1. **Search (`POST /v1/search`)**: Domain/time/news/image filtering with optional inline `scrapeOptions` to locate author profile pages and recent bylines.
    2. **Scrape + JSON Mode (`POST /v2/scrape`, `formats: ["json"]`)**: Schema-constrained structured extraction of `display_name`, `bio`, `avatar_url`, `feed_url`, `same_as`, and `articles[]`.
    3. **Map (`POST /v1/map`)**: Discovers author profile subpaths and archive pagination URLs.
    4. **Batch Scrape (`POST /v1/batch/scrape`)**: Extracts paginated author archive pages in a bounded batch.
    5. **Crawl (`POST /v1/crawl`)**: Crawls multi-page author archives when Map indicates paginated archive structure.
    6. **Monitor**: Stores change-tracking metadata/configuration for monitoring author profile updates.
  - **Fail-Closed Discipline**: When neither AI Gateway BYOK (`CF_AIG_TOKEN` + `CF_AIG_FIRECRAWL_PROVIDER`) nor `FIRECRAWL_API_KEY` is configured — or when upstream errors/quotas occur — Layer 2 makes zero network calls (when unconfigured) and returns a non-fatal `null` / `partial` result so Layer 1 / cached data still serves cleanly with zero crashes and zero fallback to banned providers.
  - **Scope Separation from `ADR-0011`**: Firecrawl Cloud remains **disabled by default for Discover article ingestion** (`ADR-0011`); it is explicitly authorized **only** as the bounded, cache-backed Layer 2 fallback inside the Author Registry enrichment module.

#### Layer 3: Persistent Author Registry, Multi-Author Isolation & `<100ms` SWR Read-Through
- **Canonical Deterministic `author_id` & Strict Lookup Priority**:
  - Every canonical person entity receives a stable UUID (`author_id` — deterministic UUID v5-style derivation at Edge from canonical `same_as` or `(domain, normalized_name)`, persisted as `AuthorProfile.id` in PostgreSQL).
  - Lookup order is strictly: (1) `author_id` UUID -> (2) `AuthorIdentity` (`domain` + `profile_url_hash` / `profile_slug`) -> (3) `same_as_urls` overlap -> (4) exact `(normalized_name, primary_domain)` match.
  - **Zero Bare-Domain Poisoning**: Multi-author writers (`is_personal_site = false` / `PublisherProfile.is_multi_author = true`) MUST NEVER be written to or read from a bare-domain cache key. Two writers on the same multi-author domain always receive distinct `author_id`s, distinct `AuthorIdentity` rows, distinct Edge R2 composite keys (`authors/by-key/<domain>::<normalized_name>.json`), and distinct iOS composite keys (`"id:<author_id>"` / `"writer:<domain>:<normalized_author_name>"`).
- **Entity Disambiguation via TypeSafe Jev (`is_same_person`)**:
  - When two candidate profiles share a `normalized_name` across different domains without overlapping `same_as` URLs, Layer 3 MAY consult TypeSafe Jev (`typesafe/jev-1.14.0` via Cloudflare AI Gateway) with a bounded yes/no `is_same_person` judgment.
  - **Fail-Closed**: When Jev is unconfigured, over budget, or uncertain, profiles MUST remain separate and carry `identity_conflict: true` — never perform a speculative merge.
- **PostgreSQL SSOT (`backend/apps/discovery/migrations/0005_author_registry_v2.py`)**:
  - Extends `PublisherProfile` (`is_multi_author`, `rsshub_namespace`) and `AuthorProfile` (`enrichment_layer`, `enrichment_status`, `last_enriched_at`, `article_count`).
  - Adds `AuthorIdentity` (`UNIQUE(domain, profile_url_hash)` when non-empty), `AuthorArticle` (`UNIQUE(author_id, url_hash)`), and `AuthorEnrichmentJob` (`UNIQUE(idempotency_key)`).
  - **2026-12-10 long-term catalog amendment**: approved `AuthorArticle` metadata is also upserted into the authoritative Zone A PostgreSQL `CatalogItem` index by canonical URL. The author bibliography channel uses `discovery_method = "author_bibliography_backfill"` provenance, is excluded from the daily 420–700 Discover recommendation/Jev candidate budget, performs no additional network fetch or AI inference during catalog synchronization, merges coauthor attribution onto the shared catalog item, records `ArticleDiscoveryEvidence`, and survives bounded author first-page/cache rotation. This does not force Jev inference or bypass ordinary recommendation scoring/suppression; recommendation eligibility and Jev assessment remain independent and budget-capped.
- **Cloudflare R2 Read-Through Index & Avatar Mirror/CDN (`infra/workers/author-registry.ts`)**:
  - `authors/by-id/<author_id>.json` and `authors/by-key/<domain>::<normalized_name>.json` serve `< 100ms` reads.
  - `authors/avatars/<sha256>.<ext>` mirrors license-permitted portraits (`ADR-0012`), validating image magic bytes, `Content-Type`, and `<= 2 MB` size limit, served via `GET /v1/authors/avatar/{key}` with `Cache-Control: public, max-age=604800, immutable`.
- **Stale-While-Revalidate (SWR) & Async Queue (`IMPORT_QUEUE`)**:
  - Fresh Registry hit (`< 24h`): returns immediately (`enrichment_layer: "registry_cache"`, `stale_while_revalidate: false`).
  - Stale Registry hit (`>= 24h`): returns cached record immediately (`stale_while_revalidate: true`, `enrichment_status: "stale_refreshing"`) and enqueues `{ kind: "author_enrich", ... }` onto `IMPORT_QUEUE`.
  - Cold miss: executes bounded Layer 1 -> Layer 2 -> Layer 3, persists to R2 Registry + R2 Avatar Mirror, performs best-effort async sync to Django `POST /v1/authors/upsert` via `ctx.waitUntil`, and returns the full payload.
  - Discover refresh/feed (`infra/workers/discover.ts`) and article extraction (`infra/workers/extract.ts`) hydrate pre-resolved `author_id` + `author_avatar_url` directly from the Registry and enqueue `kind: "author_enrich"` asynchronously without adding feed or extraction latency.
- **Native iOS/iPadOS Client Isolation & Frame-0 UX (`ios/`)**:
  - Migrates local cache from `author_directory_v2.json` to `author_directory_v3.json`, explicitly purging legacy bare-domain entries where `isPersonalSite == false`.
  - Replaces unguarded `AuthorDirectory.profile(forDomain:)` lookups with `AuthorDirectory.profile(forAuthorID:authorName:domain:)` across all Reader/Detail/Store call sites, locked by static CI guard Rule 54 in `scripts/ios-architecture-guard.sh`.
  - Hydrates `AuthorAvatarCache` + `AuthorDirectory` from Discover cards and `/v1/extract` responses so Discover cards and `ArticleReaderHeaderView` render real portraits on Frame 0, and `AuthorDetailView` renders Registry-backed profiles immediately with non-blocking SWR refresh.

### 2. Explicit Non-Goals & Cancellations

| Cancelled / Excluded Item | Binding Rule |
| :--- | :--- |
| **Exa Dependency (Author Module)** | Permanently cancelled and removed from Author Registry enrichment (`EXA_API_KEY` unused by Author module). |
| **Firecrawl Local** | Excluded from Author Registry V2; Layer 2 is strictly **Firecrawl Cloud** (`https://api.firecrawl.dev/v2/`). |
| **Per-Publisher API Applications** | Prohibited — zero bespoke Guardian API, NYT API, or newsroom developer-key integrations. |
| **Per-Site HTML Scrapers & Hardcoded Editorial Domain Whitelists** | Prohibited per `AGENTS.md` §7 D9 and `infra/workers/__tests__/architecture-guard.test.mjs`. |
| **AWS Services** | Zero AWS services (Cloudflare-first + PlanetScale PostgreSQL + Django + SwiftUI). |
| **Discover Background Generative AI** | Strictly preserved from `ADR-0011`/`ADR-0014` — async `author_enrich` NEVER runs translation, summaries, TTS, STT, embeddings, or paid Discover search. |

### 3. Canonical Cross-Stack Wire Contract

All three layers (Django Ninja `/v1/authors/*` & `/v1/discover/*`, Cloudflare Edge Worker, and iOS `ReaderPodCore` / `ReaderPodApp`) share the following backward-compatible contract:

#### A. `GET /v1/authors/resolve` & `GET /v1/authors/{author_id}`

Supporting routes: `POST /v1/authors/upsert` (Edge -> Django PostgreSQL SSOT sync), `POST /v1/authors/enrich` (explicit enrichment trigger/job recording), `GET /v1/authors/avatar/{key}` (immutable R2 portrait CDN).

Query params on `/v1/authors/resolve`: `domain`, `author`, `author_id`, `url`, `refresh`.

| Field | Type | Legacy / V2 | Description |
| :--- | :--- | :--- | :--- |
| `author_id` | `string \| null` | V2 | Canonical deterministic UUID (`AuthorProfile.id`) |
| `domain` | `string` | Legacy | Normalized host |
| `display_name` | `string` | Legacy | Canonical author display name |
| `is_personal_site` | `boolean` | Legacy | `true` only when signal-verified as an individual site |
| `avatar_url` | `string \| null` | Legacy | R2 Avatar Mirror CDN URL (`/v1/authors/avatar/{key}`) or verified first-party portrait URL |
| `avatar_source` | `AuthorAvatarSource` | Legacy | Provenance enum (`json_ld_author_image`, `rss_author_avatar`, `firecrawl_json`, `wikipedia_portrait`, etc.) |
| `avatar_license` | `AvatarLicense \| null` | V2/ADR-0012 | `first_party` \| `cc0` \| `public_domain` \| `cc_by` \| `cc_by_sa` \| `platform_profile` \| `unknown` |
| `avatar_attribution` | `string \| null` | V2/ADR-0012 | Attribution string (required for Wikimedia/CC portraits) |
| `feed_url` | `string \| null` | Legacy | Discovered RSS / Atom / JSON / RSSHub feed URL |
| `bio` | `string \| null` | Legacy | Author biography |
| `same_as` | `string[]` | Legacy | Canonicalized cross-domain identity URLs |
| `articles` | `ResolvedAuthorArticle[]` | Legacy | `{ title, url, published_at?, summary?, source_name?, cover_image_url? }[]` |
| `article_count` | `integer` | V2 | Total deduplicated known articles for this author |
| `source` | `AuthorAvatarSource` | Legacy | Compatibility alias matching `avatar_source` |
| `enrichment_layer` | `string` | V2 | `registry_cache` \| `rsshub` \| `native_rss` \| `firecrawl_cloud` \| `hybrid` \| `pending` |
| `enrichment_status` | `string` | V2 | `completed` \| `partial` \| `stale_refreshing` \| `pending` \| `failed` |
| `stale_while_revalidate` | `boolean` | V2 | `true` when serving a `>= 24h` cached record while async refresh is enqueued |
| `cached_at` | `string \| null` | V2 | ISO-8601 UTC timestamp of cached snapshot |
| `identity_conflict` | `boolean` | V2 | `true` when same-name cross-domain ambiguity failed closed |

#### B. Discover Cards (`GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`)
Additive optional fields hydrated from the Author Registry for Frame-0 avatar rendering:
- `authors[].author_id`: `UUID | null` (optional)
- `authors[].avatar_url`: `string | null` (optional)
- `primary_author_id`: `UUID | null` (optional card-level shortcut for primary byline)
- `author_avatar_url`: `string | null` (optional card-level shortcut for primary byline portrait)

#### C. Article Extraction (`POST /v1/extract`)
Additive optional fields alongside all existing `scripts/contract-check.sh` contract keys:
- `author_id`: `string | null`
- `author_avatar_url`: `string | null`
- `author_profile_url`: `string | null`

#### D. Cloudflare Queue Payload (`IMPORT_QUEUE`)
```json
{
  "kind": "author_enrich",
  "author_id": "optional-canonical-uuid",
  "author_name": "Jane Doe",
  "domain": "example.org",
  "article_url": "https://example.org/2026/sample-essay",
  "profile_url": "https://example.org/profile/jane-doe",
  "force_refresh": false,
  "idempotency_key": "author_enrich:example.org:jane doe:2026-12-09",
  "enqueued_at": "2026-12-09T08:00:00Z"
}
```

## Verification Plan & Permanent Anti-Regression Guards

1. **ADR & SDD Governance**: `bash scripts/adr-governance-check.sh` passes with 0 violations; zero local machine paths or secrets committed.
2. **Backend Author Registry V2**: `python manage.py check`, `python manage.py makemigrations --check --dry-run`, `ruff check apps/discovery readerpod`, and `pytest apps/discovery/tests/` pass 100%, verifying `0005_author_registry_v2`, strict multi-author isolation, Layer 1 -> Layer 2 fallback, `custom-firecrawl` BYOK routing (no `Authorization` header) + direct `FIRECRAWL_API_KEY` fallback + fail-closed unset handling, and Discover card `author_id`/`author_avatar_url` hydration.
3. **Edge Worker Pipeline & Contracts**: `cd infra && npx tsc --noEmit`, `author-registry-pipeline.test.mjs` (including `custom-firecrawl` BYOK routing + direct `FIRECRAWL_API_KEY` fallback), `authors.test.mjs`, `architecture-guard.test.mjs` (zero hardcoded editorial domains, zero Exa), `bash scripts/extraction-regression-gate.sh`, and `bash scripts/contract-check.sh` pass 100%.
4. **iOS Isolation, Migration & Frame-0 Avatars**: `bash scripts/ios-architecture-guard.sh` (including Rule 54 banning unguarded `AuthorDirectory.profile(forDomain:)` fallback with an author name), `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` (verifying two writers on the same multi-author domain never collide, `v2 -> v3` purges poisoned bare-domain entries, and Frame-0 hydration works), and clean `xcodebuild` simulator build with zero Swift 6 concurrency errors.

## Consequences

- **Positive**: Permanently eliminates cross-author cache poisoning across iOS, Edge, and PostgreSQL; enables `< 100ms` Author Detail opens and Frame-0 real portraits on Discover cards & Reader headers; consolidates paid fallback onto a single clean provider (Firecrawl Cloud) invoked only when free Layer 1 (`RSSHub / Native RSS`) is insufficient; removes Exa and all per-site scraper maintenance; preserves Discover V2's zero-background-generative-AI budget guarantees.
- **Trade-offs**: Introduces Firecrawl Cloud metered usage strictly on Layer 1 misses/insufficient results (mitigated by centralized Cloudflare AI Gateway `custom-firecrawl` BYOK metering/logging, 24h R2 + PostgreSQL persistence, idempotent `AuthorEnrichmentJob` keys, and fail-closed degradation when unconfigured); self-hosted `RSSHUB_BASE_URL` is optional and requires operational provisioning when enabled, while Native RSS/Atom discovery functions out of the box with zero extra infrastructure.
- **Exit / Migration Path**: All new wire fields are strictly additive and optional (`author_id`, `author_avatar_url`, `enrichment_*`, `stale_while_revalidate`), PostgreSQL migration `0005_author_registry_v2` is purely additive (expand-only), and Layer 2 sits behind a narrow Firecrawl Cloud adapter (`author-firecrawl.ts` / `author_enrichment.py`) that can be disabled or replaced without altering Layer 3 schemas or iOS clients.

---

## Addendum (2026-12-09): Strategy A — Firecrawl Cloud v2, Immediate-Stop Serverless RSSHub Container & 20-Item R2 Incremental Pagination

To cut Layer 2 credit spend by ~80%, eliminate container idle compute billing, and deliver rich cross-platform 20+ work author pages with smooth bottom-scroll pagination, Author Registry V2 adopts **Strategy A**:

### 1. Immediate-Stop Serverless `RssHubContainer` (Layer 1)
- Deploys open-source `diygod/rsshub:latest` (`infra/containers/rsshub/Dockerfile`) as a Cloudflare Container (`RssHubContainer` in `infra/workers/rsshub-container.ts`, port `1200`, crash-safety backstop `sleepAfter = "15s"`).
- **Zero Idle Compute**: After buffering the full upstream response body (`await upstream.arrayBuffer()`), `RssHubContainer` invokes `this.stop()` immediately when `activeRequests === 0` (or at queue-batch completion via `stopRssHubContainer(env)` when `X-RssHub-Keep-Warm: 1` is set).
- **Cold-Wake Avoidance**: `/api/radar/rules` is cached in R2 (`authors/rsshub-radar-rules/v1.json`, 24h TTL) so unmatched domains never wake the container. Priority remains `RSSHUB_BASE_URL` HTTP > `RSSHUB_CONTAINER` > Native RSS/Atom/JSON Feed.

### 2. Firecrawl Cloud v2 & `< 5` Trigger Gate vs. `20`-Item Backfill Target (Layer 2)
- **Official v2 Endpoints & BYOK Routing**: Upgrades both `infra/workers/author-firecrawl.ts` and `backend/apps/discovery/author_enrichment.py` to official Firecrawl v2 (`/v2/search`, `/v2/scrape`, `/v2/map`, `/v2/batch/scrape`, `/v2/crawl` with `maxDiscoveryDepth`). Primary routing uses Cloudflare AI Gateway Custom Provider BYOK (`.../custom-firecrawl/v2/...`, `cf-aig-authorization`, strictly omitting `Authorization`), with direct `https://api.firecrawl.dev/v2` fallback and fail-closed zero-call behavior when unconfigured.
- **Cost-Saving Trigger Gate (`FIRECRAWL_TRIGGER_MIN_ARTICLES = 5`)**:
  - If Layer 1 (Serverless RSSHub / Native RSS / free keyless Apple iTunes podcast lookup / R2 catalog) **already** delivers an avatar AND `>= 5` works, Layer 2 Firecrawl Cloud is **skipped completely (`0` credits)**.
  - Layer 2 Firecrawl v2 triggers **only** when Layer 1 returns `< 5` works OR no avatar — and once triggered, aims to backfill `TARGET_INITIAL_ARTICLES = 20` cross-platform works plus unseen pagination links.
- **80% Scrape Cost Reduction (`formats: ["markdown", "links"]`)**: Default `/v2/scrape`, `/v2/batch/scrape`, and `/v2/crawl` use `formats: ["markdown", "links"]` (**1 credit/page**) instead of 5-credit JSON LLM extraction, parsed deterministically into works (`title`, `url`, `published_at`, `summary`, `cover_image_url`, own-URL `source_domain`, `content_kind`), author metadata, and sorted unseen pagination links (`nextArchiveUrls`).
- **Cross-Web Multi-Platform & Podcast Discovery (`limit <= 10`)**: Removes the single-site `site:<domain>` lock on non-X authors and calls `/v2/search` with v2 `sources: [{ type: "web" }, { type: "news" }]` strictly capped so `perSourceLimit * sourceCount <= 10` (**2 credits max**). Official scraped profile pages and `same_as` personal sites require **0 Jev calls**; only uncertain cross-web Search results from unscraped domains are batched into **1 single TypeSafe Jev (`typesafe/jev-1.14.0`) call** (falling back cleanly to deterministic ownership filters when Jev is unconfigured).
- **Zero Duplicate Credits (`fetchedPageUrls` Ledger)**: Persists canonicalized `fetched_page_urls` and `next_archive_urls` in R2 and PostgreSQL (`0007_author_pagination_and_kind.py`); `/v2/scrape`, `/v2/batch/scrape`, `/v2/crawl`, and `fetchNextAuthorArchivePagesViaFirecrawl` strictly skip any URL already recorded in `fetched_page_urls`.

### 3. 20-Item First Page & Cursor-Based R2 Incremental Pagination (Layer 3 + iOS)
- `/v1/authors/resolve` and `/v1/authors/{author_id}` preserve all 19 canonical keys while returning a `DEFAULT_AUTHOR_PAGE_SIZE = 20` first page (persisting up to 200 works in R2) plus additive metadata: `has_more`, `next_cursor`, `content_kinds`, and `source_domains`, with per-item `source_domain`, `source_name`, `content_kind` (`article | book | podcast | newsletter | x_article | video`), and `audio_url`.
- Adds `GET /v1/authors/{author_id}/articles?cursor=<offset>&limit=20&kind=all` serving cached R2 slices in `< 100ms` (0 upstream calls) and incrementally fetching only unseen `next_archive_urls` via 1-credit `/v2/scrape` (`fetchNextAuthorArchivePagesViaFirecrawl`) when the user scrolls past cached works.
