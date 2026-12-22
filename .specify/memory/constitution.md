# ReaderPod Constitution

## Core Principles

### I. Personal Knowledge Library Positioning, Primary Navigation IA & Native Apple Experience
ReaderPod MUST be presented as a **personal reading and knowledge library** centered on native **iPhone and iPad** apps, complemented by the first-party **ReaderPod Web App** (`app.getreaderpod.app`) and **Chromium browser extension** companion. Article discovery, reading, highlighting, and a searchable personal collection are its core functions.
- **Two-Layer Product Positioning (2026-12-17 Decision; expanded 2026-12-22 for Web & Chromium Companion)**:
  - **Layer 1 — Product Category (Personal Reading & Knowledge Library)**:
    1. **Discover** — Curated global long-form recommendations and editorial discovery.
    2. **Feeds** — Unified subscription stream for RSS feeds, newsletters, and followed writers (with subscription/source management integrated cleanly alongside the stream).
    3. **Queue & Personal Library** — Durable personal reading & knowledge library anchored by **`Queue`** (where users collect articles, PDFs, X posts/threads, WeChat, YouTube, and podcasts from any app including iOS Share Sheet, URL import, the first-party Web App, and the Chromium extension) together with `Notebook` (highlights & notes) and `Archive` for offline reading, annotation, and long-term retention.
  - **Layer 2 — Built-in In-Reader Superpowers (Inside Content Detail, NOT the Top-Level Category)**:
    - Cross-language reading (`en` -> `zh-Hans` launch pair, language-agnostic architecture: Original / Full Translation / Paragraph-by-Paragraph Bilingual), Original & Translated AI TTS audio, and **Folio** (ReaderPod's grounded AI reading companion — always named `Folio`, never legacy `Co-Reader`).
- **Language Architecture**: English -> Simplified Chinese (`en` -> `zh-Hans`) is the primary launch language pair, but all schemas, prompts, locators, and APIs MUST be language-agnostic and MUST NOT hardcode Chinese-only assumptions.
- **PDF & EPUB Scope**: Native DRM-free PDF import and reading (Reflowed mode + Original `PDFKit` layout with bounded on-device Vision OCR) is supported in the iOS Library / Queue. EPUB and advanced e-book features (pagination, CFI, page-curl) remain P1 supplementary capabilities (`007`) and MUST NOT block or distort the article-first P0 MVP. Articles MUST default to continuous vertical scrolling; future macOS MUST NOT implement skeuomorphic page-curl.
- **Discover Layout Baseline (2026-12-07 Decision)**: Discover MUST adopt the **Section-based Editorial Layout** with a vertical sequence of horizontally scrolling sections. Competitive research MUST distinguish promotional imagery, observed live versions, official disclosures, and inferences.
- **Discover Sections & Visual Restraint**: Discover MUST use outer vertical scrolling with per-section horizontal carousels (`Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics`) backed by real recommendation reasons, natural snapping, and partial next-item peek. Cards MUST use real artwork, source/author, title, summary, and minimal legibility scrims — decorative gradients, heavy shadows, meaningless badges, fabricated popularity, and fake AI scores are prohibited.
- **Strict 4-Entrypoint Primary Navigation (`Discover · Feeds · Queue · Search`)**: User-facing primary navigation MUST remain strictly four entrypoints — **`Discover`**, **`Feeds`**, **`Queue`**, and **`Search`** (ONLY Tab 2 changed from `Inbox` -> `Feeds`; Tab 3 MUST remain **`Queue`**; `Search` preserves the native standalone search role). Adding extra primary tabs is prohibited.
  - **`Discover`**: Section-based editorial discovery (unchanged layout architecture).
  - **`Feeds`**: Clean vertical stream of subscribed RSS feeds, newsletters, and followed writers, with integrated subscription/source management entrypoints; MUST NOT duplicate Discover's horizontal carousel architecture.
  - **`Queue`**: Clean vertical personal reading list for saved articles, PDFs, X posts/threads, WeChat, YouTube, and podcasts (with format/status filters, reorder, pinning, and triage to `Archive`); MUST NOT duplicate Discover's horizontal carousel architecture.
  - **`Search`**: Native standalone search across Discover, Feeds, Queue, Archive, PDFs, and Notebook (highlights & notes).
  - `Notebook` (highlights & notes), `Archive`, stats, and settings live in secondary entrypoints (and iPad sidebar); translation, audio, **Folio**, and annotations live inside content detail.
  - **Contract & Schema Backward Compatibility (D6)**: Renaming user-facing Tab 2 from `Inbox` to `Feeds` MUST NOT break existing client–server contracts or relational schemas — backend/wire API state enum values (`inbox`, `queue`, `archive`) and existing `/v1/*` JSON schemas remain backward-compatible (`inbox` backs `Feeds`; `queue` and `archive` remain aligned with `Queue` and `Archive`) unless changed via a separate versioned contract and ADR.
- **Native Apple Craft (SwiftUI-First)**: SwiftUI is the default UI framework (`NavigationStack`, `ScrollView`, `LazyVStack`, `LazyHStack`, `scrollTargetBehavior`, `containerRelativeFrame`, native `TabView`, restrained iOS 26+ Liquid Glass). Use UIKit (`UICollectionViewCompositionalLayout`), WebKit, or TextKit selectively only where native fidelity requires it. Full-app WebView shells and hand-drawn fake system controls are prohibited. System fonts (`SF Pro`, `PingFang`, `New York`) MUST use system APIs; large optional reading fonts MUST be downloaded on demand rather than bundled wholesale.

### II. Focused Platform Scope & Consistent Business Semantics
ReaderPod delivers one shared native **iOS and iPadOS** Swift project alongside a first-party **ReaderPod Web App** (`app.getreaderpod.app`) and a **Chromium MV3 extension** (`Chrome`, `Brave`, `Edge`, `Arc`). All first-party clients MUST share canonical domain semantics, `markdown_v1` + `locator_id` / UTF-16 anchor contracts, wire library states (`inbox`, `queue`, `archive`), and strict Zone A/B/C tenant isolation.
- **iPhone & iPad Fidelity**: Native iOS and iPadOS MUST share canonical domain models, locator semantics, library state transitions, and sync logic while providing dedicated iPhone (native navigation, tabs, Share Extension, Spotlight/system search) and iPad (responsive split/multi-column layout, sidebar, AI side panel, Split View, keyboard shortcuts) experiences rather than stretched phone layouts.
- **First-Party Web App & Chromium Extension Companion (`010`, 2026-12-22 Amendment)**:
  - **ReaderPod Web App (`web/`, `app.getreaderpod.app`)**: Hosted on Cloudflare Workers Static Assets proxying `/v1/*` via Service Binding to `readerpod-edge-gateway` (with isolated Staging Worker `readerpod-web-staging.orvilo-preview.workers.dev` -> `readerpod-staging`, zero wildcards); provides original ReaderPod-styled library browsing (`Discover`, `Feeds`, `Queue`, `Search` + Search Library Directory for `Favorites`, `Highlights`, `Archive`, `Tags`), distraction-free editorial `markdown_v1` reading, direct `ADR-0047` in-article highlighting, a docked/responsive `Notebook` panel, `@clerk/react` Core 3 + `ProductAccountGate` admission, and pure Web OAuth 2.0 + PKCE (`S256`) browser extension authorization.
  - **Chromium MV3 Extension (`extensions/readerpod-chromium/`)**: Supports one-click URL save (`url_only` -> Edge Defuddle Zone A), explicit user-triggered `authorized_dom` active-tab capture (Zone C private, never bypassing paywalls), and non-intrusive open-web direct highlighting rendered via zero-DOM-mutation `CSS.highlights` + W3C `TextQuoteSelector` fuzzy anchoring synced bidirectionally with the Web Reader and iOS/iPadOS. Authenticates **strictly via pure Web OAuth 2.0 + PKCE (`S256`)** with zero manual API token paste fallback in UI.
- **Explicit Non-Goals**: macOS native client is deferred to a post-MVP spec; Safari and Firefox browser extension targets are explicitly deferred from `010`; Android, Windows, and Linux native clients are out of scope.
- **No Cross-Platform Mobile Frameworks**: Introducing Flutter, React Native, or Kotlin Multiplatform, shipping full-app WebView shells on iOS/iPadOS, or building speculative abstraction layers for unplanned platforms is prohibited.

### III. Stable Content Locator, Cross-Language & Transcript Integrity
Every parsed article and audio/video transcript MUST be normalized into a canonical, versioned structure with deterministic `locator_id` identifiers.
- **Unified Document & Transcript Models**: Maintain a unified Article Document model (Clean HTML + JSON metadata + stable paragraph IDs, verified via ADR) and a unified Transcript model (language, track source, timestamps, speaker labels, and content/audio version).
- **Unified Locator Protocol**: Original text, full translations, paragraph-by-paragraph bilingual view, highlights, notes, bookmarks, Folio citations, and audio/podcast timestamps MUST share the same locator protocol so switching language, typography, or layout restores the exact reading position.
- **Faithful Full Translation**: Translations MUST preserve headings, paragraphs, links, quotes, code blocks, tables, formulas, images, captions, and terminology; summaries MUST NEVER replace full-text translation.
- **Transparent Provenance**: Machine-translated titles, descriptions, and bodies MUST disclose source language and translation status and provide one-tap access to the original text. Folio MUST distinguish in-article evidence from external retrieval and MUST NEVER fabricate citations.
- **Transcript First, STT Fallback**: For video/podcast sources, the pipeline MUST check authorized cache first, then lawful existing subtitles, creator RSS transcripts, or authorized transcript providers before invoking STT on lawfully accessible audio. Original audio language, transcript language, and target language MUST be tracked separately; translated captions MUST NEVER be treated as original-language transcripts, and LLM punctuation/paragraph formatting MUST NOT rewrite source meaning.

### IV. Privacy, Copyright, Security & Tenant Isolation (NON-NEGOTIABLE)
ReaderPod MUST respect publisher rights, paywalls, platform security boundaries, and strict user data isolation.
- **Authorized Access Only**: Paywalled content MAY ONLY be processed when the user has lawful access. Bypassing paywalls, sharing user credentials, relying on unauthorized private APIs, or exposing private/paywalled full text to other users is strictly prohibited. Apple News+ entitlements MUST NOT be conflated with publisher website subscriptions.
- **Cross-App Share Boundaries**: Share Extension inputs from native apps (e.g., X, Apple News) may supply only a URL; the client MUST NOT assume access to another app's body content or cookies.
- **Three-Zone Data Separation**: Public discovery catalog metadata (Zone A), user private library records (Zone B), and authorized full-text/translation/audio artifacts (Zone C) MUST be strictly separated in storage, caching, and API authorization.
- **No Unbounded Pre-Translation**: The system MUST NOT pre-translate the entire web by default. Public display of full translations or generated audio requires appropriate authorization.
- **Ingestion Security**: All URL ingestion paths MUST enforce SSRF protection, malicious URL filtering, request deduplication, secret isolation, and cross-tenant access guards.
- **Data Portability, Erasure & Entitlement Safety**: Users MUST be able to export and permanently delete their personal data (library items, highlights, notes, history, and private artifacts). StoreKit 2 entitlements MUST be verified server-side, and offline states or subscription changes MUST NEVER cause loss of user-owned content.

### V. Offline Resilience, Parsing Quality, Accessibility & Honest Metrics
- **Offline First for Saved Content**: Network outages, backend errors, or AI provider failures MUST NOT block reading of lawfully saved local articles or offline annotation/sync queueing.
- **Accessibility by Default**: Minimalist typography, Dynamic Type, VoiceOver, Dark/Light/Sepia/Pure-Black themes, and Reduce Motion MUST be supported across all P0 reading and navigation surfaces.
- **Parsing Quality Governance**: `HTTP 200` MUST NOT be treated as proof of complete extraction. Maintain fixed-version, human-annotated public/owned fixtures and periodic real-source regression suites tracking missing body text, boilerplate leakage, image loss/extras, typography, and transcript/timestamp completeness. Parser, vendor, or model updates MUST NOT ship without passing regression evaluation.
- **Honest Metrics & Baselines**: Never fabricate platform trending rankings, recommendation reasons, or popularity scores; when internal user signals are insufficient, explicitly label external hotlists or editorial picks and render only real available candidates. Establish reproducible real baselines (freshness, relevance/diversity, translation/TTS first-segment latency, per-article cost, locator accuracy, memory, scroll smoothness) before locking hard thresholds.
- **Reuse & Simplicity**: Prefer mature, maintained libraries and platform primitives over custom re-implementations or fleets of brittle per-site scrapers. Avoid speculative engineering, unnecessary compatibility layers, and always-on polling daemons.

### VI. Decided Technical Baseline vs. Unverified Candidates (Cloudflare-First, Zero AWS)
Already-decided architectural directions MUST be respected across all specs and plans, while unverified candidates MUST NOT be treated as final selections until proven via ADR and spike evidence.
- **Decided Baseline**:
  - Apple client: Native Swift + SwiftUI (selective UIKit / WebKit / TextKit), Xcode / Swift Package Manager.
  - First-party Web App (`web/`): Vite + React + TypeScript + Tailwind CSS v4 + Clerk Web SDK deployed via **Cloudflare Workers Static Assets** (`app.getreaderpod.app`) with Service Binding `/v1/*` proxy to `readerpod-edge-gateway` (strictly permissive OSS licenses: MIT / Apache-2.0 / BSD / ISC).
  - Chromium MV3 Extension (`extensions/readerpod-chromium/`): WXT + Preact + `@wxt-dev/browser` + `@wxt-dev/storage` + `@webext-core/messaging` + `DOMPurify` (Apache-2.0) + native `CSS.highlights` with least-privilege MV3 manifest and pure OAuth 2.0 + PKCE (`S256`) auth (strictly permissive OSS licenses; zero AGPL/GPL/LGPL/SSPL).
  - Backend: Python + Django (Django Ninja / DRF where appropriate); Django Admin first for internal operations.
  - Primary Database: PostgreSQL (PlanetScale for Postgres, with `pgvector` evaluated as needed).
  - Cloud Infrastructure: **Cloudflare-first** (Cloudflare Containers + Workers entrypoint + Workers Static Assets for the first-party Web App, Cloudflare R2 for content/audio object storage, Cloudflare Queues, Workflows, and Cron Triggers for async/scheduled work, Cloudflare Cache/KV where consistency permits).
  - **Zero AWS Policy**: ReaderPod MUST NOT procure or deploy AWS services (EC2, ECS, Lambda, S3, RDS, ElastiCache, etc.) or maintain a redundant cloud runtime alongside Cloudflare.
- **Cloudflare + Django Integrity**: Do NOT disable Django async safety checks, forfeit required database transactions, or warp relational schemas to force Django ORM onto SQLite/D1-backed Durable Objects (`django-cf`). Use standard Python runtime (Cloudflare Containers) for Django ORM + PostgreSQL. Treat Hyperdrive strictly as a PostgreSQL connection proxy for applicable Workers paths, NOT as a managed PostgreSQL database. Avoid always-on bots/polling processes; only introduce Redis/Celery if CF native Queues/Workflows are proven insufficient via ADR evidence.
- **Unverified Candidates (Require ADR + Real Verification)**:
  - Local persistence: Local-only Realm Swift vs. SwiftData / Core Data / SQLite (EOL Atlas Device Sync is strictly prohibited).
  - Database hosting: Non-AWS managed PostgreSQL vendor.
  - Content fetching & parsing: Firecrawl Scrape + Alexandria, Mozilla Readability, Defuddle, Exa, Parallel, Apify / official platform APIs.
  - Discovery & ranking: PostgreSQL + `pgvector`, rule-based ranking, Google Agent Search / Ranking API / Media Recommendations.
  - Audio & translation/AI: Google Chirp 3, Cloudflare Whisper Large V3 Turbo, Groq, TTS/translation/LLM providers, and Read Frog (license review mandatory).
  - Optional reading fonts: Literata, Geist, Inter, Source Han Serif/Sans, LXGW WenKai (license, glyph coverage, and on-demand delivery verified per font).
  - **Credit & Cost Discipline**: Never assume Cloudflare credits or Google GenAI App Builder credits are permanent or cover all services; never enable paid external services without explicit cost/SKU verification and ADR sign-off.

## Architecture & Governance Constraints

### Module Ownership & Boundaries
- **Apple Client (`ios/`)**: Single shared Swift project split into shared domain/data/sync/locator packages (`ReaderPodCore`) and platform-adaptive presentation layers (`iPhone` and `iPad` scenes/navigation/shortcuts). Platform-specific UI code MUST NOT leak into domain or sync logic.
- **First-Party Web App (`web/`)**: Cloudflare Workers Static Assets SPA (`app.getreaderpod.app` prod / `readerpod-web-staging.orvilo-preview.workers.dev` staging) proxying `/v1/*` via Service Binding to the matching Edge Gateway, owning ReaderPod-native web library navigation, distraction-free `markdown_v1` reading, UTF-16 `ADR-0047` in-article highlighting, docked/responsive `Notebook` panel, `ProductAccountGate` admission, and `/oauth/authorize` + `/oauth/callback` browser-neutral extension consent pages.
- **Chromium MV3 Extension (`extensions/readerpod-chromium/`)**: Least-privilege Chromium extension (`activeTab`, `scripting`, `storage`, `contextMenus`, `alarms`) owning pure OAuth 2.0 PKCE authentication, instant auto-save (`url_only`), explicit user-triggered `authorized_dom` sanitized capture, and non-intrusive `CSS.highlights` open-web highlighting with W3C `TextQuoteSelector` anchoring.
- **Backend (`backend/`)**: Domain-oriented Django apps with explicit ownership: `ingestion` (feeds/sources/crawling/routing), `extraction` (article parsing/normalization/transcripts), `library` (backward-compatible `inbox`/`queue`/`archive` states — with `inbox` backing user-facing `Feeds` alongside `Queue` and `Archive` — plus tags, search, notebook, subscriptions), `discovery` (catalog/trending/ranking), `translation` (segmented translation/cache/versioning), `audio` (canonical unified `Highlight`/`AnnotationNote` model with `ADR-0047` + W3C selectors, TTS/STT/timestamps/quotas), `extended` (newsletters, documents, exports, OAuth 2.0 PKCE `ExtensionOAuthCode`, revocable scoped `BrowserExtensionToken`, extension import/lookup/highlight endpoints), `ai_companion` (Folio/citations), and `sync` (cross-device `ios`/`ipados`/`web` delta sync, `SyncChangeLog`, entitlements, export/erasure).
- **Infrastructure (`infra/`)**: Cloudflare Workers/Containers/Queues/Workflows/R2/Cron configuration, Edge Defuddle SSOT extraction, origin-allowlisted CORS/rate-limit/admission controls, and IaC definitions.

### Multi-Source Content Import & Transcript-First Pipeline
- **P0 Source Coverage**: P0 import acceptance MUST cover web articles, DRM-free PDFs (in the iOS Library), X (Articles, Posts, Long Posts, Threads — with user choice to save post or linked article), WeChat Official Accounts, YouTube, Apple Podcasts, and Spotify Podcast, alongside real-site verification on Medium, Substack, NYT, WSJ, and The Atlantic (both public and paywalled paths).
- **Pipeline Separation**: Strictly separate **Fetcher** (content acquisition), **Parser** (cleaning & canonical normalization), and **Renderer** (native display). All entrypoints (Share Extension, URL paste, authorized Safari import) MUST converge on one unified Content Import Engine with offline staging, idempotency, async status tracking, dead-letter handling, and non-blocking UX.

### Contracts, Migrations, Dependencies & Providers
- **Interface Contracts**: Every feature modifying client-server or cross-module boundaries MUST define versioned contracts (`specs/<feature>/contracts/`) including idempotency keys, error envelopes, and stable `locator_id` references before implementation.
- **Database Migrations**: All relational schema changes MUST go through reviewed Django migrations using backward-compatible expand-contract steps for live tables.
- **Dependency & License Review**: Every third-party dependency or reference implementation MUST be reviewed for license compatibility (no incompatible copyleft copying from reference readers or translation tools), active maintenance, Apple/Cloudflare compatibility, vendor lock-in, and ongoing cost.
- **AI & Search Provider Abstraction**: Content fetching, translation, STT/TTS, LLM/Folio, and Search/Ranking integrations MUST sit behind narrow provider interfaces with explicit timeout, rate-limit, retry, cancellation, fallback, cost-logging, observability, and per-user quota controls.
- **Architecture Decision Records (ADRs)**: Any decision involving cloud topology, storage engine, parser/fetcher, AI/search vendor, authentication/isolation boundary, or breaking contract change MUST be recorded in `docs/adr/` before implementation.

## Development Workflow & Quality Gates

### Official Spec-Driven Development (SDD) Flow
All formal features MUST follow the GitHub Spec Kit (`v1.4.8`) SDD lifecycle using the coding agent's native skill syntax (e.g., `/speckit-*` in Antigravity — never executed as shell commands):
1. `constitution` (project-level principles, updated only via formal amendment)
2. `specify` (user stories, acceptance scenarios, non-goals, failure paths, measurable success criteria)
3. `clarify` (resolve critical ambiguities before design)
4. `plan` (technical context, Constitution Check, Phase 0 research, Phase 1 data model & contracts)
5. `checklist` (requirements-quality validation gate)
6. `tasks` (phased, user-story-sliced actionable tasks)
7. `analyze` (cross-artifact consistency & traceability verification)
8. `implement` (code + tests aligned with tasks and contracts)
9. `converge` (re-verify implementation against spec and close gaps)

### Phased Delivery Sequence
Features MUST be delivered in independently verifiable specs following this sequence:
1. Spec Kit governance and product research
2. Multi-source content import (articles, PDFs in the iOS Library, X, WeChat, YouTube, Podcasts), Discover (Section-based Editorial Layout), `Feeds` & `Queue` IA, and native Reader
3. Cross-language reading (`en` -> `zh-Hans`, language-agnostic) and original/translated TTS
4. Folio (grounded AI reading companion with verifiable citations) and iPhone/iPad sync
5. P1 extensions (Newsletter email forwarding/Gmail OAuth sync, exports, EPUB) and first-party **ReaderPod Web App + Chromium MV3 Extension + Pure OAuth 2.0 PKCE + Open-Web & In-Article Highlighting (`010`)**; Safari/Firefox extension targets and macOS native client in separate post-MVP specs

### Traceability & Change Discipline
- **Spec-First Changes**: When requirements change, update `spec.md` and acceptance criteria FIRST, then `plan.md`, `contracts/`, `tasks.md`, and code.
- **Lightweight Track**: Pure documentation edits, typo fixes, or isolated single-module bug fixes that do not alter contracts, schemas, or user-facing workflows MAY use the lightweight track defined in `AGENTS.md`, while still requiring real verification evidence.
- **Local Acceptance Before CI**: Feature PRs MUST pass local real-environment verification (including real iOS and iPadOS simulator/device runs, screenshots/recordings, real English long-form article E2E flows, cold-start/paywall/offline/failure-path checks) BEFORE relying on CI. Build-green status or mocked screenshots MUST NOT substitute for real acceptance.
- **Repository Hygiene**: Never commit secrets, credentials, local caches, or hardcoded machine paths (such as `/Users/...`).

## Governance

- **Supremacy**: This Constitution supersedes ad-hoc practices, informal chat decisions, and superseded historical product docs (including any prior EPUB-first, 4-platform, pure-vertical-Discover, or AWS assumptions).
- **Versioning Policy**: Semantic versioning (`MAJOR.MINOR.PATCH`):
  - `MAJOR`: Backward-incompatible principle removals or redefinitions.
  - `MINOR`: New principles, sections, or materially expanded governance rules.
  - `PATCH`: Clarifications, wording improvements, or typo fixes.
- **Amendment Procedure**: Propose changes via PR updating `.specify/memory/constitution.md`, bump the version and `Last Amended` date, verify alignment with `AGENTS.md`, `docs/architecture/governance.md`, and active specs/ADRs, and obtain review approval before merge.
- **Compliance Review**: Every feature PR MUST verify compliance against this Constitution via the PR template and `/speckit-analyze` gate. Runtime agent execution guidance is maintained in `AGENTS.md`.

**Version**: 1.3.0 | **Ratified**: 2026-12-06 | **Last Amended**: 2026-12-22
