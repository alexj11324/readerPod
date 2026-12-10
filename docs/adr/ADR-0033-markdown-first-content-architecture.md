# ADR-0033: Markdown-First Authoritative Content Architecture, Conformance Contract & Phased Migration

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#33`
- **Related Spec**: `#28`, `#34`, `#19`, `specs/001-article-import-and-library/data-model.md`, `specs/003-cross-language-reading/data-model.md`, `specs/004-native-reader-audio-and-locator/data-model.md`, `specs/005-ai-co-reader/data-model.md`
- **Extends / Evolves**: `docs/adr/ADR-0019-unified-defuddle-extraction-and-ssot.md`, `docs/adr/0006-ai-provider-cost-governance-and-routing.md`, `docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md`, `docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md`
- **Owners**: Edge Extraction, Django Backend & Native iOS/iPadOS Reader Engineering

## Context & Product Decision

On 2026-12-09, Alex formally approved **Markdown-first** as ReaderPod's P0 authoritative body representation for articles and translations (`#28`, `#33`, `#34`, `#19`), transitioning away from storing canonical JSON `blocks[]` payloads as long-term authoritative body storage while early corpus scale keeps migration cost low.

The primary engineering motivation is to **reuse mature, permissive open-source HTML-to-Markdown and Markdown AST ecosystems**, retire brittle hand-rolled HTML/Markdown body converters across Edge, Django, and iOS, unlock lossless inline typography (`bold`, `italic`, `code`, `strike`, `link`, GFM tables, formulas), and improve AI document exchange for translation, summaries, and Folio — **without** sacrificing stable locators, bilingual reading, highlights/notes, reading progress, original/translated TTS, Folio citations, old iOS client compatibility, or three-zone privacy isolation.

This ADR locks the **concrete implementation architecture, dialect, minimal sidecar schema, cross-stack conformance suite, empirical benchmarks, dependency licenses, historical migration workflow, and production rollout/rollback gates**.

## Target Architecture (Approved)

```text
Cloudflare Workers single HTTP fetch
  ├── Verified origin `text/markdown` ───────────────────────────────────────────────┐
  └── HTML ──► untouched-DOM media/JSON-LD/hero ──► normalizeLazyImagesAndStripNoise │
             ──► WeChat #js_content / Defuddle (`defuddle/full`, `useAsync: false`)  │
                 / Tier-2 Readability fallback                                       │
             ──► Defuddle official `createMarkdownContent` (+ figure/caption bind) ◄─┘
             ──► `markdown-it` (MIT) AST normalizer (`infra/workers/markdown-content.ts`)
             ──► R2 Authoritative UTF-8 Markdown (`content_format: "markdown_v1"`)
                 + Minimal Structured Sidecar (`.sidecar.json` — ZERO duplicate prose)
             ├──► Edge/Django `/v1/*` JSON Envelope (backward-compatible `blocks[]` + additive `markdown_body`/`sidecar`)
             ├──► Native iOS/iPadOS Reader (`swift-markdown` AST once off hot paths → `Sendable` IR → TextKit 2 + Tables/Formulas)
             └──► Markdown AI Context (2,000-char translation context + compact `[blk_v1_*]` Folio grounding)
```

### Non-Negotiable Boundaries
- **Markdown-First, NOT Markdown-Only**: Authoritative article and translated body prose lives **once** in UTF-8 `.md` (never two parallel authoritative body stores long-term). JSON remains for API envelopes, minimal structured sidecars (locators, UTF-16 ranges, media/embed metadata, translation alignment, locator aliases), TTS timestamps, transcripts, and derived runtime/GRDB models.
- **Zero Extra Fetches & Zero New Paid APIs**: Ordinary web pages are fetched once. HTML → Markdown conversion runs locally inside Cloudflare Workers using `defuddle/full` (MIT). Discover V2 (`#11`/`#14`) keeps **0** background translation, summary, TTS, STT, or pre-warming calls.
- **Zero Forced Re-Scraping or Re-Translation**: Historical articles and translations convert deterministically offline from existing canonical JSON v1 objects in R2/PostgreSQL with an enforced runtime outbound-HTTP/AI guard (`OutboundNetworkGuard`).

## 1. Read Frog (`9d96fcb6d8e229fc5003ccb34002b74051b0f165`) Parity Audit

**License Boundary**: `mengxi-ream/read-frog` is dual-licensed **GPLv3 / Commercial** (`README.md`, `CONTRIBUTING.md`). ReaderPod treats it strictly as an **architectural mechanism reference — zero source code copied** (per `docs/architecture/governance.md` §5).

| Mechanism | Read Frog (`9d96fcb`) | ReaderPod Implementation (`#33`/`#34`) |
|---|---|---|
| Context building & singleflight | `webpage-context.ts`: `pendingWebPageContext` coalescing + `defuddle/full` `createMarkdownContent` capped at 2,000 chars. | Parsed once at Edge SSOT import/extract; upgraded `prompts/translation.ts` `article_context` cap `600 → 2,000` chars of canonical Markdown; bounded `ArticleDocumentProjectionCache` on iOS. |
| Scheduling, batching & cancel | `BatchQueue` (`%%` separator, individual fallback), `RequestQueue` (`429` pause-and-retry without mass-failing backlog), `cancelledScopes` checked before & after async cache lookup. | Explicit click-only on-demand translation; `%%` SSE streaming + individual retry; upgraded `LiveTranslationCache` on iOS with before/after cache cancellation checks, `429 Retry-After` pause-and-retry, and `NO_TRANSLATION_NEEDED` sentinel handling. |
| Marker / atom integrity | `html-attribute-markers.ts` + `inline-atom-tokens.ts`: validates markers on fresh outputs and cache reads; deletes poisoned cache hits; refuses to cache degraded outputs. | Added `verifyMarkdownMarkerIntegrity` in `infra/workers/markdown-content.ts`: validates balanced links/code/math/emphasis before emitting & before writing R2 cache, and bypasses/evicts poisoned R2 cache hits on read. |
| Translation cache keying | Dexie key hashes `(preparedText, provider, source, target, prompt, context)`. | Upgraded Edge writes to `cache/translations/v2/{targetLang}/{sha256(contentFormat|promptVersion|model|targetLang|contextDigest|normalizedText)}.json` with **read-only fallback to `cache/translations/v1/...`** so all 616 pre-existing R2 entries keep serving cache hits with zero re-translation. |

## 2. Firecrawl Billing Audit (Confirming Zero New Paid Scraping)

| Code Path | Formats Sent | Firecrawl Cloud Credits | Default / Policy |
|---|---|---|---|
| `extract.ts:fetchFirecrawlLocalFallback` | `["html", "markdown"]` (self-hosted only; hard-rejects `api.firecrawl.dev`) | **0 credits** | Optional Stage 2a (`ADR-0011`) |
| `extract.ts:fetchFirecrawlFallback` | `["markdown", "html"]` (`onlyMainContent: true`) | **1 credit / page** (no LLM JSON surcharge) | **Disabled by default** (`ALLOW_PAID_EXTRACTION_FALLBACK=true` required; always blocked in Discover) |
| `author-firecrawl.ts` (Layer 2 Author Registry) | `/v2/scrape`, `/v2/batch/scrape`, `/v2/crawl`; default `formats: ["markdown", "links"]`, optional structured `{"type":"json"}` format | **1 credit / page** by default; JSON mode costs 5 credits/page when explicitly enabled | Author Registry Layer 2 fallback only (`ADR-0020`, 24h R2+PG cached) |
| ReaderPod R2 JSON / Sidecar serialization | Local Worker / Django serialization | **0 credits** | Internal storage only |

**Clarification**: R2 JSON/sidecar serialization incurs **0 Firecrawl credits**. The 5-credit multiplier applies solely to Firecrawl Cloud's server-side LLM `formats: ["json"]` mode (confined to `author-firecrawl.ts`). This migration adds **zero** new Firecrawl or third-party scraping calls.

## 3. Open-Source Dependency Selection, Workers Compatibility & Licenses

| Runtime | Package & Version | License | Purpose & Measured Characteristics |
|---|---|---|---|
| Cloudflare Worker (`infra/`) | `defuddle@0.19.13` (`defuddle/full`) | MIT | Primary HTML extraction + official `createMarkdownContent` converter. Requires `infra/workers/dom-parser-shim.ts` (`linkedom/worker` `DOMParser`) imported before `defuddle/full` because Turndown checks `window.DOMParser` at module load; runs with `useAsync: false` and **0 Node.js built-ins**. |
| Cloudflare Worker (`infra/`) | `markdown-it@15.0.3` | MIT | Canonical AST/token parser (**97.3 KB raw / 40.7 KB gz**; **3.25 ms** on 24.4 KB prose, **17.6 ms** on 28.5 KB table-heavy doc — **9.4×–11.6× faster** than `remark`/`mdast-util-from-markdown`, with 1:1 token-model parity to Python `markdown-it-py`). |
| Django Backend (`backend/`) | `markdown-it-py==4.3.0`, `mdit-py-plugins==0.7.0`, `markdownify==1.2.4` | MIT | Resilience fallback HTML→Markdown (`markdownify`, explicitly rejecting GPLv3 `html2text`), cross-stack AST conformance parser, and historical migration round-trip verification (`dollarmath` block-only so `$100/$200` currency text never corrupts). |
| iOS / iPadOS (`ReaderPodCore`) | `swiftlang/swift-markdown` (`from: "0.7.3"`) | Apache-2.0 | Native Swift AST parser depending on `swiftlang/swift-cmark` (`>= 0.7.0`, aligning cleanly with `MarkdownUI >= 2.4.0`). Wrapped inside synchronous `Sendable`-returning `MarkdownBlockProjector` — `Document`/`any Markup` never crosses Swift 6 actor boundaries and never runs inside SwiftUI `body`/scroll/TTS hot paths. |

### Retired Hand-Rolled Converters
- **Edge**: Retired `walkDomToBlocks`, `collectInlineText`, `appendTextSegment`, regex image counter (`infra/workers/extract.ts`), and `formatMarkdownToContentBlocks`, `stripInlineMarkdown`, FNV-1a `computeSyncLocator` (`infra/workers/apify.ts`).
- **Django**: Retired hand-rolled line parser `parse_markdown_to_blocks` (`backend/apps/extraction/service.py`) and ad-hoc `_extract_newsletter_blocks` (`backend/apps/extended/service.py`).
- **iOS**: Replaced hand-rolled `FileImportParsers.parseMarkdown` (which dropped lists/links/tables/inline spans and emitted `"quote"` instead of `"blockquote"`) and fixed X Article `MARKDOWN` → `"code"` projection in `LiveWebArticleExtractor.swift`. `LiveWebArticleExtractor`'s offline HTML fallback remains fail-safe only per `ADR-0019` §3.

## 4. Canonical Dialect, Sidecar Schema & Cross-Stack Conformance

- **Content Format**: `content_format: "markdown_v1"`
- **Dialect**: `gfm+math+footnotes+controlled-html` (CommonMark + GFM tables/strikethrough/autolinks + block math `$$...$$` / fenced `math`/`latex`/`tex` + footnotes `[^id]` + safe non-executable HTML handling).
- **Offset Encoding**: Explicitly **`utf16`** (`offset_encoding: "utf16"`) across TypeScript (`String.length`), Swift (`String.utf16.count` / `NSRange` / TextKit 2 `NSTextStorage` / TTS `activeSpokenRange`), and Python (`len(s.encode("utf-16-le")) // 2`).
- **Locator Contract**: `blk_v1_{position:04d}_{sha256(collapsed_whitespace(plain_text || media_ref || block_type))[:8]}` supporting 4+ digit positions (`^blk_v1_[0-9]{4,}_[a-f0-9]{8}$`), unified across all Django apps in `backend/apps/extraction/locators.py` alongside `trn_v1_*`, `epub_v1_*`, and `pdf_v1_*`.
- **Cross-Revision Anchoring**: `validate_utf16_range` + W3C Web Annotation TextQuoteSelector (`quote` + `prefix`/`suffix`) verification in `backend/apps/extraction/markdown_content.py` — fails closed on ambiguity, **never silently re-anchors**.
- **Minimal Sidecar Schema (`.sidecar.json` — ZERO duplicated `plain_text`)**:
  - Top-level: `schema_version: 1`, `content_format: "markdown_v1"`, `dialect`, `offset_encoding: "utf16"`, `content_sha256`, `blocks[]`, `locator_aliases`.
  - Per-block entry: `locator_id`, `position`, `block_type`, `level`, `md_start`, `md_end`, `plain_text_sha256`, `media_ref`, `caption`, `alt`, `media_meta` (for `cover`/`video`/`tweet`/table/code-language metadata), `rich_spans` (`start`, `end`, `kind: bold|italic|code|strike|link`, `href` restricted to `http:`/`https:`/`mailto:`), and `legacy_v1_locator_id` (preserving historical v1 locators 100%).
- **Shared Conformance Suite**: `evals/markdown-v1-conformance.json` (5 deterministic multi-feature cases covering inline spans, CJK + emoji surrogate pairs + combining marks, nested lists + code + GFM tables + math + images, XSS `javascript:` filtering + RTL, and sidecar `cover`/legacy-locator/alias overlays) is enforced in CI across Edge (`markdown-content.test.mjs`), Django (`test_markdown_conformance.py`), and iOS (`MarkdownBlockProjectorTests.swift`).

## 5. Empirical Benchmarks & Real Production R2 Inventory (`2026-12-09`)

### A. Cloudflare Workers Bundle Verification (`npx wrangler deploy --dry-run`)
- **Result**: PASS (`0` bundle errors, **`0` `node:` built-in imports**, strict `workerd` compatibility without `nodejs_compat`).
- **Worker JS (`index.js`)**: `3,188,616 B` (`3,113.88 KiB`) raw / `723,100 B` (`706.15 KiB`) gzip.
- **Total Upload (incl. 2.4 MiB `resvg` WASM)**: `5,534.40 KiB` raw / **`1,642.57 KiB` gzip** (16% of Cloudflare Workers' 10 MiB paid compressed ceiling).

### B. Baseline A (`json_v1`) vs. Target B (`markdown_v1` + Minimal Sidecar)
Measured reproducibly via `node --import ./workers/__tests__/ts-loader.mjs infra/scripts/benchmark-markdown-v1.mjs` (Node 22, 25 iterations/fixture) and a 140-block realistic long-form essay benchmark:

| Workload | Metric | Baseline A (`json_v1`) | Target B (`markdown_v1` body only) | Target B (`markdown_v1` + sidecar) | Observed Delta (Body / Combined) |
|---|---|---:|---:|---:|---|
| **16 L1 Golden HTML Fixtures** (short/mixed 1–4 block fixtures) | Raw bytes | `17,269 B` | `9,994 B` | `21,448 B` | `-42.13%` / `+24.20%` (fixed sidecar header on tiny fixtures) |
| **16 L1 Golden HTML Fixtures** | Gzip bytes | `9,266 B` | `6,647 B` | `12,152 B` (single env) | `-28.26%` / `+31.15%` |
| **16 L1 Golden HTML Fixtures** | Folio AI context tokens (est.) | `2,940` | — | `2,769` | **`-5.82%`** |
| **16 L1 Golden HTML Fixtures** | `markdown-it` parse CPU | — | — | `0.517 ms` avg (`8.27 ms` total) | Sub-millisecond |
| **140-Block Long-Form Essay** (~17 KB prose + headings/quotes/lists/images) | Raw bytes | `63,020 B` | `17,153 B` | `34,580 B` | **`-72.78%` / `-45.13%`** |
| **140-Block Long-Form Essay** | Gzip bytes | `5,189 B` | `1,124 B` | `4,239 B` | **`-78.34%` / `-18.31%`** |
| **140-Block Long-Form Essay** | Folio AI context tokens (est.) | `1,221` | — | `995` | **`-18.51%`** |
| **140-Block Long-Form Essay** | `markdown-it` parse CPU | — | — | `10.178 ms` (~`0.07 ms`/block) | Well inside CF Worker CPU budget |
| **Fidelity & Parity Gate** (16 fixtures) | Editorial images / Locator parity / Zero duplicate prose | `8/8` | — | `8/8` (100%) / 100% / 100% | **0 regressions**; inline links/styles/tables/formulas unlocked |

**Honest Trade-Off Note**: On very short snippets (1–4 blocks), storing a separate `.sidecar.json` adds fixed JSON envelope overhead (+24%–31% bytes), while on realistic long-form articles (40–140+ blocks, matching production R2 `cache/extract/v5/` sizes of 9–27 KB / 24–60 blocks), `markdown_v1` + minimal sidecar saves **45.13% raw / 18.31% gzip storage** and **18.51% Folio context tokens** while unlocking full inline formatting and retiring 3 hand-rolled parsers.

### C. Verified Real Production Cloudflare R2 Inventory (`readerpod-content`)
Enumerated read-only via Cloudflare API on `2026-12-09T16:39:37Z` (complete 2-page scan, `truncated: false`; sole ReaderPod R2 bucket):
- **Total objects**: `1,549` (`128,327,583 B` / `122.38 MiB`)
- **Edge Extraction Cache (`cache/extract/*`)**: **`76` objects** (`1,169,603 B`: `v5=12`, `v4=3`, `v3=3`, `v2=4`, `v1=54`) — Zone A public cache; sample `v5` objects inspected (`24–60` blocks: `cover`, `heading`, `paragraph`, `image`, `code`).
- **Edge Translation Cache (`cache/translations/v1/*`)**: **`616` objects** (`248,091 B`) — preserved via `v2` write + `v1` read-only fallback (zero forced re-translation).
- **Edge Summary Cache (`cache/summaries/v1/*`)**: `39` objects (`61,598 B`).
- **Edge TTS Audio Cache (`cache/tts/v1/*`)**: `434` objects (`114,938,972 B`, untouched).
- **Django `public-catalog/` & `private/` R2 objects**: `0` currently present in `readerpod-content`.
- **Unverified Item (Explicit)**: Live PlanetScale PostgreSQL `CanonicalArticle` / `TranslationArtifact` row counts cannot be queried from this sandbox without production DB credentials; operators MUST run `python manage.py migrate_content_markdown --inventory-only` inside the production Django container before executing `--apply`.

## 6. Storage Layout, Compatibility, Historical Migration & Rollback

### R2 Key Layout (Preserving Automatic Zone C GDPR Erasure)
- **Zone A Article**: `public-catalog/{article_id}/v{cv}.md` + `public-catalog/{article_id}/v{cv}.sidecar.json`
- **Zone C Article**: `private/{owner_user_id}/{article_id}/v{cv}.md` + `private/{owner_user_id}/{article_id}/v{cv}.sidecar.json`
- **Zone A Translation**: `public-translations/{article_id}/v{cv}/{target_lang}/{prompt_version}.md` + `.sidecar.json`
- **Zone C Translation**: `private/{owner_user_id}/translations/{article_id}/v{cv}/{target_lang}/{prompt_version}.md` + `.sidecar.json`
- **Edge Extract Cache**: `cache/extract/v6/{sha256(canonicalUrl)}.json` (single envelope avoiding double R2 I/O)

### Phased Rollout & Instant Rollback
1. **Expand-Contract Schema**: Additive nullable/defaulted columns on `CanonicalArticle` (`content_format`, `r2_markdown_key`, `r2_sidecar_key`, `content_sha256`) and `TranslationArtifact` (`content_format`, `r2_markdown_key`, `r2_sidecar_key`, `translation_sha256`), plus `ContentMigrationLedger` (`library_content_migration_ledger`). Legacy `r2_content_key`, `content_json`, and `r2_translation_key` remain untouched during rollout.
2. **Old/New Client Compatibility**: `GET /v1/library/items/{id}/content` and `POST /v1/extract` continue returning `schema_version: 1` and deterministically projected `blocks[]` alongside additive `content_format`, `markdown_body`, `content_sha256`, and `sidecar`. Unknown future `content_format` values safely fall back to `blocks[]`.
3. **Historical Conversion (`manage.py migrate_content_markdown`)**: Supports `--inventory-only`, `--dry-run`, `--apply`, `--verify`, `--rollback --run-id`, `--article-id` (canary), `--resume-after-id`, `--batch-size`, `--rate-limit-rps`. Enforces `OutboundNetworkGuard` (zero network/AI calls), per-item `markdown-it-py` round-trip locator parity + SHA-256 read-back verification, and fail-closed `ContentMigrationLedger` recording.
4. **Instant Rollback**: Setting `CONTENT_READ_PREFER_MARKDOWN=false` (Django) and/or disabling PostHog `reader_markdown_first_enabled` (iOS) immediately reverts all reads to untouched `json_v1` without re-scraping, re-translating, or reinstalling apps; `--rollback --run-id <id>` atomically resets PG pointers without deleting rollback assets. Legacy `json_v1` retirement happens only in a bounded follow-up after rollout telemetry confirms zero read errors and zero locator parity regressions.

## 7. Explicitly Unverified Items (Require macOS CI / Physical Device / Production Container)
- **iOS Compilation, `swift test --sanitize=thread`, `SwiftLint`, `xcodebuild` & `ReaderPodUITests`**: Executed by GitHub Actions `macos-26` CI runner (not available locally on Linux devbox).
- **Physical Device Instruments / MetricKit Cold-Warm Parse & Scroll Budgets (`#30`)**: Must be verified on physical iPhone/iPad hardware before retiring legacy `json_v1` rollback assets.
- **Production PlanetScale PostgreSQL Row Count & Canary Apply (`#34`)**: Must be executed via CI-deployed container (`manage.py migrate_content_markdown --inventory-only` → `--dry-run` → `--article-id <canary>` → `--apply` → `--verify`) after PR merge and `.github/workflows/deploy-cloudflare.yml` + L3 synthetic canary pass.
