# ADR-0019: Unified Defuddle HTML Extraction & Single Source of Truth (SSOT) Import Pipeline

- **Status**: Accepted (Body Format Evolved by `ADR-0033`)
- **Date**: 2026-12-09
- **Related Issue**: `#19`
- **Related Spec**: `#1`, `#9`, `#11`, `#28`, `#33`, `#34`, `specs/001-article-import-and-library/spec.md`, `specs/002-discover-and-cold-start/spec.md`
- **Extends**: `docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md`, `docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md`
- **Superseded in Part By**: `docs/adr/ADR-0033-markdown-first-content-architecture.md` (replaces canonical JSON body payload storage with authoritative R2 Markdown + minimal structured sidecar while retaining this ADR's Defuddle + Readability extraction & Edge SSOT)
- **Owners**: Backend / Edge Extraction & Library Engineering

## Context

Prior to this decision, ReaderPod maintained **three independent HTML extraction implementations** across its stack:

1. **Cloudflare Edge Worker (`infra/workers/extract.ts`)**: `linkedom` + `@mozilla/readability` + custom DOM/hero preprocessing.
2. **Django Container (`backend/apps/extraction/service.py`)**: `httpx` + `BeautifulSoup` (`SemanticHTMLParser`), invoked synchronously during `POST /v1/library/imports`.
3. **iOS Client (`LiveWebArticleExtractor.swift`)**: lightweight regex/HTML fallback used only when the Edge endpoint is unreachable.

This three-way split caused severe architectural drift and user-visible regressions:
- **Cross-surface inconsistency**: Discover previews and Reader direct loads used Edge Worker extraction, while saving an article to Queue via `POST /v1/library/imports` triggered Django's independent `BeautifulSoup` scrape — resulting in missing hero banners (`block_type: "cover"` was also missing from Django's `BlockTypeLiteral`), dropped `<picture><source srcSet>` responsive images, and stripped multi-figure illustrations.
- **Readability's structural limitations on modern web pages**: `@mozilla/readability` (designed in 2010 for simpler blog markup) aggressively drops React/SSR `<figure>` slots, full-bleed lead photography, multi-column figure blocks, and `<picture>` elements outside the inner `<p>` cluster (e.g., retaining only 2 of 10 editorial images on Quanta Magazine and 5 of 9 on Works in Progress).
- **Maintenance burden & D9 risk**: Hand-tuning custom regex/DOM heuristics around Readability's omissions tempts site-specific patches, violating `AGENTS.md` §7 D9 (Zero Hardcoded Site/Publisher Whitelists).

## Constitution & Constraint Check

- **Matter-first & Native iOS/iPadOS Scope**: Yes. Preserves native Swift/SwiftUI rendering and canonical block contracts (`cover`, `image`, `video`, `tweet`, `paragraph`, `heading`, `blockquote`, `list_item`, `code`, `table`, `formula`, `divider`).
- **Cloudflare-First / Zero-AWS Policy**: Yes. `defuddle@0.19.13` (MIT license, 342 KB pure JS bundle, zero Node.js built-in imports) runs natively inside Cloudflare Workers alongside `linkedom/worker`. Zero AWS dependencies, zero paid third-party scraping APIs added.
- **Three-Zone Privacy & Copyright Isolation**: Yes. Zone C (`saved_via == "authorized_web"`) private captures bypass the Edge pre-extraction interceptor and never touch Zone A R2 extraction caches. All paywall allowlist & blocklist gates (`KNOWN_PAYWALLED_DOMAINS`, `PAYWALL_ALLOWLIST_DOMAINS`) continue to execute before any fetch.
- **D9 Signal-Driven & SSOT Discipline**: Yes. Replaces custom DOM-rescue guesses with a community-maintained, signal-driven open-source extractor (used in production by Obsidian Web Clipper and Karakeep) and collapses Edge + Django imports onto a single extraction source of truth.

## Verification Spike: Defuddle vs. Mozilla Readability A/B Benchmark

On 2026-12-09, we ran a direct A/B spike (`defuddle@0.19.13` vs. `@mozilla/readability@0.6.0` on `linkedom@0.18.15` after `normalizeLazyImagesAndStripNoise`) across all 11 L1 Golden HTML fixtures and 6 live public articles:

| Corpus / Live Target | Readability Words / Imgs | Defuddle Words / Imgs | Delta & Finding |
|---|---:|---:|---|
| **LIVE** Quanta Magazine (`how-space-and-time-could-be-a-quantum-error-correcting-code-20190103`) | `2,441` / `2` | **`2,523` / `10`** | **+400% images** (recovers 2880×1220 lede image at `[0]` + 8 scientist portraits & Escher diagram) |
| **LIVE** Works in Progress (`the-maintenance-race`) | `7,112` / `5` | **`7,263` / `9`** | **+80% images** (+151 words; preserves NASA/Rowntree/Getty/Wikimedia figures) |
| **LIVE** Martin Fowler (`write-ahead-log`) | `~1,800` / `0` | **`~1,800` / `1`** | Preserves technical architecture diagram dropped by Readability |
| **LIVE** Simon Willison (`one-shot-python-tools`) | `792` / `1` (`8` code) | `789` / `1` (`8` code) | Parity on technical prose + fenced code blocks |
| **LIVE** Dan Luu (`input-lag`) | `4,895` / `0` | **`4,912` / `0`** | Slight word recovery, zero regressions |
| **L1** `guardian-illustrated.html` | `77` / `2` | **`92` / `2`** | +15 words recovered, all images preserved |
| **L1** `nyt-longform.html` | `180` / `1` | **`197` / `1`** | +17 words recovered, hero preserved |
| **L1** `substack-newsletter.html` | Parity | Parity | `<picture>` diagram, cover hero, author preserved |
| **L1** `medium-article.html` | Parity | Parity | Cover, inline figure caption, blockquote preserved |
| **L1** `youtube-transcript.html` (static fixture) | **`100` / `0`** | `0` / `0` | Defuddle's built-in YouTube extractor expects live player JSON → **proves Tier-2 Readability fallback is mandatory** |
| **L1** `wechat-article.html` | Dedicated `#js_content` | Dedicated `#js_content` | Must keep dedicated WeChat protocol adapter (preserves `晚点LatePost · 林晴`, strips avatar/QR noise) |

## Decision

### 1. Adopt `defuddle` as Primary Edge HTML Extractor + `@mozilla/readability` Tier-2 Safety Fallback
In `infra/workers/extract.ts`:
- Keep protocol-specific adapters first: **FxTwitter** (`api.fxtwitter.com` for X Posts & X Long Articles) and **WeChat** (`#js_content`).
- For standard web HTML:
  1. Run `normalizeLazyImagesAndStripNoise(defuddleDoc, effectiveUrl)` first (resolving case-sensitive `linkedom` `srcSet`/`srcset`, `<picture><source>`, and `data-src` lazy images).
  2. Run `new Defuddle(defuddleDoc, { url: effectiveUrl }).parse()` and walk its cleaned HTML through `walkDomToBlocks`.
  3. Accept Defuddle (`extractor_provider: "dom_defuddle"`) when it produces `>= 2` prose blocks AND `>= 25` effective words.
  4. Otherwise fall back cleanly to `@mozilla/readability` (`extractor_provider: "dom_readability"`), and finally to semantic `<article>`/`<main>`/`<body>` containers.
- **Universal Lead Image Cover Promotion (Zero Site Lists)**: When no playable hero video exists and `parsedBlocks[0]` is a non-noise `image` block preceding prose, promote it directly to `block_type: "cover"` even when `og:image` sits on a separate social CDN host (e.g., Quanta Magazine's `2880×1220` editorial lede vs. CloudFront social thumbnail), deduplicating any matching inline copy.
- Bump Zone A R2 extraction cache key from `cache/extract/v4/` to `cache/extract/v5/` so legacy Readability-only cache entries transparently refresh.

### 2. Unify `POST /v1/library/imports` onto the Edge Extraction SSOT
Eliminate the duplicate BeautifulSoup scrape on public imports:
- **Cloudflare Edge Gateway (`infra/workers/index.ts`)**: Intercept `POST /v1/library/imports` (when `saved_via !== "authorized_web"`, URL is public HTTP(S), and `preextracted_content` is not already supplied). Invoke `handleWebExtract` in-process with a bounded timeout (non-fatal on any error), map the canonical blocks/metadata/quality fields into `preextracted_content`, and forward the enriched JSON request to the Django Cloudflare Container.
- **Django Library API (`backend/apps/library/api.py`)**:
  - Extend `BlockTypeLiteral` with `"cover"`, `"video"`, and `"tweet"` to match `backend/apps/extraction/locators.py:ALLOWED_BLOCK_TYPES`.
  - Accept optional `preextracted_content` on `ImportRequestSchema`.
  - When `preextracted_content` is present and valid (non-empty blocks or `paywall_preview`), persist its canonical blocks (normalized through `build_content_blocks` while preserving deterministic `locator_id`s), title, authors, word count, detected language, and `access_state` directly into PostgreSQL (`CanonicalArticle.content_json`) and R2 (`content_store.put_json`), marking `ImportJob` `COMPLETED` with `provider_used = preextracted_content.extractor_provider` — **skipping Django's BeautifulSoup fetch entirely**.
  - Retain Django `ContentExtractionService` strictly as a resilience fallback when `preextracted_content` is absent (e.g., direct backend calls, Edge timeout, or offline unit tests).

### 3. Unverified Future Candidates (Out of Scope for This ADR)
- **Tier-3 Cloudflare Browser Rendering**: Remains available behind `CF_BROWSER_RUN_URL` (ADR-0011) for JS-only SPAs if needed; no live billing commitment added here.
- **Retiring iOS Client Regex Fallback**: `LiveWebArticleExtractor.swift` remains as an offline/fail-safe fallback until production telemetry confirms >= 99.9% Edge `/v1/extract` availability.

## Verification Plan & Acceptance Criteria

1. **L1 Golden HTML Corpus + Defuddle/Readability Fallback Tests**: `bash scripts/extraction-regression-gate.sh` passes all existing fixtures + new Fixture 20 covering Defuddle primary extraction, cross-CDN lead image cover promotion, and automatic Tier-2 Readability fallback on thin Defuddle output.
2. **SSOT Import Pipeline Unit & Contract Tests**:
   - Worker test verifies `POST /v1/library/imports` invokes `handleWebExtract`, attaches `preextracted_content` (with `cover` + `image` + `paragraph` blocks), skips `authorized_web`, and degrades gracefully if extraction fails.
   - Django test verifies `POST /v1/library/imports` with `preextracted_content` persists blocks directly to DB + R2 without calling `ContentExtractionService` and returns `"cover"`/`"video"`/`"tweet"` cleanly from `GET /v1/library/items/{id}/content`.
3. **Architecture, Contract, Typecheck & Live Canaries**:
   - `cd infra && npx tsc --noEmit` (0 errors)
   - `bash scripts/contract-check.sh` (Django OpenAPI + Edge JSON contracts PASS)
   - `bash scripts/ios-architecture-guard.sh` (all 53 rules PASS)
   - `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` (PASS)
   - Live Cloudflare Edge deploy (`wrangler deploy --containers-rollout none`) verified against Quanta Magazine, Works in Progress, The Guardian, and `bash scripts/synthetic-canary.sh` (5/5 PASS).

## Consequences

- **Positive**: Dramatically higher editorial image/diagram retention (+80% to +400% on illustrated long-form articles), single canonical extraction output shared by Discover, Reader, and Queue imports, zero custom site whitelists, zero extra runtime cost (`$0`, MIT license), and automatic safety fallback to Readability on edge cases.
- **Trade-offs**: Adds ~342 KB minified JS (~90 KB gzipped) to the Edge Worker bundle (well inside Cloudflare Workers' 10 MB paid / 1 MB free compressed limit); Django container image updates require a container rollout to activate server-side `preextracted_content` ingestion in production, while Edge pre-extraction degrades backward-compatibly (Django Ninja ignores unknown fields if an older container hasn't rolled out yet — verified safe).

## 2026-12-09 Addendum: Markdown-First Authoritative Body Format (`#19`, `#28`, `#33`, `#34`, `ADR-0033`)

Alex formally approved **Markdown-first** as ReaderPod's P0 authoritative article & translation body representation (replacing canonical JSON body payloads as long-term storage). Under this addendum:

1. **Preserved from ADR-0019 (Unchanged)**: Single-fetch Cloudflare Workers HTML extraction, `defuddle` primary extractor + `@mozilla/readability` Tier-2 safety fallback, dedicated WeChat `#js_content` & FxTwitter adapters, untouched-DOM media/hero/JSON-LD extraction, paywall allowlist/blocklist gates, quality signals, and the unified Edge SSOT `POST /v1/library/imports` pipeline. **Zero duplicate web fetches and zero parallel scraping pipelines.**
2. **Evolved by `ADR-0033`**: Instead of walking cleaned DOM directly into hand-rolled JSON `blocks` via `walkDomToBlocks`, Edge converts cleaned HTML through Defuddle's official Markdown converter (`defuddle/full` `createMarkdownContent` with a `linkedom/worker` `DOMParser` shim) and parses via `markdown-it` (MIT) into authoritative UTF-8 Markdown (`content_format: "markdown_v1"`) + a minimal structured sidecar (stable `locator_id`, UTF-16 `md_start`/`md_end` & `rich_spans`, structured `cover`/`video`/`tweet`/caption metadata, and `locator_aliases` — **zero duplicated prose**).
3. **Compatibility & Cutover**: Existing `/v1/extract` and `/v1/library/items/{id}/content` JSON APIs remain 100% backward-compatible for old iOS clients by deterministically projecting `blocks[]` from `(markdown_body, sidecar)`. Production rollout, historical conversion (zero re-scraping, zero re-translation), and instant rollback are governed by `ADR-0033` and Issue `#34`.

## 2026-12-10 Addendum: Shared Metadata-Only Origin Contract (`#9`, `#11`)

Issue `#9` closes the remaining split between full-content extraction and Discover cover metadata completion without creating a second authoritative parser:

1. **One Shared Contract**: `infra/workers/extract.ts` now exports the shared `OriginMetadata` / `OriginCoverCandidate` metadata-only contract. It reports canonical URL, original URL, truthful title/authors/publisher/published date/language/description, cover candidate (`editorial_image` vs `publisher_logo` vs `author_portrait` vs `generic_site_image`), extraction evidence, provider, and explicit access/error state. Full-content extraction publishes the same canonical article identity through `canonical_url`; curated/discovery titles remain separate catalog data and never overwrite original-origin metadata.
2. **Metadata-Only Scope**: `fetchOriginMetadata` reuses the existing URL Resolver (including SSRF validation, redirect resolution, cached resolutions, and its already-fetched lawful response) and caps resolver HTML capture through `maxHtmlBytes` instead of re-fetching or storing article bodies merely to obtain title/cover. It uses Defuddle's maintained metadata fields first and LinkeDOM only to read standard DOM metadata/evidence that Defuddle does not surface; `@mozilla/readability` remains solely the full-body safety fallback.
3. **Discover Integration**: `infra/workers/discover.ts` no longer contains the hand-written regular-expression OpenGraph parser. Missing-cover completion calls the same shared metadata-only extractor and rejects publisher logos/author portraits rather than treating brand marks as editorial covers. Image URLs are revalidated through the URL Resolver SSRF guard before reachability/dimension probes.
4. **Metascraper A/B Decision**: A local spike on the existing golden fixtures (`nyt-longform`, `wechat-official-account`, `personal-blog-essay`, `substack-newsletter`, `medium-article`, `guardian-illustrated`) compared the shared Defuddle contract against `metascraper@5.60.13` with official `image/author/date/publisher/title/url` rules. Findings: NYT and Substack were parity, including identical cover URLs; Metascraper's extra `publisher` values on Medium/Guardian/personal-blog fixtures were host/author inference rather than additional editorial evidence, while the shared contract correctly leaves unproven publishers `null`; covers were identical where present. Twenty repeated NYT metadata extractions cost ~65–78ms for the shared Defuddle path vs ~6ms for Metascraper in Node, but even the slower path is only ~3–4ms per candidate (~2.5s CPU per 700-candidate daily batch before async batching) and requires no additional parser. Metascraper adds Cheerio (~2.6MB uncompressed dependency tree) and a second authoritative metadata parser, increasing Workers bundle/security/maintenance surface. **Decision: do not adopt Metascraper** unless future fixtures show a material lawful metadata/cover quality gain that Defuddle cannot provide.
5. **Security & Failure Semantics**: Metadata extraction distinguishes `access_restricted` from transient fetch/parse failure, uses bounded streaming/timeouts/content-type validation, rejects private/loopback/non-HTTP cover URLs, and never fabricates covers. Prior successful catalog metadata must be retained when a later transient probe fails; persistent scheduling/backlog completion is owned by `#11` rather than this extraction contract.

This addendum does not reopen or replace the Markdown-first body pipeline (`ADR-0033`), the iOS offline fallback, or Django's resilience fallback. It removes only the duplicate Discover metadata parsing path and fixes the shared metadata contract used by lawful extraction flows.
