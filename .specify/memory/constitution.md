# ReaderPod Constitution

## Core Principles

### I. Matter-First Product Positioning & Native Apple Experience
ReaderPod MUST be designed and built as a Matter-first global content discovery, cross-language reading, and AI audio reading product — NOT an EPUB-first e-book manager.
- **Core Differentiator**: Matter-style content discovery and aggregation + Original / Full Translation / Paragraph-by-Paragraph Bilingual reading + Original & Translated AI TTS + AI Co-Reader.
- **Language Architecture**: English -> Simplified Chinese (`en` -> `zh-Hans`) is the primary launch language pair, but all schemas, prompts, locators, and APIs MUST be language-agnostic and MUST NOT hardcode Chinese-only assumptions.
- **EPUB Scope**: EPUB and advanced e-book features (pagination, CFI, page-curl) are P1 supplementary capabilities and MUST NOT block or distort the article-first P0 MVP.
- **Native Apple Craft**: Reference Apple Books, Apple Music, and App Store for native ergonomics alongside Matter's Discover, Inbox, Queue, Search, Reader, and Player surfaces. SwiftUI is the default UI framework, using UIKit, WebKit, or TextKit selectively where native fidelity requires it, with restrained Liquid Glass adoption. Full-app WebView shells and hand-drawn fake system controls are prohibited.

### II. Focused Platform Scope & Consistent Business Semantics
Launch scope is strictly native **iOS and iPadOS** delivered from a single shared Swift project.
- **iPhone & iPad Fidelity**: Both platforms MUST share canonical domain models, locator semantics, library state transitions, and sync logic while providing dedicated iPhone (native navigation, tabs, Share Extension, Spotlight/system search) and iPad (responsive split/multi-column layout, sidebar, Split View, keyboard shortcuts) experiences rather than stretched phone layouts.
- **Explicit Non-Goals**: macOS is deferred to a post-MVP native spec and MUST NOT block P0 acceptance. Android, Windows, Linux, and standalone Web reader clients are out of scope. Future browser extensions exist solely as content import entrypoints.
- **No Cross-Platform Frameworks**: Introducing Flutter, React Native, or Kotlin Multiplatform, or building speculative abstraction layers for unplanned platforms, is prohibited.

### III. Stable Content Locator & Cross-Language Integrity
Every parsed article MUST be normalized into a canonical block/paragraph structure with deterministic, versioned `locator_id` identifiers.
- **Unified Locator Protocol**: Original text, full translations, paragraph-by-paragraph bilingual view, highlights, notes, bookmarks, AI Co-Reader citations, and audio timestamps MUST share the same locator protocol so switching language, typography, or layout restores the exact reading position.
- **Faithful Full Translation**: Translations MUST preserve headings, paragraphs, links, quotes, images, and terminology; summaries MUST NEVER replace full-text translation.
- **Transparent Provenance**: Machine-translated titles, descriptions, and bodies MUST disclose source language and translation status and provide one-tap access to the original text.

### IV. Privacy, Copyright & Tenant Isolation (NON-NEGOTIABLE)
ReaderPod MUST respect publisher rights, paywalls, and strict user data isolation.
- **Authorized Access Only**: Paywalled content MAY ONLY be processed when the user has lawful access. Bypassing paywalls, sharing user credentials, or exposing private/paywalled full text to other users is strictly prohibited.
- **Three-Zone Data Separation**: Public discovery catalog metadata, user private library records, and authorized full-text/translation/audio artifacts MUST be strictly separated in storage, caching, and API authorization.
- **No Unbounded Pre-Translation**: The system MUST NOT pre-translate the entire web by default. Public display of full translations or generated audio requires appropriate authorization.
- **Data Portability & Erasure**: Users MUST be able to export and permanently delete their personal data (library items, highlights, notes, history, and private artifacts).

### V. Offline Resilience, Accessibility, Cost Discipline & Honest Metrics
- **Offline First for Saved Content**: Network outages, backend errors, or AI provider failures MUST NOT block reading of lawfully saved local articles.
- **Accessibility by Default**: Minimalist typography, Dynamic Type, VoiceOver, Dark Mode, and Reduce Motion MUST be supported across all P0 reading and navigation surfaces.
- **Honest Metrics & Baselines**: Never fabricate platform trending rankings or popularity scores; when internal user signals are insufficient, explicitly label external hotlists or editorial picks. Establish reproducible real baselines (freshness, translation/TTS first-segment latency, per-article cost, memory, scroll smoothness) before locking hard thresholds.
- **Reuse & Simplicity**: Prefer mature, maintained libraries and platform primitives over custom re-implementations. Avoid speculative engineering, unnecessary compatibility layers, and always-on polling daemons.

### VI. Decided Technical Baseline vs. Unverified Candidates (Cloudflare-First, Zero AWS)
Already-decided architectural directions MUST be respected across all specs and plans, while unverified candidates MUST NOT be treated as final selections until proven via ADR and spike evidence.
- **Decided Baseline**:
  - Apple client: Native Swift + SwiftUI (selective UIKit / WebKit / TextKit), Xcode / Swift Package Manager.
  - Backend: Python + Django (REST API; Django REST Framework where appropriate).
  - Primary Database: PostgreSQL (with `pgvector` evaluated as needed).
  - Cloud Infrastructure: **Cloudflare-first** (Cloudflare Containers + Workers entrypoint for Django/PostgreSQL, Cloudflare R2 for content/audio object storage, Cloudflare Queues, Workflows, and Cron Triggers for async/scheduled work, Cloudflare Cache/KV where consistency permits).
  - **Zero AWS Policy**: ReaderPod MUST NOT procure or deploy AWS services (EC2, ECS, Lambda, S3, RDS, ElastiCache, etc.) or maintain a second parallel cloud runtime just to mirror Matter's historical stack.
- **Cloudflare + Django Integrity**: Do NOT disable Django async safety checks, forfeit required database transactions, or warp relational schemas to force Django ORM onto SQLite/D1-backed Durable Objects (`django-cf`). Use standard Python runtime (Cloudflare Containers) for Django ORM + PostgreSQL. Treat Hyperdrive strictly as a PostgreSQL connection proxy for applicable Workers paths, NOT as a managed PostgreSQL database.
- **Unverified Candidates (Require ADR + Verification)**: Local-only Realm Swift vs. SwiftData/SQLite, non-AWS managed PostgreSQL vendor, Mozilla Readability vs. Defuddle, Google Agent Search / Ranking API / Media Recommendations, and STT/TTS/translation/LLM providers. Never assume Cloudflare credits or Google GenAI App Builder credits are permanent or cover all services.

## Architecture & Governance Constraints

### Module Ownership & Boundaries
- **Apple Client (`ios/`)**: Single shared Swift project split into shared domain/data/sync/locator packages (`ReaderPodCore`) and platform-adaptive presentation layers (`iPhone` and `iPad` scenes/navigation/shortcuts). Platform-specific UI code MUST NOT leak into domain or sync logic.
- **Backend (`backend/`)**: Domain-oriented Django apps with explicit ownership: `ingestion` (feeds/sources/crawling), `extraction` (article parsing/normalization), `library` (Inbox/Queue/Archive/tags/search), `discovery` (catalog/trending/ranking), `translation` (segmented translation/cache/versioning), `audio` (TTS/timestamps/quotas), `ai_companion` (Co-Reader/citations), and `sync` (delta sync/export/erasure).
- **Infrastructure (`infra/`)**: Cloudflare Workers/Containers/Queues/Workflows/R2/Cron configuration and IaC definitions.

### Contracts, Migrations, Dependencies & Providers
- **Interface Contracts**: Every feature modifying client-server or cross-module boundaries MUST define versioned contracts (`specs/<feature>/contracts/`) including idempotency keys, error envelopes, and stable `locator_id` references before implementation.
- **Database Migrations**: All relational schema changes MUST go through reviewed Django migrations using backward-compatible expand-contract steps for live tables.
- **Dependency & License Review**: Every third-party dependency or reference implementation MUST be reviewed for license compatibility (no incompatible copyleft copying from reference readers), active maintenance, Apple/Cloudflare compatibility, vendor lock-in, and ongoing cost.
- **AI & Search Provider Abstraction**: Translation, TTS, LLM/Co-Reader, and Search/Ranking integrations MUST sit behind narrow provider interfaces with explicit timeout, retry, cancellation, fallback, cost-logging, and per-user quota controls.
- **Architecture Decision Records (ADRs)**: Any decision involving cloud topology, storage engine, parser, AI/search vendor, authentication/isolation boundary, or breaking contract change MUST be recorded in `docs/adr/` before implementation.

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

### Traceability & Change Discipline
- **Spec-First Changes**: When requirements change, update `spec.md` and acceptance criteria FIRST, then `plan.md`, `contracts/`, `tasks.md`, and code.
- **Lightweight Track**: Pure documentation edits, typo fixes, or isolated single-module bug fixes that do not alter contracts, schemas, or user-facing workflows MAY use the lightweight track defined in `AGENTS.md`, while still requiring real verification evidence.
- **Local Acceptance Before CI**: Feature PRs MUST pass local real-environment verification (including real iOS and iPadOS simulator/device runs, screenshots/recordings, real English long-form article E2E flows, and failure-path checks where applicable) BEFORE relying on CI. Build-green status or mocked screenshots MUST NOT substitute for real acceptance.
- **Repository Hygiene**: Never commit secrets, credentials, local caches, or hardcoded machine paths (such as `/Users/...`).

## Governance

- **Supremacy**: This Constitution supersedes ad-hoc practices, informal chat decisions, and superseded historical product docs (including any prior EPUB-first, 4-platform, or AWS assumptions).
- **Versioning Policy**: Semantic versioning (`MAJOR.MINOR.PATCH`):
  - `MAJOR`: Backward-incompatible principle removals or redefinitions.
  - `MINOR`: New principles, sections, or materially expanded governance rules.
  - `PATCH`: Clarifications, wording improvements, or typo fixes.
- **Amendment Procedure**: Propose changes via PR updating `.specify/memory/constitution.md`, bump the version and `Last Amended` date, verify alignment with `AGENTS.md`, `docs/architecture/governance.md`, and active specs/ADRs, and obtain review approval before merge.
- **Compliance Review**: Every feature PR MUST verify compliance against this Constitution via the PR template and `/speckit-analyze` gate. Runtime agent execution guidance is maintained in `AGENTS.md`.

**Version**: 1.0.0 | **Ratified**: 2026-12-06 | **Last Amended**: 2026-12-06
