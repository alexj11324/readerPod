# ReaderPod Specification Roadmap (Issue #1 Breakdown)

This roadmap decomposes [Issue #1](https://github.com/alexj11324/readerPod/issues/1) (ReaderPod’s personal library, article discovery, subscriptions, search, translation, narration, and Folio) and subsequent companion platform expansions into independently verifiable feature specifications (`001`–`007`, historical release workflow `008`, `009` reserved by Issue `#925`, and `010`).

All specs inherit the [ReaderPod Constitution](../.specify/memory/constitution.md) (`v1.3.0`) and [Architecture Governance](../docs/architecture/governance.md). Launch scope covers **native iOS & iPadOS**, the **Cloudflare-first Django/PostgreSQL backend**, and the first-party **ReaderPod Web App (`app.getreaderpod.app`) + Chromium MV3 extension (`010`)**; macOS native client and Safari/Firefox extensions are deferred to separate post-MVP specs.

## Delivery Order & Dependency Graph

```text
Issue #2: Spec Kit Governance & ADR Baseline (Done)
   │
   ├──► 001-article-import-and-library (P0) ──┐
   │                                          ├──► 003-cross-language-reading (P0)
   ├──► 002-discover-and-cold-start (P0) ─────┤         │
   │         (includes discovery research)    │         ▼
   │                                          └──► 004-native-reader-audio-and-locator (P0)
   │                                                    │
   │                                                    ├──► 005-ai-co-reader (P0)
   │                                                    └──► 006-ios-ipados-sync-and-data-portability (P0)
   │                                                               │
   │                                                               ▼
   └──────────────────────────────────────────────► 007-extended-sources-and-epub (P1)
                                                              │
                                                              ▼  (008 = historical release workflow; 009 reserved by Issue #925)
                                                   010-web-app-and-chromium-extension (P1)
```

---

## Feature Specifications

### `001-article-import-and-library` — Content Import, Aggregation & Reading Library
- **Priority**: P0 (Walkthrough spec completed in this repo)
- **Status**: Spec, Plan, Checklist, Tasks, Analysis, and Verification Plan ready (`specs/001-article-import-and-library/`)
- **Dependencies**: ADR 0001 (Cloudflare/Django/PostgreSQL verification)
- **Core User Stories**:
  1. Save any accessible web article, DRM-free PDF (in the iOS Library), X post/thread, WeChat article, YouTube video, or podcast via iOS/iPadOS Share Extension or pasted URL with structured extraction (title, author, source, canonical URL, publish date, clean blocks/transcripts, images) and fallback to original web page on parse failure.
  2. Organize items across user-facing `Feeds` (unified subscription stream, backed by backward-compatible wire state `inbox`), `Queue` (saved reading list, wire state `queue`), `Archive` (wire state `archive`), and `Notebook` (highlights & notes), with Favorites, Tags, format/status filters (Articles, PDFs, Audio/Transcripts), reading progress, full offline availability, and native standalone `Search` across Discover, Feeds, Queue, Archive, PDFs, and Notebook.
  3. Subscribe to compliant RSS feeds and follow authors (with subscription/source management integrated cleanly alongside `Feeds`) with incremental polling, deduplication, unsubscribe, and failure surfacing.
- **Explicit Non-Goals**: Paywall bypassing, shared user credentials, newsletter email forwarding / Gmail OAuth sync (deferred to `007`), desktop browser extensions (deferred to `007`), EPUB import (deferred to `007`). *(Native DRM-free PDF import and reading is supported in the iOS Library.)*
- **Critical Failure Paths**: Paywalled/403/401 URLs (must not bypass or leak to public catalog), broken/timeout URLs, unparseable JS-heavy pages (fallback to source URL), duplicate URLs, malformed RSS feeds, offline save queuing.
- **Measurable Success Criteria**:
  - Real English long-form articles extract into deterministic `locator_id` blocks with preserved headings, links, quotes, and images.
  - Saved articles remain readable with zero network connectivity.
  - Duplicate URL imports are idempotent and preserve existing user state/annotations.
  - Zero private/paywalled content leaks to public catalogs or other users.

---

### `002-discover-and-cold-start` — Global Content Discovery, Cold Start & Explainable Ranking
- **Priority**: P0
- **Status**: Planned
- **Dependencies**: `001-article-import-and-library` (canonical article & extraction pipeline), [information architecture and identity rules](../docs/architecture/readerpod-ia-and-sitemap.md)
- **Core User Stories**:
  1. Document discovery behavior using observed interactions, official product documentation, and release notes. Label any inferences.
  2. Browse Discover sections: Today's Picks, For You, Because You Read X, Recent Trending, New from Followed Authors, and Long-form Classics (horizontal carousels + vertical feed) on iPhone and iPad.
  3. Zero-user cold start ingestion from compliant RSS, independent author/media public feeds, Hacker News API, public editorial picks, and permitted popularity signals — with source directory, incremental crawling, deduplication, language detection, categorization, quality filtering, dead-link checks, and manual curation.
  4. Privacy-respecting platform trending aggregation (unique-user valid read, completion, favorite, highlight, share, valid listen) with time decay, dedup, and bot/anomaly filtering — explicitly displaying external trending or editorial picks when internal signal volume is insufficient (never fabricating ranks).
  5. Explainable lightweight personalization (category/author/interest/semantic recall + rerank) with diversity, freshness, "Not Interested", clear/disable personalization, and anonymous cold-start fallback.
- **Explicit Non-Goals**: Training bespoke deep-learning recommender models at P0; assuming Google Agent Search / Ranking API / Media Recommendations credits cover all SKUs without ADR verification.
- **Critical Failure Paths**: External feed/HN API outage, dead links in catalog, spam/bot event bursts, zero-history anonymous user, external ranking service unavailable (must degrade to rule-based/editorial ranking).
- **Measurable Success Criteria**:
  - Cold-start Discover renders populated, fresh, deduplicated feeds with zero existing users.
  - Every recommendation card carries a truthful reason label (e.g., "Editorial Pick", "External Trending", "Because you read...").
  - "Not Interested" and personalization reset immediately take effect on subsequent feed refreshes.
  - Baseline freshness, diversity, and p95 feed load latency are measured before setting hard SLAs.

---

### `003-cross-language-reading` — Cross-Language Discovery, Full Translation & Bilingual Reading
- **Priority**: P0
- **Status**: Planned
- **Dependencies**: `001-article-import-and-library`, `002-discover-and-cold-start`
- **Core User Stories**:
  1. Auto-detect source language; let users configure preferred reading language and listening language (`en` -> `zh-Hans` first; architecture supports `ja`, `ko`, `es`, `fr`, etc. without hardcoding Chinese).
  2. Display Discover titles and summaries in the user's preferred language with one-tap original reveal, machine-translation disclosure, and original source/language badge.
  3. Toggle seamlessly inside the Reader between **Original**, **Full Translation**, and **Paragraph-by-Paragraph Bilingual** view, preserving headings, links, quotes, images, and terminology (never substituting summaries for full text).
  4. On-demand segmented full-text translation with progressive streaming/display, progress indicator, retry, version tracking, terminology consistency, and permission-scoped caching/invalidation.
  5. Maintain exact reading position across language/layout switches via shared canonical `locator_id`.
- **Explicit Non-Goals**: Default pre-translating the entire web; publicly redistributing unauthorized full translations of copyrighted/paywalled works.
- **Critical Failure Paths**: Translation provider timeout/rate-limit/quota exhaustion, partial segment failure (must allow retry of failed segments without losing completed segments), malformed/untranslated output, private article cache isolation breach.
- **Measurable Success Criteria**:
  - Switching Original <-> Full Translation <-> Bilingual restores the exact `locator_id` paragraph.
  - First-segment translation latency and per-article translation cost are measured on real English long-form articles.
  - Repeated reads of the same `(article_version, lang)` hit permission-scoped cache without redundant API billing.

---

### `004-native-reader-audio-and-locator` — Native Long-Form Reader, Original/Translated TTS & Audio Locator
- **Priority**: P0
- **Status**: Planned
- **Dependencies**: `001-article-import-and-library`, `003-cross-language-reading`
- **Core User Stories**:
  1. Native SwiftUI long-form reader on iPhone and iPad: typography (font, size, line spacing), themes, Dark Mode, Dynamic Type, VoiceOver, Reduce Motion, reading progress, text selection, highlights, notes, bookmarks, and offline cache.
  2. Independent **Original TTS** and **Translated TTS** toggle (e.g., listen to an English article directly in Mandarin Chinese) with language detection, voice selection, playback speed, playback queue, resume from last position, background playback, iOS/iPadOS system media controls (`MPNowPlayingInfoCenter`), and synchronized text-audio `locator_id` highlighting.
  3. On-demand segmented audio synthesis, streaming/chunked playback, authorized R2 caching, user cancellation & retry, and per-article cost/quota telemetry (STT/TTS/translation evaluated independently; never assume Google GenAI App Builder credits apply).
- **Explicit Non-Goals**: EPUB dynamic pagination or page-curl animation (deferred to `007`); AI dual-host podcast generation (deferred to `007`).
- **Critical Failure Paths**: TTS synthesis mid-article failure, network drop during audio playback (offline reading remains uninterrupted), audio route interruption (calls/Bluetooth), quota exceeded, locator drift between text and audio.
- **Measurable Success Criteria**:
  - Real iOS and iPadOS runs demonstrate smooth continuous scroll, Dynamic Type/VoiceOver compliance, and accurate `locator_id` sync between reading and TTS playback.
  - First-audio-segment latency, per-article TTS cost, and memory footprint are benchmarked on real English long-form articles.

---

### `005-ai-co-reader` — Folio (Grounded AI Reading Companion & Verifiable Citations)
- **Priority**: P0
- **Status**: Planned
- **Dependencies**: `001-article-import-and-library`, `003-cross-language-reading`, `004-native-reader-audio-and-locator`
- **Core User Stories**:
  1. Ask questions about selected text or the current article, request terminology explanations, or explore background context directly inside the reader.
  2. Receive answers with verifiable inline citations bound to exact `locator_id` blocks; tapping a citation jumps to and highlights the exact passage in the reader.
  3. Clearly distinguish in-article grounded claims from optional external retrieval; strictly prohibit fabricated citations or ungrounded attributions.
- **Explicit Non-Goals**: Replacing full-text reading/translation with summaries; autonomous web-browsing agent workflows unrelated to reading comprehension.
- **Critical Failure Paths**: LLM timeout/refusal, hallucinated/unmatched `locator_id` citation (must be stripped or flagged before rendering), offline state (gracefully disable Folio while keeping reading/notes fully usable), quota exhaustion.
- **Measurable Success Criteria**:
  - 100% of rendered in-article citations resolve to valid `locator_id` blocks in the current article.
  - Every external-knowledge claim is visually distinguished from in-article citations.

---

### `006-ios-ipados-sync-and-data-portability` — iPhone/iPad Sync, History, Search & Data Portability
- **Priority**: P0
- **Status**: Planned
- **Dependencies**: `001-article-import-and-library`, `004-native-reader-audio-and-locator`
- **Core User Stories**:
  1. Synchronize library state (backward-compatible `inbox`/`queue`/`archive` wire states — with `inbox` backing user-facing `Feeds` alongside `Queue` and `Archive` — plus favorites/tags), highlights, notes, reading progress (`locator_id`), listening progress, and history reliably between iPhone and iPad.
  2. Search across titles, authors, full saved text, highlights, and notes with consistent results across devices.
  3. Export personal data (library metadata, highlights, notes, history) in a documented open format (JSON/Markdown) and permanently delete user account and all Zone B/Zone C private artifacts.
- **Explicit Non-Goals**: Multi-user collaborative editing; macOS sync validation (deferred to post-MVP macOS spec).
- **Critical Failure Paths**: Concurrent offline edits on iPhone and iPad (deterministic conflict resolution preserving user notes/highlights), partial sync interruption, incomplete deletion leaving orphaned R2 objects.
- **Measurable Success Criteria**:
  - Real iPhone + iPad end-to-end sync converges reading/listening `locator_id`, highlights, and library state after offline edits without data loss.
  - Data export produces complete, valid archives; account deletion purges PostgreSQL rows and private R2 prefixes verifiably.

---

### `007-extended-sources-and-epub` — Extended Ingestion Sources, Podcasts, Exports & EPUB
- **Priority**: P1 (Post-MVP Expansion)
- **Status**: Planned
- **Dependencies**: P0 specs (`001`–`006`) accepted
- **Core User Stories**:
  1. Newsletter ingestion (dedicated forwarding address + optional Gmail OAuth sync), desktop browser import extensions (Safari/Firefox deferred; Chromium MV3 + pure OAuth 2.0 PKCE + open-web highlighting delivered in [`010-web-app-and-chromium-extension`](010-web-app-and-chromium-extension/spec.md)), and extended server-side/cloud PDF workflows (building on native DRM-free PDF import/reading already supported in the iOS Library) — each individually verified for permissions, API terms, and failure fallback.
  2. Native podcast playback synchronized with available transcripts; evaluate optional AI dual-host podcast generation as a separate feature distinct from faithful full-text TTS.
  3. Export highlights/notes to Notion, Obsidian, Readwise, quote sharing, and Send-to-Kindle prioritized by real user demand.
  4. EPUB and advanced e-book reading (TOC, dynamic pagination, CFI/locator) referencing Foliate.js / Readium / Anx Reader / Readest strictly within compatible license boundaries.
- **Explicit Non-Goals**: Blocking P0 article-first launch; copying license-incompatible code from reference e-book readers; page-curl animations on future macOS.
- **Critical Failure Paths**: Gmail OAuth revocation, third-party API terms/rate-limit changes, encrypted/DRM EPUBs or malformed PDFs.
- **Measurable Success Criteria**:
  - Each extended source ships with its own license/ToS verification record and fallback path before enabling.

---

### `009-mcp-oauth-and-pat-retirement` — OAuth 2.1–Only MCP Server & Personal API Token / CLI Retirement
- **Priority**: P0 (Security, Auth Architecture & Contract Hardening)
- **Status**: Phase 1 Design Ready (`specs/009-mcp-oauth-and-pat-retirement/`, [ADR-0925](../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md), Issue `#925`)
- **Dependencies**: [ADR 0003](../docs/adr/0003-ios-local-storage-auth-and-observability.md), [ADR-0307](../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md), separate owner-approved Clerk Production Change ID (`ins_3NUJH1sR5gQUqisOOfy2nduLlPG`)
- **Core User Stories**:
  1. Completely retire Personal API Tokens (`rp_live_*` / `rp_pat_*`), `/v1/integrations/tokens*`, and CLI cURL access (`GET /v1/library`, `ReaderPodLinks.libraryCommand`, `ProfileAPIAndCLISettingsView.swift`), failing closed with zero active PAT auth paths and zero R2 token lookups while preserving shipped iOS 1.0.0 in-app account deletion compatibility.
  2. Serve `https://getreaderpod.app/v1/mcp` over **OAuth 2.1 ONLY** backed by Clerk Production (`https://clerk.getreaderpod.app`), implementing RFC 9728 Protected Resource Metadata (`/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp`), `WWW-Authenticate: Bearer resource_metadata="..."` challenges on `401`, strict RS256 `iss` + `aud` validation, audience isolation, and ADR-0307 existing-owner admission while keeping all 7 MCP tools and 3 MCP resources intact.
  3. Replace iOS `Settings → Connections → API Access` with a minimal, zero-token `Connect AI Agents (MCP)` screen providing the endpoint URL and OAuth-only setup instructions for Claude Code, Cursor, and Antigravity across all 7 required locales.
- **Explicit Non-Goals**: Mutating live Clerk/Cloudflare/PlanetScale settings without a separate approved Change ID; building a custom OAuth server; auto-provisioning user accounts via MCP; altering non-PAT third-party integrations (Gmail, Readwise).
- **Critical Failure Paths**: Missing/invalid `CLERK_ISSUER` (fail closed `503`), missing/mismatched `aud` or `iss`, expired/unsigned JWTs, retired `rp_live_*`/`rp_pat_*` replay (including with `X-Worker-Secret`), unprovisioned/erased owners, MCP-audience token replay on non-MCP `/v1/*` routes, shipped iOS 1.0.0 account deletion hitting `GET /v1/integrations/tokens`.
- **Measurable Success Criteria**:
  - Zero active PAT code paths or R2 token lookups across Edge, Django, and iOS; all static tokens fail closed (`401`).
  - All 7 MCP tools and 3 resources pass hermetic OAuth 2.1 tests and (post–Change ID) live synthetic OAuth 2.1 PKCE verification.
  - `Connect AI Agents (MCP)` passes iOS unit/TSan/localization/architecture guards and independent Simulator visual & accessibility review.

---

### `010-perf-engineering-and-root-cause-arch` — Root-Cause Performance Architecture & 6-Pillar Mechanical Governance
- **Priority**: P0 (Production Scalability, Database Efficiency & Mechanical CI Performance Governance)
- **Status**: Phase 0 SDD Design & ADR Ready; Wave 1–2 Tactical Mitigations & Pillar 1/2/4/5 CI Gates In Flight (`specs/010-perf-engineering-and-root-cause-arch/`, [ADR-0930](../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md), Issue `#930`)
- **Dependencies**: [ADR 0004](../docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR-0033](../docs/adr/ADR-0033-markdown-first-content-architecture.md), [ADR-0291](../docs/adr/ADR-0291-durable-unbounded-discover-intake.md), [ADR-0301](../docs/adr/ADR-0301-runtime-policy-and-durable-action-audit.md), [ADR-0307](../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0925](../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md); separate owner-approved Postgres Change IDs (`CHG-2026-12-22-PG-PERF-INDEXES-01`, `CHG-2026-12-22-PG-SEARCH-FTS-01`)
- **Core Workstreams**:
  1. **Waves 1–2 (In-Flight Tactical Hot-Path Fixes & Mechanical CI Gates)**: Checkpoint-resumable Discover cron intake (`563+` -> `1,000+` sources), memoized `EditionIndex`, Edge admission cache + container pool fan-out + non-Pro RevenueCat DO caching + R2-before-quota ordering, Django discovery/storage/sync/extended SQL & transaction decoupling, and CI gates (`scripts/perf-architecture-guard.py` + monotonic ratchet baseline, 10× scale tests, real Postgres 16 `EXPLAIN`, `Server-Timing` / `perf_slo_breach` telemetry).
  2. **Wave 3 (Production Postgres 16 Lock-Safe Concurrent Indexes & Full-Text Search)**: Owner-approved `CREATE INDEX CONCURRENTLY` (`atomic = False`) composite indexes across `library_item`, `discovery_catalog_item`, `discovery_engagement_dedup`, `sync_highlight`, `sync_note`, `sync_reading_history_event`, `ingestion_feed_subscription`, and `extraction_import_job` (`CHG-2026-12-22-PG-PERF-INDEXES-01`), plus Postgres `pg_trgm` + `tsvector` GIN full-text search replacing sequential R2 downloads in `search_user_library` (`CHG-2026-12-22-PG-SEARCH-FTS-01`).
  3. **Wave 4 (5 Root-Cause Architectural Replacements & Paved Road Primitives)**: Edge Revocation Fence in `UserQuotaLedgerDO`, event-driven RevenueCat state machine + mandatory `withCacheThenQuota()`, protocol-level R2 `ChecksumSHA256` + expand/contract retirement of `CanonicalArticle.content_json`, transactional `StoragePurgeOutbox` + 3-phase document / async ZIP export / STT pipeline, and write-time materialized `owner_paywall_excluded` + `registrable_domain` burning `perf-guard-baseline.json` debt down to `0`.
- **Explicit Non-Goals**: Weakening Zone A/B/C tenant isolation or ADR-0301 owner-only paywall approval; executing production Postgres migrations without explicit owner approval, named Change ID, and rollback SQL; introducing AWS services; breaking `/v1/*` OpenAPI or iOS DTO contracts.
- **Critical Failure Paths**: Erasure fence write failure (must fail closed), DO/RevenueCat outage during cold miss (`503 MEMBERSHIP_UNAVAILABLE`), partial `CONCURRENTLY` index creation (`indisvalid=false` auto-cleanup), outbox purge failure (durable retry without marking `ErasureAuditReceipt.r2_verified_empty=true`), Zone C cross-tenant search leakage, policy revision race during catalog ingest.
- **Measurable Success Criteria**:
  - `scripts/perf-architecture-guard.py --check` blocks 100% of new perf regressions today and burns `docs/governance/perf-guard-baseline.json` to `0` upon Wave 4 completion.
  - All 10× scale-shape tests (1,000-source cron, 5,000-item Discover feed, 100 sync mutations, 200 bulk ops, 500-article search) and real Postgres 16 `EXPLAIN (ANALYZE, BUFFERS)` index-scan gates pass in CI.
  - Hot-path SLO budgets hold end-to-end (`< 10 ms` DB transactions with `0` external I/O, `0` Django hops on pure-Edge routes, `0` RevenueCat/quota charges on 100% R2 cache hits).

---

### `010-web-app-and-chromium-extension` — First-Party Web App, Chromium MV3 Extension, Pure OAuth 2.0 PKCE & Open-Web/In-Article Highlighting
*(Note: Coexists with `010-perf-engineering-and-root-cause-arch` under distinct directory slug `specs/010-web-app-and-chromium-extension/` referenced by Issue `#961`.)*

- **Priority**: P1 (First-Party Web Companion & Chromium Extension)
- **Status**: Spec, Plan, ADR (`ADR-0966`), Data Model, OpenAPI 3.1 Contract, Tasks, Backend/Edge, Web App, and Chromium MV3 Extension implemented (`specs/010-web-app-and-chromium-extension/`, [ADR-0966](../docs/adr/ADR-0966-web-app-chromium-extension-oauth-and-highlights.md), Issues `#961`, `#966`)
- **Dependencies**: Constitution `v1.3.0`, `001-article-import-and-library`, `004-native-reader-audio-and-locator`, `006-ios-ipados-sync-and-data-portability`, `007-extended-sources-and-epub`, `ADR-0019`, `ADR-0033`, `ADR-0047`, `ADR-0301`, `ADR-0307`
- **Core User Stories**:
  1. **Pure Web OAuth 2.0 + PKCE (`S256`), Issue `#961` Account Setup & Strict 3-Environment Isolation**: Browser-neutral Chromium extension (`Chrome`, `Brave`, `Edge`, `Arc`; `"ReaderPod Browser Extension"`) authenticates exclusively through `@clerk/react@6.22.4` + `ProductAccountGate` on the matching Web App environment (Production `app.getreaderpod.app` <-> `getreaderpod.app/v1`; Staging `readerpod-web-staging.orvilo-preview.workers.dev` <-> `readerpod-staging.orvilo-preview.workers.dev/v1`; zero `*.workers.dev` wildcards, zero cross-environment bindings, **zero** manual token paste fallback) -> `externally_connectable` `/oauth/callback` -> atomic PKCE exchange (`POST /v1/extended/extensions/oauth/token`) -> `TRUSTED_CONTEXTS`-locked `chrome.storage.local`.
  2. **Chromium MV3 One-Click Auto-Save, `PATCH /items/{id}` & Explicit `authorized_dom` Capture**: Opening the ReaderPod-styled toolbar popup auto-saves the active URL (`url_only` -> Edge Defuddle `markdown_v1` Zone A) with idempotency, inline tags/note/archive replacement via `PATCH /v1/extended/extensions/items/{item_id}`, and explicit user-triggered "Save current page content" (`authorized_dom` -> Shadow DOM flatten, lazy-image promotion, DOMPurify Apache-2.0, ≤ 2 MB UTF-8 -> Edge Defuddle -> Zone C private bypassing Zone A cache). Fixes `saved_via="browser_extension"` across Django and iOS `ReaderPodCore`.
  3. **Direct Open-Web Highlighting (Non-Intrusive Trigger + 4-Color `ADR-0047` `CSS.highlights` + Bidirectional Sync)**: Non-intrusive open-web highlighting via Right-Click (`Highlight to ReaderPod` / `Highlight with note`), `Alt+Shift+H`, or opt-in per-tab Highlighter Mode (never hijacking normal text selection). Renders with zero-DOM-mutation `CSS.highlights` in ReaderPod's 4 colors (`yellow`, `blue`, `green`, `pink`) + dotted underline when a note is attached, W3C `TextQuoteSelector` fuzzy anchoring, Shadow DOM color/note/delete popover, and opt-in `optional_host_permissions` revisit restoration synced bidirectionally with Web Reader and iOS/iPadOS.
  4. **First-Party ReaderPod Web App (Original ReaderPod Design System)**: Built from ReaderPod's own iOS/Figma design tokens (`DesignTokens.swift`, `#F3F3F5`/`#0B0B0D` grouped canvas, `#FFFFFF`/`#1C1C1E` `rounded-2xl` surfaces, `#0052AD`/`#6BB8FF` accents) synthesized with diverse non-Matter web patterns (sticky 56px top navigation bar for `Discover`/`Feeds`/`Queue`/`Search`, Search Library Directory for Collections/Sources/Formats/Tags, Queue with `Unread | Read` + browser-neutral `"Save from your browser"` tip, sticky top reader bar + `max-w-[740px]` editorial `markdown_v1` paper card, multi-color `ADR-0047` selection pill, and docked/responsive `Notebook` panel with Article Note first), hosted on Cloudflare Workers Static Assets proxying `/v1/*` via Service Binding with strict `/oauth/*` security headers.
  5. **Unified Highlight Persistence & Sync**: Extends canonical `audio.Highlight` (`library_annotation`) with `ADR-0047` + W3C `TextQuoteSelector` fields (`prefix_context`, `suffix_context`, `track`, `presentation_style`, `source_context`, `web_selector_json`), emits `SyncChangeLog` entries, adds `"web"` to `SyncCursor.Platform`, and adds `GET /v1/library/tags`.
- **Explicit Non-Goals**: Single-app trade-dress copying; Chrome-only user copy; manual API token paste UI; `*.workers.dev` wildcards or cross-environment OAuth/CORS bindings; Safari and Firefox extension builds (deferred); mandatory `<all_urls>`, `cookies`, `tabs`, `webNavigation`, or `sidePanel` permissions; paywall bypass; AWS services; GPL/AGPL/LGPL/SSPL dependencies.
- **Critical Failure Paths**: OAuth state/PKCE/origin mismatch, cross-environment callback, or code replay (`400 invalid_grant`), revoked/expired extension token (`401` immediate wipe + stop retries), `authorized_dom` missing HTML (`400`) or > 2 MB (`413`), upstream container timeout (`504 upstream_timeout`), restricted browser URLs (`chrome://`, Web Store, PDF viewer), CORS disallowed origin rejection, missing `/v1/library/tags` (`404` graceful fallback), unresolved open-web quote anchoring (fail-closed preservation in Notebook with `"Open Web"` pill; never expands to full paragraph).
- **Measurable Success Criteria**:
  - 100% OAuth PKCE code-exchange, strict Staging vs Production redirect/CORS isolation, `PATCH /items/{id}`, scope-enforcement, Zone C isolation, and unified highlight sync pytest/Worker tests pass.
  - Chromium MV3 static guard validates BOTH prod (`.output/chrome-mv3/`) and staging (`.output/chrome-mv3-staging/`) manifests for MV3, exact isolated origins, zero wildcards, zero `eval`/RHC, zero manual token paste references, zero Chrome-only user copy, gzipped bundle < 200 KB, and zero copyleft SPDX licenses across `web/` and `extensions/readerpod-chromium/`.
  - Real Chromium Playwright E2E verifies OAuth callback handoff, popup auto-save + `PATCH /items/{id}` + `authorized_dom`, `CSS.highlights` open-web highlighting + revisit restoration, and Web App Desktop (`1440×900` Light/Dark) + Narrow (`430×900` Light) reading + highlighting + Notebook panel.

---

### `011-cloud-scheduled-feeds-sync` — Server-Scheduled Cloud Feed Polling & Pure Cloud-Sync iOS Feeds
- **Priority**: P0 (Feeds Reliability, Zero Client Upstream Scraping & ~90% `RssHubContainer` Cost Reduction)
- **Status**: Phase 0 SDD Design & ADR Ready (`specs/011-cloud-scheduled-feeds-sync/`, [ADR-0957](../docs/adr/ADR-0957-server-scheduled-cloud-feed-polling-and-sync.md), Issue `#957`)
- **Dependencies**: [ADR 0004](../docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR-0014](../docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), [ADR-0033](../docs/adr/ADR-0033-markdown-first-content-architecture.md), [ADR-0038](../docs/adr/ADR-0038-feed-and-newsletter-ingestion-standardization.md), [ADR-0049](../docs/adr/ADR-0049-feed-reader-reliability-image-pipeline-and-observability.md), [ADR-0296](../docs/adr/ADR-0296-single-scheduled-discover-trigger.md), [ADR-0307](../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md), [ADR-0930](../docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md); separate owner-approved Postgres Change ID placeholder (`CHG-2026-XX-XX-PG-FEED-SCHEDULER-01`)
- **Core User Stories**:
  1. Poll all subscribed RSS/Atom/JSON and `rsshub://` feeds exclusively via ReaderPod's cloud scheduler (existing single `*/15 * * * *` Cron → `RSS_QUEUE` → `RssIngestionWorkflow` → Django `/v1/internal/feeds/{feed_id}/poll`) with global per-canonical-URL deduplication, direct official RSS preference over RSSHub, shared tiered cadences (Pro/Trial: 1h direct / 2h RSSHub; Free-only: 6h direct / 12h RSSHub), single warm-window `RssHubContainer` batching (`keepWarm: true` + `stopRssHubContainer()` in `finally`), `SyncChangeLog` delta emission, and zero background AI/translation/TTS.
  2. Eliminate routine client-triggered upstream scraping (`ReaderPodAppStore.refreshAllRSSFeeds()`) behind ADR-0564 feature flag `feeds_cloud_sync_only` so pull-to-refresh in `InboxListView`, `SubscriptionsView`, and followed `FeedDetailView` runs pure cloud sync (`< 150 ms` p95, `0` upstream fetches, `0` container wakeups, `0` duplicate items) and displays honest server `"Last synced"` / per-source health metadata while keeping `EdgeCanonicalFeedClient` strictly for Add Source preview & initial subscribe discovery.
  3. Preserve immediate entries on cold first-time subscribe (one bounded initial server fetch), zero-fetch Postgres backfill on warm subscribe, backward compatibility for older TestFlight builds, and an optional Phase 4 Pro single-source manual refresh gated by a server-enforced 15-minute per-source cooldown in `UserQuotaLedgerDO`.
- **Explicit Non-Goals**: Running background AI summaries, translation, Folio, embeddings, TTS, or STT during feed polling (ADR-0014); adding a second Cron trigger (ADR-0296); modifying Gmail OAuth or forwarding email ingestion; mutating production Postgres schema or live flags without an approved Change ID (`AGENTS.md §3 & §7 D7`).
- **Critical Failure Paths**: Partial `RssHubContainer` route failures mid-batch (must still run `stopRssHubContainer()` in `finally`), upstream 429/5xx/SSRF/malformed XML (exponential backoff up to 24h without crashing iOS pull-to-refresh), offline pull-to-refresh (must never mutate local error counters), account sign-out/switch mid-sync (fail closed), cross-tenant warm backfill isolation (Zone A public only), and DO unavailability on Phase 4 manual refresh cooldown (fail closed `503`).
- **Measurable Success Criteria**:
  - `RssHubContainer` batching cuts monthly container compute by `>= 90%` (`<= 450` min/mo across 150 unique RSSHub routes regardless of subscriber count) with `0` container wakeups on direct RSS or routine iOS pull-to-refresh.
  - With `feeds_cloud_sync_only == true`, iOS pull-to-refresh across Feeds, Following, and followed Feed Detail makes `0` calls to `POST /v1/feeds/fetch`, completes in `< 150 ms` p95, and guarantees `0` duplicate feed items.
  - All governance, contract, perf-architecture-guard, backend ingestion/sync, Edge/Workflow Vitest, iOS TSan, and independent Simulator visual/accessibility checks pass cleanly.

### `012-curated-reading-lists` — Public editorial reading lists

- **Scope:** Public marketing SEO/GEO only, Issue [#1092](https://github.com/alexj11324/readerPod/issues/1092).
- **Specification:** [Spec](012-curated-reading-lists/spec.md), [plan](012-curated-reading-lists/plan.md), [contract](012-curated-reading-lists/contracts/public-directory.md), [tasks](012-curated-reading-lists/tasks.md), [verification](012-curated-reading-lists/verification-plan.md).
- **Acceptance:** Three verified public reading paths (Hacker News, Paul Graham and Substack), registry-derived hub and machine indexes. No third-party article copies, user data, product catalog, paywall workaround, dynamic requests, or autonomous publishing. Future additions follow the same finite reviewed data workflow and protected release gates.
