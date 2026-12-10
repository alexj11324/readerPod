# ADR-0033: Markdown-First Authoritative Content Architecture, Conformance Contract & Phased Migration

- **Status**: Accepted & Verified (Technical Gate `#33` + Production Inventory `#34`)
- **Date**: 2026-12-09 (Last Verified: 2026-12-10)
- **Related Issue**: `#33`, `#34`, `#38`
- **Related Spec**: `#28`, `#34`, `#38`, `#19`, `specs/001-article-import-and-library/data-model.md`, `specs/003-cross-language-reading/data-model.md`, `specs/004-native-reader-audio-and-locator/data-model.md`, `specs/005-ai-co-reader/data-model.md`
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
- **Edge**: Retired `walkDomToBlocks`, `collectInlineText`, `appendTextSegment`, regex image counter (`infra/workers/extract.ts`), `formatMarkdownToContentBlocks`, `stripInlineMarkdown`, FNV-1a `computeSyncLocator` (`infra/workers/apify.ts`), and parallel Defuddle/DOM block divergence in `infra/workers/newsletter-parser.ts` (now unified onto `htmlToCanonicalMarkdown(..., { preserveLeadingH1: true })` so Newsletter `markdown_body` and `blocks[]` achieve 100% `<figure>` image & locator round-trip parity).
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
- **Shared Conformance Suite**: `evals/markdown-v1-conformance.json` (**6 deterministic multi-feature cases** covering inline spans, CJK + emoji surrogate pairs + combining marks, nested lists + code + GFM tables + math + images, XSS `javascript:` filtering + RTL, sidecar `cover`/legacy-locator/alias overlays, and `#38` multi-section Newsletter digest with long query links, currency `$1.1B`/`$1.4B`, GFM metrics table, styled lists, and figure image) is enforced in CI across Edge (`markdown-content.test.mjs`), Django (`test_markdown_conformance.py`), and iOS (`MarkdownBlockProjectorTests.swift`).

## 5. Empirical Benchmarks & Real Production Inventory (`2026-12-10`)

### A. Cloudflare Workers Bundle Verification (`npx --yes wrangler deploy --dry-run --containers-rollout=none`)
- **Result**: PASS (`0` bundle errors on `2026-12-10`).
- **Total Upload (full Worker incl. `defuddle/full`, `markdown-it`, `feedsmith`, `postal-mime`, `ai@7.1.4`, `zod`, and 2.4 MiB `resvg` WASM)**: `8,166.29 KiB` raw / **`2,147.98 KiB` gzip** (`21.0%` of Cloudflare Workers' 10 MiB paid compressed ceiling).
- **Runtime Built-Ins**: The Markdown/Feed/Newsletter pipeline (`defuddle/full` + `markdown-it` + `feedsmith` + `postal-mime`) requires **`0` `node:` built-ins** (the only `node:async_hooks` / `node:diagnostics_channel` references in the bundle come from `ai@7.1.4`, supported natively by `workerd`).

### B. Reproducible Baseline A (`json_v1`) vs. Target B (`markdown_v1` + Minimal Sidecar)
Measured reproducibly via `cd infra && node --import ./workers/__tests__/ts-loader.mjs ./scripts/benchmark-markdown-v1.mjs` (Node 24, 25 iterations/fixture) and `swift test --package-path ios/Packages/ReaderPodCore` (`arm64e-apple-macos14.0`):

| Workload | Metric | Baseline A (`json_v1`) | Target B (`markdown_v1` body only) | Target B (`markdown_v1` + sidecar) | Observed Delta & Fidelity |
|---|---|---:|---:|---:|---|
| **19 L1 Golden HTML Fixtures** (incl. `rich-technical-essay.html` & real `sspai-apple-at-work.html`) | Raw bytes | `31,121 B` | `18,777 B` | `36,405 B` | `-39.66%` body / `+16.98%` combined (fixed sidecar header on tiny 1–4 block fixtures) |
| **19 L1 Golden HTML Fixtures** | Gzip bytes | `15,100 B` | `11,492 B` | `18,910 B` (single env) / `19,440 B` (separate) | `-23.89%` body / `+25.23%` single env / `+28.74%` combined |
| **19 L1 Golden HTML Fixtures** | Folio AI context tokens (est.) | `5,163` | — | `4,837` | **`-6.31%`** |
| **19 L1 Golden HTML Fixtures** | `markdown-it` parse CPU | — | — | `0.101 ms` avg (`1.922 ms` total) | Sub-millisecond; `sspai` `7/7` editorial images (`6` body + `1` hero), `rich-technical-essay` `2` safe links (`0` XSS), `9` inline styles, `1` code, `1` table, 3-level nested lists |
| **140-Block Multilingual Long-Form Essay** (rich-formatted: 20 links, 120 styles, 20 images, CJK+emoji) | Raw bytes | `31,587 B` | `16,155 B` | `33,694 B` | **`-48.86%` body** / `+6.67%` combined (per-block locators + UTF-16 `md_start`/`md_end` + media metadata in sidecar) |
| **140-Block Multilingual Long-Form Essay** | Gzip bytes | `2,959 B` | `1,135 B` | `4,260 B` (separate) / `4,406 B` (single env) | **`-61.64%` body** / `+43.97%` combined / `+48.90%` single env (high-entropy per-block locator hashes in sidecar) |
| **140-Block Multilingual Long-Form Essay** | Folio AI context tokens (est.) | `1,100` | — | `1,025` | **`-6.82%`** |
| **140-Block Multilingual Long-Form Essay** | Parse CPU (Edge JS / Swift macOS) | — | — | `1.877 ms` Edge / `23.48 ms` cold, `19.97 ms` warm Swift (`71.63 ms` / `54.05 ms` TSan) | Runs once off SwiftUI/scroll/TTS hot paths |
| **`#38` RSS/Atom/JSON Feed Suite** (5 feeds incl. `sspai-feed.xml` & JSON Feed 1.1) | Fidelity & Parse CPU | `0` links/tables | `100%` Markdown | `0.016–0.041 ms` parse, **`0` outbound fetches** | `100%` locator parity, `0` duplicate prose; preserves links/styles/tables |
| **`#38` Multi-Table Newsletter Digest** (Gmail vs Email Routing `postal-mime`) | Fidelity & Parse CPU | `0` links/styles | `672 B` (`-43.29%` raw / `-16.91%` gz) | `0.089 ms` Edge / `1.55 ms` cold, `0.72 ms` warm Swift | **`100%` Gmail/Forwarding parity**, **`100%` `markdown_body`↔`blocks[]` locator & image parity** (`6` blocks), preheader/tracker/footer stripped, **`0` outbound fetches** |

**Honest Trade-Off Note**: Authoritative Markdown prose itself is **39.7%–48.9% smaller raw** (**16.9%–61.6% smaller gzip**) than `json_v1`, and cuts Folio AI context tokens by **6.3%–6.8%**. Storing an explicit `.sidecar.json` carrying per-block `locator_id`s, UTF-16 `md_start`/`md_end` ranges, block types, and media/embed metadata (while `rich_spans` are derived on parse from `markdown_body` rather than duplicated in sidecars) adds structured metadata overhead (**`+6.7%` to `+17.0%` combined raw**; **`+25.2%` to `+48.9%` combined/single-envelope gzip** due to incompressible SHA-256 locator hashes). This is an intentional, bounded trade-off that unlocks inline typography, GFM tables, formulas, zero-silent-reanchor locator parity, and retirement of 4 hand-rolled converters.

### C. Verified Real Production PlanetScale PostgreSQL + Cloudflare R2 Inventory (`2026-12-10T15:27Z`)
Verified read-only via `GET https://getreaderpod.app/v1/health/deep`, `pscale sql readerpod main --org alexjiang20232024` (default `reader` role), and Cloudflare R2 API (`readerpod-content`, full paginated scan):
- **Production Deep Readiness (`/v1/health/deep`)**: `HTTP 200`, `db_ok: true`, `db_vendor: "postgresql"`, `pending_migrations_count: 0`, `r2_enabled: true`, `storage_backend: "r2"`, `r2_bucket: "readerpod-content"`, `degraded_reasons: []`.
- **Production L3 Live Synthetic Canary (`EDGE_BASE_URL=https://getreaderpod.app bash scripts/synthetic-canary.sh`)**: **5/5 PASS (0 FAIL)** (`open_essay 802ms`, `author_portrait 735ms`, `non_allowlisted_paywall 367ms`, `open_illustrated 456ms`, `live_translation 669ms`).
- **PlanetScale PostgreSQL (`library_canonical_article` = `891` total, exact non-overlapping `GROUP BY` snapshot at `2026-12-10T15:27Z`)**:
  - **`71/71` (`100%`) eligible body-bearing articles are `content_format = 'markdown_v1'`** (`public_full`: 22 web + 6 x_post; `fetch_failed`: 32 web; `paywall_preview`: 4 web; `partial_extraction`: 3 web + 3 podcast + 1 wechat — 100% have `r2_markdown_key`, `r2_sidecar_key`, `content_sha256`; **`unmigrated_articles_with_body = 0`**).
  - Remaining **`820` `json_v1` rows have `content_json IS NULL AND r2_content_key IS NULL`** (`has_v1_body = false`): **`802`** Discover `metadata_only` stubs (`web=675`, `x_post=101`, `podcast=25`, `youtube=1`) + **`18`** `public_full` empty-body RSS metadata rows (`71 + 802 + 18 = 891`).
- **Migration Ledger (`library_content_migration_ledger` = `70` rows)**:
  - `prod-canary-20261209` (`2026-12-09T22:00:58Z`): `1` article `verified`, `locator_parity_ok = true`, `0` failed.
  - `prod-full-20261209` (`2026-12-09T22:01:03Z`–`22:02:02Z`): `29` articles `verified` + `40` `skipped_metadata_only`, **`70/70` `locator_parity_ok = true`, `0` failed**. (Additional `41` `markdown_v1` rows ingested natively after the migration run.)
- **Dependent User Locators Verified Live**:
  - `1` `library_annotation` (`4f94435c-55a9-4c72-b786-b30bdf5b434e` on Paul Graham *"The Need to Read"* `7ff1243b-2f84-41ca-a066-bfbe0dbf9d08`, `start_locator_id = blk_v1_0000_58942969`) + `1` `audio_annotation_note`; `0` `sync_highlight`, `0` `sync_note`, `0` `ai_companion_message`, `0` `audio_segment`, `0` `documents_asset`.
  - Live R2 verification of `public-catalog/7ff1243b-2f84-41ca-a066-bfbe0dbf9d08/v1.md` + `v1.sidecar.json` confirmed **`blk_v1_0000_58942969` (`legacy_v1_locator_id`) is 100% preserved** and sidecar contains zero `plain_text`.
- **Cloudflare R2 (`readerpod-content` = `3,256` objects / `149,892,791 B` / `142.95 MiB`)**:
  - `public-catalog/`: **`60/60` unique articles have BOTH `.md` AND `.sidecar.json`** (`0` missing sidecar, `0` missing `.md`, `0` legacy-only); `24` retain untouched legacy `v1.json` rollback artifacts.
  - `cache/extract/v6/`: `29` objects (`737,296 B`); `cache/translations/v2/`: `118` objects + `v1/`: `717` objects (read-only fallback preserved, zero re-translation); `cache/summaries/v2/`: `1` + `v1/`: `44`; `cache/tts/v1/`: `453` (`119.67 MiB`). `public-translations/`: `0`; `private/`: `0`.
- **Explicit Production Exception Register (Accounted — Zero Silent Skips)**:
  - `translation_article_cache` row `f2224081-32c0-4820-802d-804097dcf139` (`article_id = 7ff1243b-2f84-41ca-a066-bfbe0dbf9d08`, `zh-Hans`, `prompt_version = v1`, created `2026-12-07T13:07:07Z` prior to PR #63 wiring real production R2 S3 credentials on Dec 9): its `r2_translation_key` (`public-translations/7ff1243b-2f84-41ca-a066-bfbe0dbf9d08/v1/zh-Hans/v1.json`) returns HTTP 404 in R2 and `translation_segment` has `0` rows (body was written to ephemeral container `/tmp/readerpod-r2` before R2 was active). Per `#34`'s strict **zero-forced-retranslation** rule, it is NOT auto-retranslated and NOT silently flipped to `markdown_v1`. `migrate_content_markdown` (`--inventory-only`/`--dry-run`/`--apply`) now explicitly surfaces missing-source translations in `exceptions[]` and writes an audited `ContentMigrationLedger` (`SKIPPED_METADATA_ONLY`, `error_code="missing_v1_translation_source"`) row. Owner: Backend/Content Ops; remediation: on-demand user re-translation or operator-approved cleanup under an explicit PlanetScale Change Gate ID.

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

## 7. Verification Scope & Explicit Post-Rollout Boundaries
- **Verified (`2026-12-10`)**:
  - Cross-stack 6-case `evals/markdown-v1-conformance.json` byte-for-byte parity across Cloudflare Workers (`markdown-it`), Django (`markdown-it-py`), and Swift (`ReaderPodCore` / `swift-markdown`, Swift 6 strict concurrency + `--sanitize=thread` on `arm64e-apple-macos14.0`).
  - Edge Worker bundle (`wrangler deploy --dry-run --containers-rollout=none`), `433/433` Worker unit/integration tests, L1 Golden HTML + `#38` RSS/Atom/JSON Feed + `#38` Gmail/Email Routing Newsletter benchmarks, Django migration/rollback/exception-audit tests (`38/38`), and live production PlanetScale Postgres (`71/71` body articles `markdown_v1`, `0` unmigrated body articles) + Cloudflare R2 (`60/60` `public-catalog/` `.md`+`.sidecar.json` pairs, `70/70` ledger parity, live highlight `blk_v1_0000_58942969` intact) + L3 live synthetic canary (`5/5 PASS`).
- **Explicitly Deferred Post-Rollout Boundary (NOT marked PASS — prerequisite ONLY for retiring legacy `json_v1` rollback assets)**:
  - Physical iPhone & iPad hardware Instruments/MetricKit end-to-end 120Hz scroll-hitch, memory, and energy soak (tracked under Gate B `#30`; no physical iPad hardware was attached during this acceptance run). Until `#30` completes, all legacy `v1.json` rollback assets in R2 and `CONTENT_READ_PREFER_MARKDOWN` / `reader_markdown_first_enabled` instant rollback switches remain preserved untouched.
