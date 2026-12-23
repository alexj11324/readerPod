# ReaderPod Architecture Governance

This document operationalizes the [ReaderPod Constitution](../../.specify/memory/constitution.md) into concrete ownership boundaries, decision rules, and review checklists for engineering and coding agents.

## 1. Decided Baseline vs. Unverified Technical Candidates

ReaderPod strictly separates **locked architectural decisions** from **unverified technical candidates**. Candidates MUST NOT be treated as final choices or hardcoded across modules until validated via an ADR (`docs/adr/`) and spike/prototype evidence.

| Layer | Decided Baseline (Enforced Now) | Unverified Candidates (Require ADR + Verification) | Explicitly Prohibited |
| :--- | :--- | :--- | :--- |
| **Client Platform** | Native iOS & iPadOS in one shared Swift project (`SwiftUI` default + selective `UIKit`/`WebKit`/`TextKit`, restrained Liquid Glass); first-party **ReaderPod Web App** (`web/`, Cloudflare Workers Static Assets on `app.getreaderpod.app` via Service Binding to `readerpod-edge-gateway`) and **Chromium MV3 extension** (`extensions/readerpod-chromium/`, pure OAuth 2.0 PKCE + URL/authorized-DOM import + open-web `CSS.highlights` highlighting) | macOS native client (post-MVP spec only); Safari & Firefox Web Extension targets (deferred from `010`) | Flutter, React Native, KMP, full-app iOS/iPadOS WebView shells, Android/Windows/Linux native clients; manual API token paste in extension UI |
| **Client Local Storage** | Offline-capable local persistence with strict user-data isolation and export/delete support | Local-only Realm Swift (maintained fork/edition) vs. SwiftData vs. GRDB/SQLite | Unmaintained Realm Sync cloud assumptions; blocking offline reading on network state |
| **Backend Runtime** | Python + Django REST API (DRF where needed) | Async task granularity between Django endpoints and CF Workers/Workflows | Disabling Django async safety checks; warping ORM onto D1/SQLite (`django-cf`) |
| **Primary Database** | PostgreSQL (`pgvector` evaluated as needed) | Non-AWS managed PostgreSQL host (e.g., Neon, Supabase, Crunchy, Aiven, etc. — verify latency to CF, pricing, backups) | AWS RDS / Aurora; treating Cloudflare Hyperdrive as a hosted database |
| **Cloud Runtime & Infra** | Cloudflare-first: CF Containers + Workers entrypoint, R2, Queues, Workflows, Cron Triggers, Cache/KV | CF Containers cold-start/hibernation profile, concurrency limits, SKU & post-credit cost | Any AWS service (EC2, ECS, Lambda, S3, RDS, ElastiCache); always-on polling bots |
| **Article Extraction** | Structured HTML-to-block parsing preserving headings, links, quotes, images, truthful origin metadata/covers, and fallback to source URL | Decided: Defuddle primary + Mozilla Readability full-body fallback + LinkeDOM DOM contract; Metascraper evaluated 2026-12-10 and rejected as a duplicate Cheerio-based authority without material lawful quality gain | Paywall bypass scrapers; dropping paragraph structure; invented covers/publisher logos as article artwork; independent regex metadata parsers |
| **Discovery & Ranking** | Zero-user cold start (compliant RSS, HN API, curated feeds), explainable lightweight recall + rerank, anti-bot trending | PostgreSQL + `pgvector` vs. Google Agent Search / Ranking API / Media Recommendations (verify SKU, credit scope, event thresholds, portability) | Fabricated popularity rankings; assuming Google credits cover all services |
| **Translation, TTS & AI** | Provider-agnostic interfaces, on-demand segmented generation, cost/quota logging, verifiable citations | Translation LLMs/MT engines, TTS providers, STT providers (each evaluated independently) | Default pre-translating the web; assuming Google GenAI App Builder credits cover TTS/STT/translation; fabricated citations |
| **Internal Operations** | Django Admin first | React internal curation tools (ONLY if Django Admin proves insufficient) | Building a custom React admin SPA prematurely |

---

## 2. Module Ownership & Shared vs. Platform-Specific Boundaries

### Apple Client (`ios/`)
- **`Packages/ReaderPodCore/` (Shared iOS + iPadOS)**:
  - Domain models (`Article`, `ContentBlock`, `Locator`, `LibraryItem`, `TranslationSegment`, `AudioTrack`, `Annotation`).
  - API client & idempotent sync engine.
  - Local persistence & offline cache manager.
  - Audio playback state machine & text-audio locator mapper.
  - **Rule**: Zero `UIKit`/`SwiftUI` layout assumptions (e.g., no hardcoded iPhone tab bar or iPad split-column assumptions).
- **`Apps/ReaderPodApp/` (Platform-Adaptive Presentation)**:
  - `iPhone/`: Native 4-entrypoint tab navigation (`Discover`, `Feeds`, `Queue`, `Search`), compact reader chrome, Share Extension, Spotlight/system search integration.
  - `iPad/`: Responsive `NavigationSplitView` / multi-column sidebar, Split View & Stage Manager ergonomics, keyboard shortcut commands.
  - `SharedUI/`: Design tokens, typography controls, Dynamic Type / VoiceOver / Reduce Motion primitives, Liquid Glass surfaces.

### First-Party Web App (`web/`)
- Deployed on **Cloudflare Workers Static Assets** in strictly isolated environments (Production `app.getreaderpod.app` / `readerpod-web` -> `readerpod-edge-gateway`; Staging `readerpod-web-staging.orvilo-preview.workers.dev` / `readerpod-web-staging` -> `readerpod-staging`; zero `*.workers.dev` wildcards) with a Cloudflare Service Binding (`API_GATEWAY`) proxying `/v1/*` same-origin and worker-first processing enforcing strict `/oauth/*` security headers and the environment-specific billing endpoint. See [the web billing release checks](readerpod-web-billing-acceptance.md).
- Owns the 4-entrypoint top-bar Web library shell (`Discover`, `Feeds`, `Queue`, `Search` + Search Library Directory for `Favorites`, `Highlights`, `Archive`, `Tags`), distraction-free editorial `markdown_v1` reader (`data-locator-id` + exact UTF-16 offset & 3-way highlight/underline/dotted-note parity with `ADR-0047`), docked/responsive `Notebook` panel, Issue `#961` `@clerk/react` Core 3 + `ProductAccountGate`, and browser-neutral `/oauth/authorize` + `/oauth/callback` pure OAuth 2.0 PKCE consent flow.
- **Rule**: Original ReaderPod visual tokens (zero single-app trade-dress imitation), 100% browser-neutral copy, 100% permissive OSS dependencies (MIT / Apache-2.0 / BSD / ISC; scanned by `scripts/supply-chain-and-release-guard.sh`), zero manual API token paste UI, and zero direct R2/database access bypassing `/v1/*`.

### Chromium MV3 Extension (`extensions/readerpod-chromium/`)
- Built with WXT + Preact + `@wxt-dev/browser`/`storage` + `@webext-core/messaging` + `DOMPurify` (Apache-2.0) targeting Chromium MV3 (`Chrome`, `Brave`, `Edge`, `Arc`).
- Enforces least-privilege MV3 manifest (`activeTab`, `scripting`, `storage`, `contextMenus`, `alarms`; `optional_host_permissions` only for opt-in highlight restoration), `TRUSTED_CONTEXTS` token storage isolation, Service-Worker-only backend fetches, pure OAuth 2.0 PKCE (`S256`) auth, explicit user-triggered `authorized_dom` capture (≤ 2 MB UTF-8 -> Zone C), and zero-DOM-mutation `CSS.highlights` open-web highlighting with W3C `TextQuoteSelector` anchoring.

### Backend (`backend/`)
Each Django app owns its tables, domain services, and serializers. Cross-app access MUST go through explicit service functions or events, never direct foreign-table mutations:

| Django App | Owns | Must Not Own |
| :--- | :--- | :--- |
| `ingestion` | Public source directory, RSS/HN fetchers, dedup, language detection, dead-link checks, editorial curation | User private library state |
| `extraction` | URL fetch (authorized/public), Readability/Defuddle normalization, canonical block + `locator_id` generation | Paywall credential storage |
| `library` | Backward-compatible user library states (`inbox`, `queue`, `archive` — wire/DB enum values where `inbox` backs user-facing `Feeds` alongside `Queue` and `Archive`), favorites, tags, notebook/highlights, full-text search index, RSS subscriptions, author follows | Public discovery ranking weights |
| `discovery` | Discover sections, cold-start curation, anti-bot trending aggregation, explainable recall/rerank, negative feedback | Private user article full text |
| `translation` | On-demand segmented translation, terminology consistency, translation versions, permission-scoped cache | Unbounded background web pre-translation |
| `audio` | On-demand Original/Translated TTS synthesis, segment audio files in R2, word/paragraph timestamps, cost & quota tracking | Bypassing per-user quota checks |
| `ai_companion` | Folio Q&A, term/background explanations, strict locator-grounded citations, in-article vs. external retrieval separation | Unverified/fabricated citations |
| `sync` | iPhone/iPad delta sync, conflict resolution, reading/listening progress, full user data export & hard deletion | Cross-tenant data sharing |

### Infrastructure (`infra/`)
- `workers/`: Cloudflare Workers edge gateway (routing, auth validation, cache headers, queue producers).
- `containers/`: Cloudflare Containers Dockerfile & config for Django + PostgreSQL runtime.
- `workflows/`: Cloudflare Queues / Workflows / Cron Triggers definitions with idempotency, retries, and dead-letter handling.

---

## 3. Interface Contracts & Stable Locator Policy

1. **Contract-First**: Every new or modified API endpoint, queue message, or sync payload MUST be specified in `specs/<feature>/contracts/` (OpenAPI YAML or JSON Schema) before implementation.
2. **Idempotency**: All mutating endpoints (`POST /import`, `POST /translate`, `POST /audio`, queue consumers, sync writes) MUST accept or derive deterministic idempotency keys to guarantee safe retries.
3. **Stable `locator_id`**: Every canonical content block has a deterministic, versioned `locator_id` (e.g., `blk_v1_<index>_<hash8>`). Original text, translations, bilingual pairs, highlights, notes, AI citations, and TTS timestamps MUST reference `locator_id` rather than brittle DOM offsets or character indices alone.

---

## 4. Database Migration Policy

1. All PostgreSQL schema changes MUST be authored as Django migrations (`manage.py makemigrations`) and committed alongside the model change.
2. Live production migrations MUST follow **expand-contract**: add nullable/defaulted columns or new tables first, backfill asynchronously via Cloudflare Workflows/Queues, switch reads/writes, then drop obsolete columns in a subsequent release.
3. Never disable Django's `ATOMIC_REQUESTS` / transaction guarantees or async safety checks to accommodate an incompatible storage backend.

---

## 5. Dependency & License Review Policy

Before adding any Swift Package, Python package, JS/Worker dependency, or adopting patterns from reference open-source projects (e.g., Readability, Defuddle, Foliate.js, Readium, Anx Reader, Readest):
1. **License Check**: Verify SPDX license compatibility (permissive licenses like MIT/Apache-2.0/BSD preferred; GPL/AGPL/LGPL dependencies MUST NOT be vendored or copied into proprietary or incompatible modules without explicit legal/ADR approval).
2. **Maintenance & Security**: Confirm active maintenance, recent releases, and absence of known unpatched critical CVEs.
3. **Portability & Cost**: Document lock-in risk, pricing tier, credit applicability, and exit path in the feature's `research.md` or an ADR.

---

## 6. AI & Search Provider Abstraction Policy

All external AI/Search/TTS/Translation capabilities MUST be wrapped behind narrow domain interfaces:
- `TranslationProvider` (`translate_segments`, language pair support, version tag, token/character cost report)
- `TTSProvider` (`synthesize_segment`, voice/language/speed, audio format + timestamps, character/second cost report)
- `LLMProvider` (`answer_with_citations`, strict citation grounding schema, token cost report)
- `RankingProvider` (optional external reranker fallback to PostgreSQL/rule-based ranking)

Every provider adapter MUST implement:
- Configurable timeouts, bounded retries with exponential backoff, and user-initiated cancellation.
- Structured cost & latency telemetry per article and per user.
- Explicit quota enforcement before invoking paid APIs.
- Graceful degradation (e.g., fallback to original text, fallback to rule-based Discover ranking).

---

## 7. Privacy, Permissions & Three-Zone Data Isolation

| Zone | Contents | R2 Prefix / DB Scope | Caching & Sharing Rule |
| :--- | :--- | :--- | :--- |
| **Zone A: Public Catalog** | Public RSS/HN metadata, public headlines/summaries, editorial picks, anonymized/deduped trending signals | `r2://public-catalog/...` / `visibility=public` | Cacheable at edge; translated titles/summaries labeled as machine-translated |
| **Zone B: User Private Library** | User's saved URLs and PDFs, `Feeds` / `Queue` / `Archive` state (backward-compatible wire/DB enums `inbox`/`queue`/`archive`), highlights, notes, tags, reading/listening progress, history | `user_id` row-level scoping | Strictly authenticated per-user; exportable & deletable on demand |
| **Zone C: Authorized Full Text & Derivatives** | Full extracted text, full translations, and TTS audio for user-saved or paywalled articles | `r2://private/<user_id>/<article_hash>/...` (or shared ONLY when license/public-domain authorization is verified) | Private content cache MUST be isolated by `(user_id, article_version, lang)`; NEVER leaked to Zone A |

---

## 8. ADR Policy

Create an ADR in `docs/adr/NNNN-short-title.md` using [docs/adr/0000-template.md](../adr/0000-template.md) whenever a decision affects:
- Cloud topology, hosting SKU, credit assumptions, or cost model (e.g., Cloudflare Containers + PostgreSQL).
- Core storage, parser, or client persistence engine.
- AI, translation, TTS, or search/ranking vendor selection.
- Cross-cutting security, privacy, or data-isolation contracts.
- Breaking API or locator protocol changes.

---

## 9. Anti-Regression & Quality Gate Architecture

ReaderPod enforces a binding four-layer anti-regression architecture across all 8 engineering domains. Full audit baselines, gap scores, and phased hardening plans live in [big-tech-qa-and-anti-regression-audit.md](big-tech-qa-and-anti-regression-audit.md).

### L1–L4 Quality Gate Ownership

| Layer | Gate Scope & Enforcement Mechanism | Owner | Blocking Policy |
| :--- | :--- | :--- | :--- |
| **L1 — Static, Unit & Contract (Hermetic PR Gates)** | `scripts/ios-architecture-guard.sh` (43 rules: `DesignTokens`, Anti-AI-Slop, Liquid Glass HIG, concurrency, `ResilientHTTPClient`), `swiftlint --strict`, `swift test --sanitize=thread`, `scripts/extraction-regression-gate.sh`, `scripts/contract-check.sh`, `node scripts/ai-eval-gate.mjs`, and PostgreSQL-backed Django `pytest` + `migrate --check`. | Respective module owners (`ios/`, `infra/`, `backend/`) | **Hard PR-blocking** in CI and local verification before merge. |
| **L2 — UI, Accessibility, Device & Runtime Telemetry** | Deterministic `ReaderPodUITests` (`accessibilityIdentifier`s, zero `sleep()`, `XCUIApplication.performAccessibilityAudit()`), multi-trait snapshot matrix (`Light`/`Dark`, `Default`/`AX3`, `iPhone`/`iPad`, `en`/`zh-Hans`), `scripts/ios-device-smoke.sh` (`.ips` crash-delta check), and runtime `quality_signals` + PostHog drop/latency telemetry. | `Apps/ReaderPodApp/` & `infra/workers/` owners | **Required pre-merge / pre-TestFlight** for UI, runtime, and extraction changes. |
| **L3 — Live Synthetic Canaries & Remote Kill-Switches** | Scheduled `infra/workers/canary.ts` (`POST /v1/ops/canary` + Worker `scheduled()`) and `scripts/synthetic-canary.sh` probing live publisher/media targets; **PostHog Feature Flags** kill-switches (`FeatureFlags` with fail-safe local defaults) for < 60s incident mitigation without App Store hotfixes. | `infra/workers/` & release owners | **Continuous production monitoring**; failed canaries page/alert and trigger kill-switches. |
| **L4 — Production Diagnostics & Release Crash Gates** | `MetricKit` (`MetricKitDiagnosticsMonitor` forwarding `MXCrashDiagnostic`, `MXHangDiagnostic`, `MXCPUExceptionDiagnostic`, `MXDiskWriteExceptionDiagnostic`, and launch/scroll-hitch metrics to PostHog) gated by `scripts/release-crash-gate.sh` (Crash-Free Session Rate ≥ 99.8%). | Release engineering / iOS owners | **Blocks promotion** from TestFlight to 7-day App Store Phased Release expansion. |

### Binding Cross-Cutting Controls

1. **`Release.xcconfig` Environment Isolation**: Build settings MUST be strictly separated across `ios/Config/Debug.xcconfig`, `ios/Config/Staging.xcconfig`, and `ios/Config/Release.xcconfig`. CI and static guards MUST reject any `Release` build referencing `pk_test_*` keys or `preview.workers.dev` endpoints.
2. **Unified Resilient Networking & Bounded Persistence**: All iOS network calls MUST route through `ResilientHTTPClient` / `ReaderPodAPIClient` (never ad-hoc `URLSession.shared` calls). `UserDefaults` MUST remain strictly scalar (< 64 KB); translations, author profiles, and media caches MUST use GRDB or bounded TTL/LRU disk caches.
3. **Independent Visual Critique (Anti Self-Approval)**: All user-facing UI changes MUST be captured on a live Simulator via `scripts/sim-capture.sh`, compared side-by-side against Figma (`JS5EViwJvH8J0uUVNWff23`), and signed off by an independent reviewer (never self-approved by the author) against the Cognitive Load (Cowan ≤ 4), Apple iOS 26 Liquid Glass HIG, and Anti-AI-Slop rubric.
4. **Post-Incident → Permanent Guard Loop**: Every production incident or regression bugfix MUST ship with a permanent automated guard (regression unit test, golden HTML/prompt fixture, contract test, snapshot test, or `scripts/ios-architecture-guard.sh` rule) so the exact failure class cannot recur.

### Automatic PR admission

ReaderPod PRs targeting main enter the existing Mergify queue when all required protections pass. No author or routine ready label is required. Drafts, conflicts and the explicit `do-not-merge` hold still block admission; `urgent` only changes queue priority.
