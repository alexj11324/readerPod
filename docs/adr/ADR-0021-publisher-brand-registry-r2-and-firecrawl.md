# ADR-0021: Publisher Brand Registry V2 — Permanent Cloudflare R2 Store, Two-Path Acquisition & Deterministic Firecrawl Enrichment

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#21`
- **Related Spec**: `#1`, `#11`, `#12`, `#20`, `specs/002-discover-and-cold-start/spec.md`, `specs/002-discover-and-cold-start/data-model.md`
- **Extends / Supersedes**: Extends `docs/adr/ADR-0012-author-publisher-registry-and-enrichment.md` (preserves 4-Class Image Separation — specifically Class 2 Publisher Logo isolation from Class 1 Author Avatars — and `publisher_logo_missing` PostHog telemetry; supersedes V1 per-device CDN fetches and favicon-only publisher brand heuristics); complements `docs/adr/ADR-0020-author-registry-rsshub-firecrawl.md` (reuses `resolveFirecrawlTransport` CF AI Gateway BYOK `custom-firecrawl` transport and `IMPORT_QUEUE` async enrichment architecture) and preserves the Zero-Background-Generative-AI boundary of `docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md` and `docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md`
- **Owners**: Edge Pipeline (`infra/workers/publisher-brand.ts`, `infra/workers/discover.ts`, `infra/workers/extract.ts`, `infra/workers/index.ts`), Backend Registry (`backend/apps/discovery/models.py`, `backend/apps/discovery/publisher_api.py`, `backend/apps/discovery/registry.py`), & Native iOS/iPadOS Client (`ios/Packages/ReaderPodCore/`, `ios/Apps/ReaderPodApp/SharedUI/`)

## Context

`ADR-0012` established strict separation between individual human **Author Avatars** (Class 1) and publication **Publisher Logos** (Class 2), while `ADR-0020` resolved persistent multi-author identity and Frame-0 author portraits. However, publisher brand identity — editorial wordmark logos (light/dark PNG and SVG), square publication icons, canonical site names, and chromatic masthead brand colors — remained reliant on direct per-device third-party CDN fetches and client-side favicon heuristics, creating four structural defects:

1. **Per-Device Third-Party CDN Fan-Out & Cold-Tap Latency**: Having every iOS/iPadOS client fetch publisher wordmarks and icons directly from `cdn.brandfetch.io` multiplies outbound requests linearly with device count, couples client builds to third-party availability and rate limits, and introduces visual masthead pop-in on cold article opens.
2. **Fragile Favicon-Only Chromatic Heuristics**: Estimating a publication's masthead color from 16×16/32×32 favicons or monochrome wordmarks yields washed-out, off-brand, or achromatic gray headers whenever a publication uses a black-and-white mark alongside a distinct chromatic identity (for example, a monochrome wordmark paired with a `#3cffd0` Aquamarine brand accent).
3. **Zero Cross-User Reuse & Missing Frame-0 Discover Hydration**: Without a shared Cloudflare R2 + PostgreSQL publisher registry, Discover payloads could not ship pre-resolved brand URLs and chromatic hex colors, forcing every device to re-discover the same top publications independently.
4. **D9 Anti-Hardcoding Constraint**: Maintaining hardcoded per-publisher domain whitelists, static color lookup dictionaries, or per-site aspect-ratio maps fails on every newly encountered publication and directly violates `AGENTS.md` §7 D9 (Zero Hardcoded Site/Publisher Whitelists).

To solve all four problems with deterministic unit economics, zero Brandfetch API Key / Client ID dependency, and zero LLM overhead, we adopt **Publisher Brand Registry V2**: a permanent Cloudflare R2 + PostgreSQL publisher brand store fed by a **Two-Path Acquisition Strategy**, **Firecrawl Markdown deterministic parsing**, and **Edge Worker `@resvg/resvg-wasm` SVG-to-PNG rasterization**.

## Constitution & Constraint Check

- **Matter-First & Native iOS/iPadOS Scope**: Yes. Delivers Frame-0 editorial publication mastheads (`ArticlePublicationMastheadView`, `PublisherWordmarkService`, `SourceFaviconView`) in native Swift/SwiftUI (`DesignTokens`, zero Liquid Glass on content cards per `AGENTS.md` §7 D8; bounded LRU JSON cache in `Caches/`, never `UserDefaults`, per D3; all Edge HTTP routed through `ResilientHTTPClient` per D6; Swift 6 strict concurrency per D1; zero direct `cdn.brandfetch.io` or `BRANDFETCH_CLIENT_ID` coupling on iOS).
- **Cloudflare-First / Zero-AWS Policy**: Yes. Runs entirely on Cloudflare Workers (`readerpod-edge-gateway` with embedded `@resvg/resvg-wasm`), Cloudflare R2 (`CONTENT_BUCKET`), Cloudflare Queues (`IMPORT_QUEUE`), Cloudflare AI Gateway BYOK (`custom-firecrawl`), and Django Ninja + PlanetScale PostgreSQL. Zero AWS services.
- **Three-Zone Privacy & Copyright Isolation**: Yes. Stores strictly Zone A public publisher brand metadata and assets keyed by normalized domain; never scrapes paywalled article bodies and never leaks Zone B/C user library records into Zone A keys.
- **4-Class Image Separation (`ADR-0012`)**: Yes. Publisher logos, symbols, and icons remain strictly Class 2 (`Organization` / Publication) and MUST NEVER be substituted into Class 1 individual human `Author Avatar` slots.
- **D9 Signal-Driven & Zero Hardcoded Editorial Lists**: Yes. Zero hardcoded publisher domain whitelists, static publisher color palettes, or per-site HTML scrapers. Brand resolution uses first-party HTML signals and deterministic Brandfetch Markdown parsing via Firecrawl.
- **Zero-LLM & Discover V2 Zero-Background-Generative-AI Boundary (`ADR-0011`, `ADR-0014`)**: Yes. Publisher brand enrichment invokes **0 LLM calls** — Brandfetch Markdown is parsed strictly deterministically via regex and Markdown structure (`parseBrandfetchMarkdown`). Async `kind: "publisher_brand_enrich"` jobs emit **0** calls to translation, AI summaries, TTS, STT, embeddings, or paid Discover search.

## Decision

### 1. Two-Path Acquisition Strategy

```text
  ┌────────────────────────────────────────────┐    ┌───────────────────────────────────────────┐
  │ Path A: Curated Discover (Proactive)       │    │ Path B: User-Imported / Shared Links      │
  │ refreshDiscoverCatalog -> JEV Triage Pass  │    │ (Lazy Cache-Aside / Fill-on-Miss)         │
  │  • Skip jev_triage_action ===              │    │  • POST /v1/extract (non-blocking         │
  │    "suppress_from_discover"                │    │    ctx.waitUntil seed / enqueue on miss)  │
  │  • Batch-lookup R2 -> hydrate DiscoverCard │    │  • GET /v1/publishers/brand?domain=...    │
  │  • Enqueue missing/incomplete domains ->   │    │    (read-through R2 hit or fill-on-miss)  │
  │    IMPORT_QUEUE { publisher_brand_enrich } │    └────────────────────┬──────────────────────┘
  └─────────────────────┬──────────────────────┘                         │
                        └───────────────────────┬────────────────────────┘
                                                ▼
                  ┌──────────────────────────────────────────────────────────┐
                  │   Permanent R2 Brand Store + PostgreSQL SSOT             │
                  │   • publishers/by-domain/<domain>.json                   │
                  │   • publishers/assets/<sha256>.<ext>                     │
                  │   • publishers/locks/<domain>.json (15-min dedup lock)   │
                  │   • Django PublisherProfile (async POST /publishers/     │
                  │     upsert via X-Worker-Secret)                          │
                  └─────────────────────────────┬────────────────────────────┘
                                                │ On miss / missing color or logo
                                                ▼
                  ┌──────────────────────────────────────────────────────────┐
                  │   2-Layer Cost-Minimized Waterfall (Zero Brandfetch Key) │
                  │   Layer 0 ($0): First-party theme-color / mask-icon /    │
                  │                 og:site_name                             │
                  │   Layer 1 (1 Firecrawl credit, ONLY on miss):            │
                  │            Firecrawl /v1/scrape brandfetch.com/<domain>  │
                  │            via CF AI Gateway BYOK -> Pure Regex Parser   │
                  │            -> R2 SVG archive + @resvg/resvg-wasm PNG     │
                  └──────────────────────────────────────────────────────────┘
```

#### Path A: Curated Discover & JEV-Vetted Content (Proactive Pre-Build)
- Runs inside `refreshDiscoverCatalog` (`infra/workers/discover.ts`) **immediately after the TypeSafe Jev Article Intelligence triage pass completes**:
  1. Collects all unique `source_domain`s across **Discover-eligible / JEV-vetted items** (`it.jev_triage_action !== "suppress_from_discover"`). Suppressed low-quality or spam items are explicitly excluded so zero Firecrawl credits or R2 writes are spent on rejected domains.
  2. Performs a batch R2 read (`lookupPublisherBrandBatch(env, domains)`) and hydrates every `DiscoverCatalogArticle` with existing permanent R2 brand fields (`publisher_site_name`, `publisher_brand_color`, `publisher_logo_url`, `publisher_logo_svg_url`, `publisher_icon_url`).
  3. For every JEV-approved domain missing from R2, missing a logo, or missing a chromatic `brand_color_hex` (and not inside its 30-day negative-cache cooldown), non-blockingly (`ctx.waitUntil`) enqueues `{ kind: "publisher_brand_enrich", domain, siteName, trigger: "discover_refresh" }` onto `IMPORT_QUEUE` (R2-deduped).
- `/v1/discover/feed` and section handlers run `hydrateDiscoverCardsWithPublisherBrandRegistry` alongside `hydrateDiscoverCardsWithAuthorRegistry` so every `DiscoverCard` returned to iOS carries live R2 asset URLs and chromatic hex colors (and automatically enqueues any still-missing Discover domain).
- On iOS (`applyLiveDiscoverResponse` in `ReaderPodAppStore.swift`), pre-built R2 brand metadata is immediately persisted into `EditorialBrandMetadataCache` and logo PNGs warmed so tapping any Discover article renders its exact publication masthead on **Frame 0** with **zero client enrichment roundtrips**.

#### Path B: User-Imported & Shared Links (Lazy Cache-Aside / Fill-on-Miss)
- ReaderPod performs **no upfront bulk scraping** of arbitrary domains outside curated Discover.
- Arbitrary user-shared or imported domains are enriched strictly on first user interaction via two entrypoints:
  1. **Extraction Hook (`POST /v1/extract`, `infra/workers/extract.ts`)**: After successful web article extraction in `handleWebExtract`, when `env.CONTENT_BUCKET` is bound and the domain has no complete R2 brand record yet, schedules a non-blocking `ctx.waitUntil` check that seeds discovered first-party `theme_color` + `site_name` or enqueues `{ kind: "publisher_brand_enrich", domain, themeColorHex, siteName, trigger: "extract" }` — adding zero latency to `/v1/extract`.
  2. **Read-Through Lookup (`GET /v1/publishers/brand?domain=...`)**: When iOS opens an article whose domain is not yet locally cached (`ArticlePublicationMastheadView` -> `PublisherBrandRegistryClient.resolve(domain:)` via `ResilientHTTPClient`), the Edge Worker reads `publishers/by-domain/<domain>.json`; on cache miss or incomplete record, executes the bounded 3-layer waterfall, writes the result permanently to R2, async-syncs to Django PostgreSQL, and serves the canonical payload. Every subsequent open across all users and devices is an instant R2 hit (`cache_status: "hit"`, zero outbound Brandfetch/Firecrawl calls).

### 2. Two-Layer Cost-Minimized Enrichment Waterfall (Zero Brandfetch Client ID)

#### Layer 0: Free First-Party HTML Signals ($0)
- Consumes optional `themeColorHex` (`#RGB` / `#RRGGBB` from HTML `<meta name="theme-color">` and `<link rel="mask-icon" color>`) and `siteName` (`og:site_name` / JSON-LD `publisher.name`) hints extracted from the article HTML or passed by the caller.
- Enforces a strict chromaticity filter (shared across Edge and iOS) that rejects white, black, and neutral UI chrome grays:
  - Normalize to `#rrggbb`, compute `r, g, b` in `[0, 1]`, `maxC = max(r, g, b)`, `minC = min(r, g, b)`, `saturation = maxC > 0 ? (maxC - minC) / maxC : 0`.
  - Accept only when `maxC >= 0.12 && saturation >= 0.18 && !(maxC > 0.92 && saturation < 0.16)`.
- When chromatic, records `brand_color_hex` with `brand_color_source: "first_party_html"`.

#### Layer 1: Firecrawl Cloud Scrape of `https://brandfetch.com/<domain>` + Edge `@resvg/resvg-wasm` SVG->PNG (1 Credit ONCE per domain)
- Completely decoupled from Brandfetch Logo API (`BRANDFETCH_CLIENT_ID` is NOT required anywhere in Worker or iOS).
- Executed **strictly** when `brand_color_hex` is missing **OR** logo assets are missing in R2.
- Guarded by four mandatory pre-flight checks:
  1. **Kill-Switch**: `env.PUBLISHER_BRAND_FIRECRAWL_ENABLED !== "false"`.
  2. **30-Day Negative-Cache Cooldown**: Skipped if `firecrawl_attempted_at` is present and `< 30 days` old (unless `forceRefresh: true`).
  3. **15-Minute Anti-Stampede Lock**: Checks/acquires `publishers/locks/<domain>.json` (15-min TTL) in R2 before making any outbound call.
  4. **Shared Fail-Closed Transport**: Reuses `resolveFirecrawlTransport(env)` from `infra/workers/author-firecrawl.ts` (`ADR-0020`):
     - **Primary**: Cloudflare AI Gateway Custom Provider BYOK (`CF_AIG_TOKEN` + `CF_AIG_FIRECRAWL_PROVIDER`, slug `custom-firecrawl` on `readerpod-ai-gateway`, `cf-aig-authorization` header, **strictly omitting `Authorization`** so AI Gateway injects the stored BYOK key centrally).
     - **Fallback**: Direct Firecrawl Cloud (`https://api.firecrawl.dev/v1/scrape` with `Authorization: Bearer <FIRECRAWL_API_KEY>`).
     - **Unconfigured**: Zero outbound calls, graceful non-fatal return.
- Issues `POST ${transport.baseUrl}/scrape` with `{ url: "https://brandfetch.com/" + domain, formats: ["markdown"], proxy: "basic", maxAge: 0 }` and a bounded 12-second timeout.
- **Edge SVG -> Retina PNG Rasterization (`@resvg/resvg-wasm`)**:
  - Every validated vector SVG (`logo_light_svg`, `logo_dark_svg`, `symbol_svg`, SVG `icon`) is archived permanently to R2 AND immediately rasterized inside the Worker via embedded Rust WASM (`@resvg/resvg-wasm`, ~950 KB gzipped) into crisp transparent Retina PNGs (`height: 120px` for horizontal wordmarks, `width: 256px` for icons) saved permanently as `publishers/assets/<sha256>.png`.
  - Native iOS, iPadOS, ShareExtension, and Widgets consume ready-to-render R2 PNG URLs directly via `UIImage(data:)` with zero client-side WebView overhead and zero third-party Brandfetch CDN hotlinks.
- **Deterministic Markdown Parser (`parseBrandfetchMarkdown(markdown, domain)`) — ZERO LLM Calls**:
  - Uses pure regex and Markdown structure parsing (zero LLM tokens, zero non-deterministic hallucinations) to extract:
    - Brand color swatches (`#HEX`, color name, `RGB: r, g, b`, and hex-only swatches), classifying each into `{ hex, name, rgb, role: "accent" | "dark" | "light" | "neutral", is_chromatic }` and selecting the primary chromatic accent swatch as `brand_color_hex` (`brand_color_source: "firecrawl_brandfetch"`).
    - Light/dark Logo SVG & PNG URLs, Symbol SVG/PNG URLs, and Icon URLs from `cdn.brandfetch.io` / `asset.brandfetch.io` links — downloading, validating, and permanently mirroring any still-missing assets into R2.
    - Publisher metadata: `site_name`, `brand_description`, `brand_industry`, and `social_links[]`.
- Persists the complete `PublisherBrandRecord` permanently into R2 (`publishers/by-domain/<domain>.json`) with `firecrawl_attempted_at` stamped, and asynchronously (`ctx.waitUntil`) syncs to Django PostgreSQL SSOT (`POST /v1/publishers/upsert` via `DJANGO_BACKEND` / `BACKEND_ORIGIN` with `X-Worker-Secret`).

### 3. Canonical Wire Contract, R2 Layout & PostgreSQL Schema

#### A. Cloudflare R2 Object Layout (`CONTENT_BUCKET`)

| R2 Key Pattern | Purpose | Lifecycle / Retention |
| :--- | :--- | :--- |
| `publishers/by-domain/<domain>.json` | Canonical `PublisherBrandRecord` (`schema_version: 1`) keyed by normalized lowercase domain | Permanent (updated only on explicit refresh or partial-field enrichment) |
| `publishers/assets/<sha256>.<ext>` | Content-addressed mirrored binaries (`.png`, `.svg`, `.webp`, `.jpg`, `.gif`, `.avif`) | Permanent & immutable (`max-age=31536000, immutable`) |
| `publishers/locks/<domain>.json` | Concurrent-enrichment anti-stampede dedup lock | 15-minute TTL |

#### B. Edge Worker Routes (`infra/workers/index.ts` & `infra/workers/publisher-brand.ts`)

| Route | Auth & Rate Limit | Behavior |
| :--- | :--- | :--- |
| `GET /v1/publishers/brand?domain=<domain>` | Public read-through; `"publishers"` rate-limit bucket enforced on cache miss | Accepts optional `theme_color` and `site_name` hints. Returns R2 hit immediately (`cache_status: "hit"`) or runs bounded lazy fill-on-miss and stores permanently in R2. |
| `POST /v1/publishers/brand/enrich` | `verifyOptionalEdgeAuth` + `checkEdgeRateLimit` | Explicit enrichment trigger accepting `{ domain, theme_color?, site_name?, force_refresh? }`. |
| `GET` / `HEAD /v1/publishers/asset/:key` | Public immutable CDN | Validates `:key` strictly against `/^[a-f0-9]{64}\.(?:png|svg|webp|jpg|gif|avif)$/` (400 on invalid/traversal). Serves R2 object `publishers/assets/<key>` with immutable caching and hardened headers. |

Canonical JSON response contract for `GET /v1/publishers/brand`:

| Field | Type | Description |
| :--- | :--- | :--- |
| `schema_version` | `integer` | Contract version (`1`) |
| `domain` | `string` | Normalized lowercase publisher domain (e.g. `theverge.com`) |
| `site_name` | `string \| null` | Canonical publisher display name |
| `brand_color_hex` | `string \| null` | Validated chromatic `#rrggbb` masthead accent color |
| `brand_color_source` | `string \| null` | `first_party_html` \| `svg_fill` \| `firecrawl_brandfetch` \| `none` |
| `brand_colors` | `PublisherBrandColorSwatch[]` | `[{ hex, name, rgb, role: "accent" \| "dark" \| "light" \| "neutral", is_chromatic }]` |
| `logo_light_url` | `string \| null` | Permanent R2 CDN URL (`/v1/publishers/asset/<sha256>.png`) for light-theme wordmark |
| `logo_dark_url` | `string \| null` | Permanent R2 CDN URL for dark-theme wordmark |
| `logo_light_svg_url` | `string \| null` | Permanent R2 CDN URL for lossless light SVG logo |
| `logo_dark_svg_url` | `string \| null` | Permanent R2 CDN URL for lossless dark SVG logo |
| `symbol_svg_url` | `string \| null` | Permanent R2 CDN URL for lossless brand symbol SVG |
| `icon_url` | `string \| null` | Permanent R2 CDN URL for square `128x128` PNG icon |
| `logo_source` | `string \| null` | Asset provenance (`brandfetch_logo_api` \| `firecrawl_brandfetch` \| `first_party` \| `none`) |
| `brand_description` | `string \| null` | Public publisher description |
| `brand_industry` | `string \| null` | Publisher industry classification |
| `social_links` | `string[]` | Canonical publisher social profile URLs |
| `status` | `string` | `complete` \| `partial` \| `not_found` |
| `cache_status` | `string` | `hit` \| `miss_enriched` \| `negative_cache_hit` \| `locked` |
| `firecrawl_used` | `boolean` | `true` if Layer 2 Firecrawl contributed to this record |
| `updated_at` | `string` | ISO-8601 UTC timestamp |

#### C. Discover Card & Catalog Payload Additions (`infra/workers/discover.ts`, `DiscoverModels.swift`)
Five additive optional fields hydrated directly from the R2 Publisher Brand Registry (100% backward-compatible via `decodeIfPresent`):
- `publisher_site_name`: `string | null`
- `publisher_brand_color`: `string | null`
- `publisher_logo_url`: `string | null`
- `publisher_logo_svg_url`: `string | null`
- `publisher_icon_url`: `string | null`

#### D. Cloudflare Queue Payload (`IMPORT_QUEUE`)
```json
{
  "kind": "publisher_brand_enrich",
  "domain": "theverge.com",
  "siteName": "The Verge",
  "themeColorHex": "#3cffd0",
  "trigger": "discover_refresh",
  "forceRefresh": false,
  "enqueuedAt": "2026-12-09T09:00:00Z"
}
```
Allowed `trigger` values: `"discover_refresh"` (Path A JEV-vetted pre-build), `"extract"` (Path B lazy web-extract hook), `"manual"` (explicit enrich).

#### E. Django PostgreSQL SSOT (`backend/apps/discovery/`)
Additive, expand-only migration `backend/apps/discovery/migrations/0006_publisher_brand_registry.py` (depending on `("discovery", "0005_author_registry_v2")`) extends `PublisherProfile` (`discovery_publisher_profile`) without breaking existing rows:

| Column | Django Field Definition | Purpose |
| :--- | :--- | :--- |
| `brand_color_hex` | `CharField(max_length=16, blank=True, default="")` | Normalized lowercase chromatic `#rrggbb` accent |
| `brand_colors` | `JSONField(default=list, blank=True)` | Full structured swatch list (`{hex, name, rgb, role, is_chromatic}`) |
| `brand_color_source` | `CharField(max_length=64, blank=True, default="")` | `first_party_html` \| `svg_fill` \| `firecrawl_brandfetch` \| `none` |
| `logo_svg_r2_key` | `CharField(max_length=512, blank=True, default="")` | R2 key for light SVG wordmark |
| `logo_dark_r2_key` | `CharField(max_length=512, blank=True, default="")` | R2 key for dark PNG wordmark |
| `logo_dark_svg_r2_key` | `CharField(max_length=512, blank=True, default="")` | R2 key for dark SVG wordmark |
| `symbol_svg_r2_key` | `CharField(max_length=512, blank=True, default="")` | R2 key for symbol SVG |
| `icon_r2_key` | `CharField(max_length=512, blank=True, default="")` | R2 key for `128x128` square icon PNG |
| `brand_description` | `TextField(blank=True, default="")` | Public brand summary |
| `brand_industry` | `CharField(max_length=128, blank=True, default="")` | Industry label |
| `social_links` | `JSONField(default=list, blank=True)` | Verified social URLs |
| `firecrawl_attempted_at` | `DateTimeField(null=True, blank=True)` | Timestamp of last Layer 2 attempt (supports 30-day cooldown) |

Django Ninja routes (`backend/apps/discovery/publisher_api.py`, mounted at `/publishers` under `/v1`):
- `GET /v1/publishers/brand?domain=<domain>` (`auth=optional_clerk_auth`): returns `400` on invalid/empty domain, `404` on Postgres miss, `200` with `PublisherBrandProfileSchema`.
- `POST /v1/publishers/upsert` (`auth=worker_or_clerk_auth`, **fail-closed**): rejects anonymous callers (`401`); accepts Edge Worker (`X-Worker-Secret`) or authenticated callers and runs partial-merge `resolve_or_upsert_publisher` (normalizing `#rrggbb`, ignoring invalid hex strings, and never clobbering existing verified fields with empty strings).

#### F. Native iOS / iPadOS Client Resolution Priority (`ios/`)
- **Wordmark (`PublisherWordmarkService`)**: Permanent Cloudflare R2 PNGs (`logoLightURL`, then `logoDarkURL`) from `EditorialBrandMetadataCache` (pre-hydrated from Discover or fetched via `PublisherBrandRegistryClient` over `ResilientHTTPClient`). Zero `BRANDFETCH_CLIENT_ID` or direct `cdn.brandfetch.io` requests (enforced by CI Rule `NO_DIRECT_BRANDFETCH_ON_IOS`).
- **Icon (`SourceFaviconView`)**: (1) Permanent R2 PNG `iconURL` from `EditorialBrandMetadataCache` -> (2) Google favicon fallback.
- **Masthead Rendering (`ArticlePublicationMastheadView`)**: Frame 0 renders synchronously from `EditorialBrandColorExtractor.cachedBannerColor` + `PublisherWordmarkService.cachedWordmark`; async `.task(id:)` invokes `PublisherBrandRegistryClient.resolve(domain:)` on local miss for non-X sources with in-flight deduplication and per-session negative caching.

### 4. Security, Cost & Legal Resilience Controls

#### A. SVG Asset Security (Zero Stored XSS)
- **Ingestion Validation**: Maximum `512 KB` payload size; UTF-8 body MUST start with `<svg` or `<?xml` containing `<svg`; **hard rejection** of any SVG containing `<script`, `javascript:`, `<foreignObject`, or inline event handler attributes (`on[a-z]+\s*=`).
- **Response Hardening**: Served from `GET`/`HEAD /v1/publishers/asset/:key` with:
  - `Content-Type: image/svg+xml; charset=utf-8`
  - `Content-Security-Policy: sandbox; default-src 'none'; style-src 'unsafe-inline'`
  - `X-Content-Type-Options: nosniff`
  - `Cache-Control: public, max-age=31536000, immutable`

#### B. Raster Asset Security & Native Rendering Boundary
- **Ingestion Validation**: Maximum `2 MB` payload size plus strict binary magic-byte verification (PNG, JPEG, WebP, GIF, AVIF).
- **Path-Traversal Prevention**: Asset route enforces `/^[a-f0-9]{64}\.(?:png|svg|webp|jpg|gif|avif)$/` before reading R2.
- **Native UIKit Boundary**: Because `UIImage(data:)` cannot natively decode SVG, iOS renders validated PNGs (`logoLightURL`, `iconURL`) via `UIImage` while lossless SVGs (`logoLightSVGURL`, `logoDarkSVGURL`, `symbolSVGURL`) remain archived in R2 and stored in `PublisherBrandProfile` for future vector-capable or print/macOS surfaces.

#### C. Cost, Anti-Stampede & Secret Hygiene Controls
- **15-Minute R2 Dedup Lock (`publishers/locks/<domain>.json`)**: Prevents concurrent duplicate Firecrawl scrapes for the same domain during traffic spikes or queue retries.
- **30-Day Negative-Cache Cooldown (`firecrawl_attempted_at`)**: Personal blogs and long-tail domains absent from Brandfetch are skipped for 30 days after a single attempt instead of burning credits on repeat views.
- **Operational Kill-Switch (`PUBLISHER_BRAND_FIRECRAWL_ENABLED`)**: Configured in `infra/wrangler.jsonc` (`"true"` by default); setting `"false"` immediately halts all Firecrawl calls while keeping permanent R2 serving and Layer 0 operational.
- **Hard Unit-Economics Ceiling**: At most **1 Firecrawl credit per unique domain ever** (~1,000 credits total for 1,000 unique publishers across all users; **$0** for every subsequent read via zero-egress R2; **0** LLM tokens; **0** Brandfetch API keys or Client IDs).
- **Secret Hygiene**: Zero Brandfetch credentials needed; Firecrawl credentials route exclusively through Cloudflare AI Gateway BYOK (`custom-firecrawl`).

#### D. Legal & Upstream Resilience / Graceful Degradation Exit Path
If `brandfetch.com` changes its web Markdown layout, introduces bot blocks, or updates its Terms of Service to prohibit scraping:
1. Flip `PUBLISHER_BRAND_FIRECRAWL_ENABLED="false"` to stop Firecrawl brand scrapes instantaneously without a code rollout.
2. Every previously enriched publisher record and asset in R2 (`publishers/by-domain/` + `publishers/assets/` SVG & PNGs) and PostgreSQL (`PublisherProfile`) continues serving permanently with zero regression.
3. Newly encountered domains degrade cleanly through **Layer 0** (first-party `<meta name="theme-color">`, `<link rel="mask-icon" color>`, `og:site_name`) and client-side **favicon hue clustering** (`EditorialBrandColorExtractor`) with zero schema changes or client crashes.

### 5. Explicit Non-Goals & Prohibited Patterns

| Prohibited / Out-of-Scope Item | Binding Rule |
| :--- | :--- |
| **LLM Brand Parsing** | Prohibited — `parseBrandfetchMarkdown` MUST remain 100% deterministic regex + Markdown structure with 0 LLM calls. |
| **Hardcoded Publisher Domain Lists or Color Maps** | Prohibited per `AGENTS.md` §7 D9 and CI guards (`scripts/ios-architecture-guard.sh` Rule 53, `infra/workers/__tests__/architecture-guard.test.mjs`). |
| **Upfront Bulk Web Scraping** | Prohibited — proactive pre-build applies exclusively to JEV-vetted Discover domains (`jev_triage_action !== "suppress_from_discover"`); all other domains use lazy cache-aside. |
| **Publisher Logo as Author Avatar** | Prohibited per `ADR-0012` 4-Class Image Separation. |
| **AWS Services or Laptop Prod Deploys** | Zero AWS services; all production Worker/Django deployments MUST run via GitHub Actions CI (`.github/workflows/deploy-cloudflare.yml` per `AGENTS.md` §7 D7). |

## Verification Plan & Permanent Anti-Regression Guards

1. **ADR & SDD Governance**: `bash scripts/adr-governance-check.sh` passes with 0 violations; zero hardcoded local paths or secrets committed.
2. **Edge Worker Pipeline & Contracts**: `cd infra && npx tsc --noEmit`, `workers/__tests__/publisher-brand.test.mjs` (deterministic Brandfetch Markdown parsing, Layer 1 PNG/SVG R2 mirroring + XSS rejection, SVG chromatic fill short-circuit vs. monochrome Layer 2 fallthrough, CF AI Gateway BYOK `custom-firecrawl` + R2 permanent hit verification, 15-min dedup lock, 30-day negative cache, `PUBLISHER_BRAND_FIRECRAWL_ENABLED="false"` kill-switch, Discover JEV-vetted proactive enqueue skipping `suppress_from_discover`, asset CDN immutable caching + SVG sandbox CSP + path-traversal rejection), `workers/__tests__/architecture-guard.test.mjs`, `workers/__tests__/discover.test.mjs`, `bash scripts/extraction-regression-gate.sh`, and `bash scripts/contract-check.sh` pass 100%.
3. **Django Backend SSOT & Migration**: `python manage.py check`, `python manage.py makemigrations --check --dry-run` (verifying `0006_publisher_brand_registry`), `pytest apps/discovery/tests/test_publisher_brand_registry.py apps/discovery/tests/test_registry.py`, and `ruff check` pass 100%, covering partial-merge upsert semantics, fail-closed `worker_or_clerk_auth` (`401` anonymous, `200` valid `X-Worker-Secret`), and `GET /v1/publishers/brand`.
4. **Native iOS/iPadOS Client**: `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`, `bash scripts/ios-architecture-guard.sh`, and clean `xcodebuild` iOS Simulator build with zero Swift 6 concurrency errors.

## Consequences

- **Positive**: Eliminates per-device third-party Brandfetch CDN fan-out and fragile monochrome-favicon color guesswork; achieves Frame-0 editorial mastheads on Discover articles and single-miss permanent cross-user caching on user-imported links; caps external scrape spend at at most 1 Firecrawl credit per unique domain ever with zero LLM tokens; enforces defense-in-depth SVG XSS protection and immutable CDN delivery; maintains full compliance with `ADR-0012` 4-Class Image Separation and `AGENTS.md` §7 D9.
- **Trade-offs**: Introduces a bounded Layer 2 Firecrawl scrape dependency (`brandfetch.com/<domain>`) on domains lacking both a first-party chromatic `theme-color` and chromatic SVG fill (mitigated by 15-min dedup locks, 30-day negative-cache cooldown, centralized CF AI Gateway BYOK metering, permanent R2 storage, and instant `PUBLISHER_BRAND_FIRECRAWL_ENABLED` kill-switch); increases R2 object count linearly with unique publisher domains (negligible storage footprint under `<= 2 MB` raster / `<= 512 KB` SVG caps and zero R2 egress fees).
- **Exit / Migration Path**: All new Discover card fields (`publisher_*`), iOS `EditorialBrandMetadataCache.Entry` fields, and PostgreSQL `PublisherProfile` columns (`0006_publisher_brand_registry`) are strictly additive and backward-compatible; Layer 2 can be toggled off via environment variable at any time while Layer 0, Layer 1, and all permanently archived R2/PostgreSQL brand profiles continue operating seamlessly.
