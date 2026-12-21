# AGENTS.md — ReaderPod Engineering & SDD Guide

This file is the primary runtime instruction manual for coding agents working in `readerPod`. All work MUST comply with the [ReaderPod Constitution](.specify/memory/constitution.md) and [Architecture Governance](docs/architecture/governance.md).

**Project skills:** Load only the task-relevant [pinned skills](.agents/skills/README.md). Treat their commands as examples, not authority to access secrets, send feedback, change tools or dependencies, or bypass ReaderPod’s local test scope and protected CI/release gates. Use this repo’s existing Django API and pinned Wrangler conventions; do not migrate or redeploy because an upstream skill suggests it.

## 1. Product Positioning & Non-Negotiable Boundaries

- **Two-Layer Personal Knowledge Library Positioning, Primary Navigation IA & Canonical Naming**: ReaderPod is a **personal reading and knowledge library** ([Issue #1](https://github.com/alexj11324/readerPod/issues/1)) organized into two layers:
  - **Layer 1 — Product Category (Personal Reading & Knowledge Library)** & **Strict 4-Entrypoint Primary Navigation (`Discover · Feeds · Queue · Search`)**: (1) **Discover** — curated global long-form recommendations and editorial discovery; (2) **Feeds** — clean vertical subscription stream for RSS feeds, newsletters, and followed writers with integrated subscription/source management (ONLY Tab 2 changed from `Inbox` -> `Feeds`); (3) **Queue** (anchored in our durable personal reading & knowledge library alongside secondary `Notebook` highlights/notes and `Archive`) — clean vertical reading list where users collect articles, PDFs, X posts/threads, WeChat, YouTube, and podcasts from any app (including iOS Share Sheet and URL import) for offline reading, annotation, and archiving (never duplicating Discover's carousels); and (4) **Search** — native standalone search across Discover, Feeds, Queue, Archive, PDFs, and Notebook. **D6 Backward Compatibility**: Renaming user-facing Tab 2 from `Inbox` to `Feeds` does NOT alter backend/wire API state enum values (`inbox`, `queue`, `archive`) or existing `/v1/*` JSON schemas without a separate versioned contract/ADR.
  - **Layer 2 — Built-in In-Reader Superpowers (Inside Content Detail, NOT the Top-Level Category)**: Cross-language reading (`en` -> `zh-Hans` launch pair, language-agnostic architecture: Original / Full Translation / Paragraph-by-Paragraph Bilingual), Original & Translated AI TTS audio, and **Folio** (our grounded AI reading companion — ALWAYS name files, symbols, prompts, and user-facing copy `Folio*` / `Folio`, NEVER legacy `Co-Reader` / `CoReader`). Native DRM-free PDF import/reading is supported in the iOS Library; EPUB remains a P1 supplement (`007`) and MUST NOT block the article-first MVP.
- **Platform Scope (Decided)**: Native **iOS & iPadOS** in a single shared Swift project (`SwiftUI` default + selective `UIKit`/`WebKit`/`TextKit`, restrained Liquid Glass). **macOS** is post-MVP; **Android, Windows, Linux, and standalone Web reader clients** are non-goals. NEVER introduce Flutter, React Native, or KMP.
- **Backend & Cloud (Decided — `ADR-0001` & `ADR-0004`)**: Python + Django + Django Ninja REST API, **PlanetScale for Postgres** primary relational database (`org: alexjiang20232024`, `db: readerpod`, `branch: main`, `gcp-us-east4`), and **Cloudflare-first** runtime/edge/storage infrastructure (CF Workers entrypoint `readerpod-edge-gateway`, CF Containers `DjangoBackendContainer` + `RssHubContainer`, R2 `readerpod-content`, Queues, Workflows, Cron Triggers, AI Gateway). **Zero AWS services** (no EC2, ECS, Lambda, S3, RDS, ElastiCache). Do NOT force Django ORM onto D1/SQLite (`django-cf`) or disable Django async safety/transactions.
- **Cloudflare CLI (`wrangler`) vs. PlanetScale CLI (`pscale`) Boundary (Binding)**: Although Cloudflare and PlanetScale have a strategic billing/Hyperdrive partnership (PlanetScale usage can be billed against Cloudflare startup credits via a one-time `npx wrangler hyperdrive planetscale signature | pscale database create ... --cloudflare-billing @-`), **`wrangler` and the Cloudflare API CANNOT inspect, query, branch, back up, or migrate PlanetScale databases** — Wrangler only manages Cloudflare resources (Workers, Containers, R2, Queues, Workflows, Hyperdrive proxy configs, and Worker secrets such as `DATABASE_URL` injected into `DjangoBackendContainer`). All PlanetScale database inspection and lifecycle management MUST use the **`pscale` CLI** (`pscale sql`, `pscale branch schema`, `pscale inspect`, `pscale insights`, `pscale backup`), and Django ORM/data migrations connect directly to PlanetScale over standard PostgreSQL wire protocol (`DATABASE_URL`). Read-only `pscale` diagnostics are permitted; any production PlanetScale DDL/DML, role change, or branch/config mutation requires explicit human approval with a named Change ID and rollback plan (PlanetScale Change Gate).
- **Content Format & Extraction Pipeline (Decided — `ADR-0019` & `ADR-0033`)**: Single-fetch Cloudflare Workers HTML extraction (`defuddle/full` primary + `@mozilla/readability` Tier-2 fallback, or verified direct `text/markdown`) → Defuddle official Markdown converter (`createMarkdownContent`) → authoritative R2 UTF-8 Markdown (`content_format: "markdown_v1"`) + minimal structured sidecar (stable `locator_id`, UTF-16 `md_start`/`md_end` & `rich_spans`, structured media/embed metadata — **never** maintain two competing authoritative body formats long-term). Parse Markdown exclusively via mature MIT/Apache-2.0 AST parsers (`markdown-it` in Edge, `markdown-it-py` in Django, `swift-markdown` in `ReaderPodCore`), locked by `evals/markdown-v1-conformance.json`; NEVER hand-roll regex body converters or parse Markdown inside SwiftUI `body`/scroll/TTS hot paths.
- **Unverified Candidates**: Google Agent Search/Ranking/Media Recommendations and STT/TTS/translation/LLM providers remain subject to ADR + cost-governance verification (`ADR-0006`). (iOS local persistence GRDB.swift is decided in `ADR-0003`; managed PostgreSQL host PlanetScale for Postgres is decided in `ADR-0004`.) Never hardcode or assume credits cover unverified providers without an ADR + verification spike.
- **Privacy & Copyright**: Never bypass paywalls, share credentials, or leak Zone B/C private content into Zone A public discovery.
- **Discover Eligibility and Source Decisions (binding)**: Maintain one authoritative, durable Discover eligibility pool. All still-qualified successfully processed work, historical or new, enters it; no per-day, per-source, age, or global quota and no truncation of the eligible catalog. Work budgets, pagination, and response sizes may bound individual operations, but unprocessed work must remain resumable and not disappear. Ranking, diversity rules, and page limits affect display only. The owner-approved Discover paywall list is the only whole-domain **editorial eligibility** list; do not use legacy or alias lists as shadow eligibility rules. This is not a change to outbound security (including SSRF and administrative extraction safety controls), provider authorization, or ordinary per-feed/per-item availability and rights checks. Do not repurpose those controls as undocumented editorial exclusions. For any proposed list change, deny the first attempt and require a subsequent explicit written owner approval for the exact same change. Store the approval wording privately and a non-sensitive audit reference with the policy revision; never publish private approval text or permit agent self-approval.

## 2. Spec Kit Version & Official SDD Workflow

ReaderPod uses official **GitHub Spec Kit `v1.4.8`** (MIT License) as an engineering-only workflow tool (NOT a runtime dependency).

- **Reproducible Init Command**:
  ```bash
  uvx --from git+https://github.com/github/spec-kit.git@v1.4.8 \
    specify init --here --force --non-interactive --integration agy --script sh
  ```
- **Official Coding Agent Skill Syntax** (installed in `.agents/skills/speckit-*`):
  > **IMPORTANT**: `/speckit-*` commands are **coding-agent skills / slash commands**, NEVER shell commands. Do not run `/speckit-specify` in bash/zsh.

### Formal Feature Lifecycle (Required for All Features)
1. `/speckit-constitution` — Project-level principles (`.specify/memory/constitution.md`; update only via formal amendment).
2. `/speckit-specify` — Create `specs/###-feature-name/spec.md` (user stories, acceptance scenarios, non-goals, failure paths, measurable success criteria).
3. `/speckit-clarify` — Resolve critical ambiguities and record answers in `spec.md` §Clarifications before design.
4. `/speckit-plan` — Produce `plan.md`, `research.md`, `data-model.md`, and `contracts/` after passing the Constitution Check.
5. `/speckit-checklist` — Generate/review `checklists/requirements.md` to validate requirements quality.
6. `/speckit-tasks` — Generate phased, user-story-sliced `tasks.md`.
7. `/speckit-analyze` — Run cross-artifact consistency & traceability verification (`analysis-report.md`).
8. `/speckit-implement` — Implement code and tests strictly aligned with `spec.md`, `plan.md`, `contracts/`, and `tasks.md`.
9. `/speckit-converge` — Re-verify implementation against spec and close any remaining gaps.

### Spec-First Change Rule
When product or technical requirements change, **update `spec.md` and acceptance criteria FIRST**, then update `plan.md`, `contracts/`, `tasks.md`, and finally code.

## 3. Repository Layout

```text
.
├── .agents/skills/speckit-*     # Official Spec Kit v1.4.8 agent skills (agy integration)
├── .specify/
│   ├── memory/constitution.md   # Binding project constitution (v1.2.1)
│   ├── scripts/bash/            # Spec Kit helper scripts (resolve-template, create-new-feature, etc.)
│   ├── templates/               # Official spec/plan/tasks/checklist/constitution templates
│   └── integration.json         # Pinned integration state (agy, v1.4.8)
├── docs/
│   ├── architecture/governance.md  # Module ownership, contracts, migrations, privacy zones
│   └── adr/                     # Architecture Decision Records (0000-template, 0001, 0002, ...)
├── specs/
│   ├── ROADMAP.md               # Issue #1 breakdown into 7 verifiable specs (001–007)
│   └── 001-article-import-and-library/  # End-to-end P0 SDD walkthrough artifacts
├── .github/
│   ├── pull_request_template.md # PR governance & evidence checklist
│   └── workflows/sdd-governance-check.yml  # Lightweight SDD & hygiene CI gate
├── AGENTS.md                    # This file
└── README.md                    # Product overview and links to developer documentation
```

## 4. How to Start a New Feature

1. Check `specs/ROADMAP.md` for feature priority, dependencies, and open ADRs.
2. **Dedicated Git Worktree & Single-Task Branch (MANDATORY)**: Every new feature, bugfix, or independent task MUST start in its own isolated `git worktree` and dedicated branch created from `origin/main`:
   ```bash
   git fetch origin main
   git worktree add -b <type>/<short-topic> <worktree-path> origin/main
   ```
   - **Xcode worktree builds (binding):** Use `scripts/readerpod-xcodebuild.sh` for local ReaderPod Xcode builds. Keep `DerivedData/` inside the current worktree; share only the per-user Xcode CAS using native Swift/Clang prefix mappings, including the worktree root. See [build and cache verification](docs/architecture/xcode-worktree-cache.md).
   - **One task = one worktree = one branch = one PR.** Never mix unrelated tasks in the same branch or worktree, never push unrelated fixes onto another open PR's branch, and never share a working tree across concurrent agents/sessions.
   - Remove the temporary worktree (`git worktree remove <worktree-path>`) once its PR is merged.
3. Run the formal SDD flow via your coding agent starting with `/speckit-specify`, followed by `/speckit-clarify` -> `/speckit-plan` -> `/speckit-checklist` -> `/speckit-tasks` -> `/speckit-analyze`.
4. Complete any required Phase 0 spikes and ADRs in `docs/adr/` before `/speckit-implement`.
5. Execute `verification-plan.md` locally on real iOS/iPadOS simulators/devices and staging/local backend before opening a PR.

## 5. Lightweight Track (Docs & Small Fixes)

Pure documentation edits, typo fixes, dependency bumps without behavior changes, or isolated single-module bug fixes that do **not** change API contracts, database schemas, privacy boundaries, or user-facing workflows MAY skip full `spec.md`/`plan.md` authoring. They MUST still:
- Declare the **Lightweight Track** in the PR template with a brief rationale.
- Include targeted regression tests or real verification evidence.
- Pass all repository hygiene and CI checks.

## 6. Non-Skippable Quality Gates

1. **Constitution & ADR Compliance**: Zero AWS, zero cross-platform UI frameworks, zero paywall bypassing, and clear separation of decided baseline vs. unverified candidates.
2. **Worktree & Branch Isolation (MANDATORY)**: Every new feature, bugfix, or independent doc/infra change MUST be developed in its own dedicated `git worktree` + dedicated branch off `origin/main` (see §4). Working on unrelated tasks in the same branch or pushing unrelated commits to another open PR's branch is forbidden.
3. **Traceability**: Every feature PR links to `specs/###-*/spec.md`, `plan.md`, `tasks.md`, and `verification-plan.md` (or declares Lightweight Track).
4. **Local Real Acceptance Before CI**: For UI/E2E features, verify on real iPhone & iPad simulators/devices with real English long-form articles, failure paths, and screenshots/recordings. Compile-only or mock screenshots never substitute for real acceptance.
5. **Repository Hygiene**: Never commit secrets, `.env` files, local caches, or hardcoded local machine paths (`/Users/...`, `/home/...`).
6. **Non-Interactive Commands**: All shell commands executed by agents MUST be 100% non-interactive (no PTY prompts).
7. **Simulator Inspection & Figma 1:1 Visual Audit Discipline (MANDATORY)**:
   - **Zero Kill-and-Restart Loops**: NEVER run `xcrun simctl terminate` + `xcrun simctl launch` in a loop to capture multiple screens. Launch `app.readerpod.ios` **once**, then switch screens in-process on the live running app via `scripts/sim-capture.sh <udid> <out_dir> <screens...>` (Darwin notification `app.readerpod.debug.navigate` — zero alerts, zero restarts). Only terminate/relaunch after a fresh `xcodebuild` binary install.
   - **Full Figma 1:1 Coverage (Never Subset-Audit)**: Visual parity audits MUST enumerate **all pages** in Figma (`JS5EViwJvH8J0uUVNWff23`, including Profile sub-screens `06A`/`06B`/`06C`/`06D`/`06E`, `04B`, `02A–02C`, `03A–03F`, `05`), fetch the actual Figma PNG via `figma_figma:get_screenshot`, and inspect side-by-side against live Simulator PNGs. Never report PASS from a partial screen subset or memory.
   - **Real Content First**: Never leave hardcoded fake/placeholder articles as the primary user-visible demo when real extracted articles from the live backend/feed can be displayed.
8. **Explicit Owner Command Gate for App Store Review Submissions & Cancellations (BINDING — ZERO EXCEPTIONS)**: Coding agents MUST NEVER autonomously submit a build to App Store Review, cancel/withdraw an active App Store Review submission, or mutate App Store release state (see D7 below). Every submit or cancel command MUST be explicitly issued in person by the repo owner for that exact action.
9. **Swarm Delegation & Mandatory Independent Blind Pre-PR Review Gate (BINDING — ZERO EXCEPTIONS)**: Delegate implementation, bugfixes, refactors, and doc/infra changes to dedicated Swarm/subagent workers in isolated worktrees (coordinator coordinates, verifies, and gates rather than coding directly). Implementing authors MUST NOT push or open a PR (`gh pr create`) directly; commit locally and hand off to a separate, fresh Blind Reviewer agent (clean context, zero shared author conversation history) that audits the full `git diff`, real test runs, and (for UI changes) actual Simulator screenshots for an explicit binary `PASS` or `FAIL` verdict. On `FAIL`, fix every cited defect and submit for Blind Re-Review; push and open a PR (`gh pr create`) ONLY after an explicit `PASS` (see D7 below).

## 7. Permanent Big-Tech Anti-Regression & UI Craft Engineering Standards (Binding)

Every coding agent, subagent, and contributor MUST follow these 10-domain standards (full audit and roadmap in [docs/architecture/big-tech-qa-and-anti-regression-audit.md](docs/architecture/big-tech-qa-and-anti-regression-audit.md)):

1. **D1 — iOS Runtime Stability, Concurrency & Performance**: Maintain Swift 6 strict concurrency (`complete`, warnings-as-errors) with zero `nonisolated(unsafe)` data races. Run Thread Sanitizer (`--sanitize=thread`) on `ReaderPodCore` tests, preserve `MetricKit` crash/hang/OOM telemetry, keep launch/scroll-hitch/retain-cycle budgets green, and verify zero `.ips` crash deltas on physical devices when modifying runtime/UI code.
2. **D2 — UI, Visual, Accessibility & Multi-Form-Factor Regression**: All UI tests MUST be deterministic (zero `sleep()`, stable `accessibilityIdentifier`s decoupled from localized copy) and invoke `XCUIApplication.performAccessibilityAudit()`. Verify Light/Dark, Dynamic Type (`Default` + `AX3`), `iPhone` + `iPad`, and `en` + `zh-Hans` without breaking layout or truncation.
3. **D3 — Local Persistence, Caching & Migration Safety**: Keep `UserDefaults` strictly for tiny scalar preferences (< 64 KB total). Persist translations, author profiles, subscriptions, annotations, and media caches in GRDB or bounded, TTL/LRU-capped disk caches. Guard GRDB schema changes with forward migration tests (`v1 → vN`) and App Group WAL concurrency safety for `ShareExtension`.
4. **D4 — Content Extraction, Author Enrichment & Media Pipeline**: Protect parser fidelity with the hermetic L1 Golden HTML corpus, L2 runtime `quality_signals` + PostHog drop telemetry, and L3 live synthetic canaries (`canary.ts` + `scripts/synthetic-canary.sh`). Never bypass publisher paywalls or drop media/structure silently.
5. **D5 — AI / LLM Evals, Prompt Regression & Rendering**: Externalize and version prompts; gate prompt, model, or AI-handler changes with the offline Golden Prompt Eval suite (schema validity, locator grounding, non-refusal, latency/token ceilings) and CJK/Markdown normalization tests.
6. **D6 — Client–Server API Contracts & Failure Resilience**: Never introduce breaking field renames across Django Ninja or Cloudflare Workers `/v1/*` routes; keep OpenAPI/Edge schemas and Swift DTOs locked via contract checks. Route all iOS HTTP traffic through `ResilientHTTPClient` / `ReaderPodAPIClient` (never bare `URLSession.shared` bypasses) with timeouts, jittered `5xx`/`429` retries, circuit breaking, and Edge rate limiting (`429 Retry-After`) + fail-closed auth.
7. **D7 — Release Engineering, Feature Flags, CI/CD & Post-Incident Guard Loop**:
   - **Direct full replacement during pre-launch testing (binding):** Publish Worker and Django through the existing Cloudflare application with the official CLI, without a separate canary or traffic warm-up gate. After publishing, use existing monitors or authorized readbacks to record the live version and verify the behavior the change was intended to fix. Missing production evidence cannot block an ordinary protected merge or deployment; mark the outcome unverified. Report CI passed, deployed, and verified as distinct states. If post-deploy verification confirms a regression, restore the last known-good release through the authorized rollback path; do not reinstate a pre-deploy receipt requirement. A publishing error is still a failure. This does not authorize production schema mutations, local deployment, or changes to provider or content permissions.
   - **CI-only production deployment (binding):** A protected ReaderPod backend merge to `main` automatically publishes the intended backend once from `.github/workflows/backend-ci.yml` after `Backend CI Gate` succeeds. No local deploys, alternate ordinary publishers, separate approvals, signed proofs, or pre-/post-deploy smoke gates. The existing required PR checks still apply. If committed migration files differ from `APPLIED_MIGRATION_SOURCE`, the existing backend CI classifies that push as a separate schema release. Apply it only through the existing approved PlanetScale Change ID process, then update the applied baseline under the normal protected merge. This rule also covers later code merges until that migration is applied.
   - **Explicit Owner Command Gate for App Store Review Submissions & Cancellations (BINDING — ZERO EXCEPTIONS):** Coding agents MUST NEVER autonomously submit a build/version to App Store Review (`asc review submit`, `asc publish appstore --submit`, App Store Connect API, or Web UI), MUST NEVER autonomously cancel/withdraw/developer-reject an active App Store Review submission (`asc submit cancel`, etc.), and MUST NEVER mutate App Store release state (auto/manual/phased release changes or release execution) without an explicit, fresh personal command from the repo owner for that exact action. Even if a bug or regression is discovered while a version is already in Apple's review queue, report the finding immediately and wait for the owner's explicit decision — never forfeit a review queue slot on the owner's behalf. Running read-only `asc` checks, building/validating archives, or uploading a TestFlight build when explicitly requested does NOT authorize submitting to App Store Review or cancelling an existing submission; every submit or cancel action requires its own explicit owner command.
   - **Swarm Delegation & Mandatory Independent Blind Pre-PR Review Gate (BINDING — ZERO EXCEPTIONS):**
     - **Dedicated Worker Execution**: Implementation, bugfixes, refactors, and doc/infra changes MUST be delegated to dedicated Swarm / subagent workers operating in isolated `git worktree` branches; the coordinator coordinates, verifies, and gates rather than coding directly.
     - **ZERO Direct PR Submission by Authors**: An implementing worker MUST NOT push (`git push`) or open a PR (`gh pr create`) immediately after finishing its edits. Commit cleanly on the task branch and hand off the worktree path, commit hash, and verification results for blind review.
     - **Mandatory Independent Blind Review Before PR Creation**: Before ANY PR is opened, a **separate, fresh Blind Reviewer agent** (clean context, NOT the author, zero shared author conversation history — never forked from the author) MUST independently audit the worktree's full `git diff` against `origin/main` (plus `git status`), verify real test runs and (for UI changes) actual Simulator screenshots with zero visual/network/copy defects, and return an explicit binary `PASS` or `FAIL` verdict.
     - **Fail-Closed Blind Re-Review Loop**: On `FAIL`, the author worker fixes every cited defect, re-runs verification, commits the updates, and submits for a fresh Blind Re-Review; never self-certify fixes or skip re-review.
     - **Explicit `PASS` Unlock Only**: **ONLY after the independent Blind Reviewer returns an explicit `PASS` verdict** may the branch be pushed and a PR opened via `gh pr create`.
   - **Enterprise CI & Docs-Only Fast-Skip Discipline**: Pure documentation PRs (`**/*.md`, `docs/**`, `specs/**`, `.github/**/*.md`, `LICENSE*`) MUST skip heavy code builds, `macos-26` runners, SwiftLint, Postgres/Django tests, `npm ci`, and deploys via the **Always-Reporting Path-Filter Gate** pattern (never add top-level `on.pull_request.paths` or `paths-ignore` to workflows that own Required Status Checks, or GitHub Ruleset/Mergify checks will hang in Pending). Every workflow MUST declare least-privilege top-level `permissions: contents: read`, explicit `timeout-minutes` per job, PR `concurrency.cancel-in-progress`, Node 24 native actions, and zero non-`main` branches in production deploy triggers. Guard all CI changes with `bash scripts/ci-governance-guard.sh`.
   - Keep `ios/Config/{Debug,Staging,Release}.xcconfig` strictly isolated — NEVER leak `pk_test_*` keys or `preview.workers.dev` URLs into `Release`.
   - **High-risk feature exposure:** Follow [ADR-0564](docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md). Keep ordinary automatic deployment; separate high-risk feature activation with the existing approved flag provider (PostHog where already used) and safe defaults, not a second release pipeline.
   - **Production Database Migration & Storage Parity Gates (Big-Tech Expand-and-Contract Discipline)**:
     - **Zero Silent Schema Drift**: Every Django migration merged to `main` MUST follow backward-compatible **Expand-and-Contract** rules (additive columns nullable or with fast Postgres 11+ metadata defaults; never drop/rename live columns in the same release as code changes; lock-safe index creation). Static migration safety linting (`scripts/django-migration-safety-guard.py`) runs in PR CI and pre-deploy gates.
     - **Operational health (not a release gate):** A shallow Worker response does not prove that Django, PostgreSQL and R2 are healthy. Use existing independent observability when investigating; never silently fall back to ephemeral R2 in production.
     - **Dedicated Migration Step (Never Blindly Inside Multi-Instance Gunicorn Workers)**: Production schema migrations MUST execute as an explicit, single-flight, advisory-locked pre-deploy/release step (or explicitly approved PlanetScale Change Gate runbook) BEFORE traffic shifts to new container code, and `migrate_content_markdown --apply` MUST fail closed on PostgreSQL unless real R2 S3 credentials (`CLOUDFLARE_R2_ENDPOINT`, `CLOUDFLARE_R2_ACCESS_KEY_ID`, `CLOUDFLARE_R2_SECRET_ACCESS_KEY`) are active.
   - **Mandatory Post-Incident → Permanent Guard Loop**: Every bugfix or regression resolution MUST add a permanent automated guard (unit test, golden HTML/prompt fixture, contract test, snapshot test, or `scripts/ios-architecture-guard.sh` rule) so the same bug class can never recur.
   - **Test observable behavior.** Give each bug fix a failing example and a property over relevant input variations. Prefer the delivered text, saved state, visible geometry or other observable result. Use precise equality for a documented constant, preserved data or a wire format. Avoid comparing two implementation details or matching source text when a behavioral check is possible. Keep platform and configuration checks distinct from product tests.
   - **Check affected tests before opening a PR.** Search the existing tests for changed public properties and run the affected cases, including old ones. For Swift run `python3 scripts/reader-test-impact.py --base origin/main`. On a Mac add `--destination 'platform=iOS Simulator,name=iPhone 17'` or an available destination. Inspect indirect callers too. The full suites remain required. See [reader regression checks](docs/testing/reader-regressions.md).
   - **Keep acceptance changes reviewable.** When retiring an expectation, replace its coverage and explain the reader-visible change in the PR. Never remove, skip, weaken or re-record a failing check simply to get a passing run. Intentional baseline updates require explicit recording and separate before and after evidence.
   - **Keep [historical checks](docs/testing/historical-properties.md) traceable.** If you move, rename or replace a linked check, update its references and run `python3 scripts/verify-regression-history.py --strict-labels` with full Git history. Confirm the replacement still catches the original failure or protects the deliberately revised requirement.
8. **D8 — UI Craft, Apple iOS 26 HIG Compliance & Anti-AI-Slop Gates**:
   - Use canonical `DesignTokens` for colors, typography, spacing (4pt/8pt grid), and radii — zero new raw `Color(red:/#)` literals or unscaled `.font(.system(size:))` outside tokens.
   - Enforce strict iOS 26 Liquid Glass layer segregation: `.readerPodGlass*` is reserved for **floating navigation & control chrome only** — NEVER on content-layer cards, list rows, or document bodies — and MUST honor `accessibilityReduceTransparency`.
   - Zero AI slop (no redundant inline `Copy`/`Retry` pill clusters, clunky inline status banners, or nested cards-in-cards). UI changes require an **independent visual critique** against Figma (`JS5EViwJvH8J0uUVNWff23`) — never self-approved.
9. **D9 — Zero Hardcoded Site/Publisher Whitelists (Signal-Driven, Fail-Closed & SSOT Discipline)**:
   - **Never fix web-scale bugs by growing hardcoded publication lists or CSS-class whitelists** (e.g. `MULTI_AUTHOR_HOSTS`, `HERO_CONTAINER_RE`, `SOCIAL_ONLY_CARD_DOMAINS`, per-publisher aspect ratios, or single-site CDN hacks). Anything that breaks on the 47th newspaper or a React/Tailwind site with hashed class names is an architectural bug, not a missing entry in a list.
   - **Mandatory 3-Step Engineering Hierarchy**:
     1. **Signal-Driven Inference First**: Classify sites and media using real web signals (DOM presence & noise-ancestor exclusion, `<picture><source srcset>` descriptors, Schema.org `NewsMediaOrganization`/`Person` JSON-LD, RSS/Atom author cardinality, HTTP byte-header dimension probing, opaque media-hash matching).
     2. **Fail-Closed Defaults Always**: When ownership or metadata is unknown/loading, fail safe — NEVER guess `https://<domain>/feed` on the client, NEVER match articles by `sourceDomain` when explicit bylines conflict, and NEVER fall back to a publication's favicon for an unverified individual writer.
     3. **Explicit Boundary Between Sanctioned Registries vs. Banned Logic Heuristics**:
        - *Sanctioned Registries (must remain Single Source of Truth + parity-tested)*: legal/copyright paywall compliance (`KNOWN_PAYWALLED_DOMAINS` / `PAYWALL_ALLOWLIST_DOMAINS`), compiled `.xcassets` brand icon manifests (`SourceFaviconView.bundledBrandMap`), editorial seed catalogs, and third-party API/protocol adapters (`x.com`, `youtube.com`, `podcasts.apple.com`, `mp.weixin.qq.com`).
        - *Banned Heuristics (blocked in CI by Rule 53 in `scripts/ios-architecture-guard.sh` and `infra/workers/__tests__/architecture-guard.test.mjs`)*: hardcoded newspaper/magazine multi-author lists, CSS-class hero whitelists, social-card domain blacklists, per-publisher geometry guesses, and duplicate copies of any sanctioned registry.
10. **D10 — Native First / OSS Second & Apple Official Diagnostic Gate Discipline (`ADR-0031`, `#29`, `#31`)**:
    - **Strict Evaluation Order**: Whenever adding or rewriting text layout, annotations, selection, search, navigation, animations, file/archive parsing, compression, or image caching/decoding capabilities on Apple platforms, evaluate in order: (1) Apple official public SDK (`iOS 18.0+`, progressive `iOS 26+` enhancements behind `#available` with clean iOS 18 fallbacks), (2) mature permissively licensed OSS (MIT/BSD/Apache-2.0 — zero GPL/AGPL copying, zero unapproved LGPL), (3) existing ReaderPod Edge/Backend SSOT services (`defuddle/full`, `feedsmith`, `postal-mime`), (4) custom implementation ONLY with documented gap evidence, owner, and ISO expiry date in `docs/governance/native-first-oss-inventory.md` / `code-architecture-rule-registry.json` (zero wildcard suppressions).
    - **Anti-Dogmatism**: Do NOT hand-roll duplicate ZIP/EPUB, RSS/Atom XML, MIME, or HTML→Markdown parsers for "zero-dependency" purity, and do NOT blindly rewrite proven high-value dependencies (`GRDB.swift`, `MarkdownUI`, `ClerkKit`, `RevenueCat`, `PostHog`, native `AudioToolbox` streaming MP3).
    - **Versioned Apple Diagnostics & Honest Status Reporting**: Keep `docs/governance/apple-diagnostics-gate-registry.json`, `docs/governance/code-architecture-rule-registry.json`, and committed `ios/TestPlans/*.xctestplan` (`FastCore`, `RuntimeAPI`, `ASan`, `TSan`, `UBSan`, `ReleasePerformance`, `DiagnosticDeep`) wired via `ios/project.yml`. Keep ASan and TSan strictly separate (TSan is 64-bit Simulator/macOS ONLY, never physical iPhone hardware), never mix sanitizers with Release performance baselines, never mask runtime/MTC/TPC/sanitizer faults with test retries, and report `BLOCKED` / `NOT_APPLICABLE` honestly (never fake `PASS` on Linux or for post-MVP macOS App UI).

### Mandatory Verification Commands Before Declaring Done

Run every command applicable to the domains you touched (all non-interactive) and report concrete pass/fail output:

```bash
# Enterprise CI workflow, Ruleset & Mergify governance guard
bash scripts/ci-governance-guard.sh
ruby scripts/__tests__/test_ci_queue_rules.rb

# iOS static architecture, Swift AST, HIG, Native-First & Anti-AI-Slop guard (69 rules)
bash scripts/ios-architecture-guard.sh

# Supply-chain, lockfile, copyleft license, xcconfig & PrivacyInfo guard
bash scripts/supply-chain-and-release-guard.sh

# Gate C positive/negative guard proof suite & 100% rule registry parity
node scripts/test-gate-c-guards.mjs

# Gate A Apple Diagnostics registry, Test Plans & 14 fail-closed negative self-tests
bash scripts/verify-apple-gates.sh --validate-only && bash scripts/verify-apple-gates.sh --self-test

# ADR Issue-binding & index check
bash scripts/adr-governance-check.sh

# Swift 6 concurrency & data-race verification (Thread Sanitizer)
swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread

# L1 Golden HTML extraction regression gate
bash scripts/extraction-regression-gate.sh

# Client-Server OpenAPI, Edge schema & Swift DTO contract check
bash scripts/contract-check.sh

# Offline Golden Prompt AI eval gate
node scripts/ai-eval-gate.mjs

# L3 Live synthetic canary (required for extraction/media/edge changes)
bash scripts/synthetic-canary.sh

# Physical iOS device build, launch soak & .ips crash-delta check (when device connected)
bash scripts/ios-device-smoke.sh

# Check release decisions with offline fixtures. Live statistics never gate a PR.
python3 scripts/__tests__/test_release_crash_gate.py

# Check stability before TestFlight or App Store promotion. A manual unsigned
# build marked NOT_MEASURED supplies no evidence for the 99.8% requirement.
bash scripts/release-crash-gate.sh
```
