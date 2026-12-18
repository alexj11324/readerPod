# AGENTS.md — ReaderPod Engineering & SDD Guide

This file is the primary runtime instruction manual for coding agents working in `readerPod`. All work MUST comply with the [ReaderPod Constitution](.specify/memory/constitution.md) and [Architecture Governance](docs/architecture/governance.md).

## 1. Product Positioning & Non-Negotiable Boundaries

- **Matter-First & Canonical Naming**: ReaderPod is a Matter-first global content discovery, cross-language reading (`en` -> `zh-Hans` launch pair, language-agnostic architecture), AI TTS, and **Folio** (our built-in AI reading assistant — ALWAYS name files, symbols, prompts, and user-facing copy `Folio*` / `Folio`, NEVER legacy `Co-Reader` / `CoReader`) product ([Issue #1](https://github.com/alexj11324/readerPod/issues/1)). EPUB is a P1 supplement and MUST NOT block the article-first MVP.
- **Platform Scope (Decided)**: Native **iOS & iPadOS** in a single shared Swift project (`SwiftUI` default + selective `UIKit`/`WebKit`/`TextKit`, restrained Liquid Glass). **macOS** is post-MVP; **Android, Windows, Linux, and standalone Web reader clients** are non-goals. NEVER introduce Flutter, React Native, or KMP.
- **Backend & Cloud (Decided — `ADR-0001` & `ADR-0004`)**: Python + Django + Django Ninja REST API, **PlanetScale for Postgres** primary relational database (`org: alexjiang20232024`, `db: readerpod`, `branch: main`, `gcp-us-east4`), and **Cloudflare-first** runtime/edge/storage infrastructure (CF Workers entrypoint `readerpod-edge-gateway`, CF Containers `DjangoBackendContainer` + `RssHubContainer`, R2 `readerpod-content`, Queues, Workflows, Cron Triggers, AI Gateway). **Zero AWS services** (no EC2, ECS, Lambda, S3, RDS, ElastiCache). Do NOT force Django ORM onto D1/SQLite (`django-cf`) or disable Django async safety/transactions.
- **Cloudflare CLI (`wrangler`) vs. PlanetScale CLI (`pscale`) Boundary (Binding)**: Although Cloudflare and PlanetScale have a strategic billing/Hyperdrive partnership (PlanetScale usage can be billed against Cloudflare startup credits via a one-time `npx wrangler hyperdrive planetscale signature | pscale database create ... --cloudflare-billing @-`), **`wrangler` and the Cloudflare API CANNOT inspect, query, branch, back up, or migrate PlanetScale databases** — Wrangler only manages Cloudflare resources (Workers, Containers, R2, Queues, Workflows, Hyperdrive proxy configs, and Worker secrets such as `DATABASE_URL` injected into `DjangoBackendContainer`). All PlanetScale database inspection and lifecycle management MUST use the **`pscale` CLI** (`pscale sql`, `pscale branch schema`, `pscale inspect`, `pscale insights`, `pscale backup`), and Django ORM/data migrations connect directly to PlanetScale over standard PostgreSQL wire protocol (`DATABASE_URL`). Read-only `pscale` diagnostics are permitted; any production PlanetScale DDL/DML, role change, or branch/config mutation requires explicit human approval with a named Change ID and rollback plan (PlanetScale Change Gate).
- **Content Format & Extraction Pipeline (Decided — `ADR-0019` & `ADR-0033`)**: Single-fetch Cloudflare Workers HTML extraction (`defuddle/full` primary + `@mozilla/readability` Tier-2 fallback, or verified direct `text/markdown`) → Defuddle official Markdown converter (`createMarkdownContent`) → authoritative R2 UTF-8 Markdown (`content_format: "markdown_v1"`) + minimal structured sidecar (stable `locator_id`, UTF-16 `md_start`/`md_end` & `rich_spans`, structured media/embed metadata — **never** maintain two competing authoritative body formats long-term). Parse Markdown exclusively via mature MIT/Apache-2.0 AST parsers (`markdown-it` in Edge, `markdown-it-py` in Django, `swift-markdown` in `ReaderPodCore`), locked by `evals/markdown-v1-conformance.json`; NEVER hand-roll regex body converters or parse Markdown inside SwiftUI `body`/scroll/TTS hot paths.
- **Unverified Candidates**: Google Agent Search/Ranking/Media Recommendations and STT/TTS/translation/LLM providers remain subject to ADR + cost-governance verification (`ADR-0006`). (iOS local persistence GRDB.swift is decided in `ADR-0003`; managed PostgreSQL host PlanetScale for Postgres is decided in `ADR-0004`.) Never hardcode or assume credits cover unverified providers without an ADR + verification spike.
- **Privacy & Copyright**: Never bypass paywalls, share credentials, or leak Zone B/C private content into Zone A public discovery.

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
│   ├── memory/constitution.md   # Binding project constitution (v1.0.0)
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
└── README.md                    # Project overview & reproducible Spec Kit setup
```

## 4. How to Start a New Feature

1. Check `specs/ROADMAP.md` for feature priority, dependencies, and open ADRs.
2. **Dedicated Git Worktree & Single-Task Branch (MANDATORY)**: Every new feature, bugfix, or independent task MUST start in its own isolated `git worktree` and dedicated branch created from `origin/main`:
   ```bash
   git fetch origin main
   git worktree add -b <type>/<short-topic> <worktree-path> origin/main
   ```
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

## 7. Permanent Big-Tech Anti-Regression & UI Craft Engineering Standards (Binding)

Every coding agent, subagent, and contributor MUST follow these 9-domain standards (full audit and roadmap in [docs/architecture/big-tech-qa-and-anti-regression-audit.md](docs/architecture/big-tech-qa-and-anti-regression-audit.md)):

1. **D1 — iOS Runtime Stability, Concurrency & Performance**: Maintain Swift 6 strict concurrency (`complete`, warnings-as-errors) with zero `nonisolated(unsafe)` data races. Run Thread Sanitizer (`--sanitize=thread`) on `ReaderPodCore` tests, preserve `MetricKit` crash/hang/OOM telemetry, keep launch/scroll-hitch/retain-cycle budgets green, and verify zero `.ips` crash deltas on physical devices when modifying runtime/UI code.
2. **D2 — UI, Visual, Accessibility & Multi-Form-Factor Regression**: All UI tests MUST be deterministic (zero `sleep()`, stable `accessibilityIdentifier`s decoupled from localized copy) and invoke `XCUIApplication.performAccessibilityAudit()`. Verify Light/Dark, Dynamic Type (`Default` + `AX3`), `iPhone` + `iPad`, and `en` + `zh-Hans` without breaking layout or truncation.
3. **D3 — Local Persistence, Caching & Migration Safety**: Keep `UserDefaults` strictly for tiny scalar preferences (< 64 KB total). Persist translations, author profiles, subscriptions, annotations, and media caches in GRDB or bounded, TTL/LRU-capped disk caches. Guard GRDB schema changes with forward migration tests (`v1 → vN`) and App Group WAL concurrency safety for `ShareExtension`.
4. **D4 — Content Extraction, Author Enrichment & Media Pipeline**: Protect parser fidelity with the hermetic L1 Golden HTML corpus, L2 runtime `quality_signals` + PostHog drop telemetry, and L3 live synthetic canaries (`canary.ts` + `scripts/synthetic-canary.sh`). Never bypass publisher paywalls or drop media/structure silently.
5. **D5 — AI / LLM Evals, Prompt Regression & Rendering**: Externalize and version prompts; gate prompt, model, or AI-handler changes with the offline Golden Prompt Eval suite (schema validity, locator grounding, non-refusal, latency/token ceilings) and CJK/Markdown normalization tests.
6. **D6 — Client–Server API Contracts & Failure Resilience**: Never introduce breaking field renames across Django Ninja or Cloudflare Workers `/v1/*` routes; keep OpenAPI/Edge schemas and Swift DTOs locked via contract checks. Route all iOS HTTP traffic through `ResilientHTTPClient` / `ReaderPodAPIClient` (never bare `URLSession.shared` bypasses) with timeouts, jittered `5xx`/`429` retries, circuit breaking, and Edge rate limiting (`429 Retry-After`) + fail-closed auth.
7. **D7 — Release Engineering, Feature Flags, CI/CD & Post-Incident Guard Loop**:
   - **CI-Only Production Deployment (Zero Local Laptop Prod Deploys)**: NEVER run `wrangler deploy` directly from a local developer workstation to push uncommitted or unverified changes to production. All Cloudflare Edge Worker and Django Container production rollouts MUST be committed, pushed to GitHub, and executed exclusively via `.github/workflows/deploy-cloudflare.yml` (from `main` only) after passing BOTH pre-deploy gates (`edge-pre-deploy-gate`: `tsc`, Worker security/anti-pattern guard, full Worker tests, L1 Golden Extraction + Edge SSOT + D9 gate, AI eval gate, ADR check; `django-pre-deploy-gate`: `ruff`, `manage.py check/makemigrations --check/migrate --check`, Postgres 16 `pytest`, OpenAPI/Edge contract check) and the post-deploy L3 live synthetic canary (`scripts/synthetic-canary.sh`). Local `wrangler dev` or `wrangler deploy --dry-run` is permitted strictly for local verification.
   - **Enterprise CI & Docs-Only Fast-Skip Discipline**: Pure documentation PRs (`**/*.md`, `docs/**`, `specs/**`, `.github/**/*.md`, `LICENSE*`) MUST skip heavy code builds, `macos-26` runners, SwiftLint, Postgres/Django tests, `npm ci`, and deploys via the **Always-Reporting Path-Filter Gate** pattern (never add top-level `on.pull_request.paths` or `paths-ignore` to workflows that own Required Status Checks, or GitHub Ruleset/Mergify checks will hang in Pending). Every workflow MUST declare least-privilege top-level `permissions: contents: read`, explicit `timeout-minutes` per job, PR `concurrency.cancel-in-progress`, Node 24 native actions, and zero non-`main` branches in production deploy triggers. Guard all CI changes with `bash scripts/ci-governance-guard.sh`.
   - Keep `ios/Config/{Debug,Staging,Release}.xcconfig` strictly isolated — NEVER leak `pk_test_*` keys or `preview.workers.dev` URLs into `Release`.
   - **iOS Release Configuration & Service Ownership** (verify against the live project before each release; do not commit or print key values, signing material, or personal identifiers):
     - **Clerk authentication** — The [ReaderPod Clerk Dashboard](https://dashboard.clerk.com/apps/app_3N8zpQOCFx0T3ecSuuQbXbJIv8c/instances/ins_3NUJH1sR5gQUqisOOfy2nduLlPG) is authoritative. As verified 2026-12-15 UTC, a separate Production instance for `getreaderpod.app` has been created with Native API enabled and the existing iOS bundle registered. Production DNS/certificates and the serving backend issuer pairing must be verified before shipping; no issuer or traffic cutover is implied. Follow [Clerk production deployment](https://clerk.com/docs/guides/development/deployment/production): a production publishable key, registered native app and the serving Worker's issuer/JWKS in [`infra/wrangler.jsonc`](infra/wrangler.jsonc) MUST belong to the same production instance. An `accounts.dev` issuer is not production. Creating a Clerk instance does not migrate users or authorize DNS, credential, issuer, or traffic changes.
     - **RevenueCat subscriptions** — The [ReaderPod iOS app record](https://app.revenuecat.com/projects/8db184ba/apps/appbc5c142863) matches bundle `app.readerpod.ios` and has a public SDK key; the App Store In-App Purchase key was not configured as of 2026-12-15 UTC. [StoreKit 2 setup](https://www.revenuecat.com/docs/service-credentials/itunesconnect-app-specific-shared-secret/in-app-purchase-key-configuration) and purchase, restore, and entitlement evidence are required before shipping paid flows. Free Discover acceptance is separate, not proof that paid flows work.
     - **PostHog** — Use only the ReaderPod [project 797003](https://us.posthog.com/project/797003) client token and US ingestion host `https://us.i.posthog.com` through approved build configuration, respecting app analytics consent. Do not substitute another project or a personal API key.
     - **Signed archive and Apple ownership** — Use [`ios/Config/Release.xcconfig`](ios/Config/Release.xcconfig) and existing authorized Apple Distribution signing on the ReaderPod App Store Connect Account Holder team (126 mailbox). Verify exact source/build ID, app/share IDs `app.readerpod.ios` / `app.readerpod.ios.share`, entitlements, `https://getreaderpod.app/v1` and the intended effective client settings in the actual archive without exposing values. [`ios-release.yml`](.github/workflows/ios-release.yml) currently compiles unsigned and accepts CI placeholders; neither that workflow nor simulator/local container proof constitutes a signed build, TestFlight upload, or production acceptance. No ReaderPod Xcode Cloud workflow was verified. Upload and processing must be confirmed in [ReaderPod App Store Connect](https://appstoreconnect.apple.com/apps/6844244508/distribution). [Internal TestFlight](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/) requires existing scoped app access for the specifically approved recipient; authorization to invite does not authorize new roles/app access or public links. An Apple TestFlight Internal Only upload cannot later be submitted to App Review.
     - **Compatibility and staging** — Verify the exact paired serving Worker/Django versions and schema before signed physical-device acceptance. Health alone is insufficient: use bounded synthetic account-scoped probes of authentication, read suppression, refresh/continuation, and supported rollback. An incompatible pair must fail closed rather than serve a read-blind feed. Use scoped staging/local services for acceptance, never real customer data or a Debug/staging config for a production archive. Keep the production CI, migration and Change ID gates below intact.
   - **Native auth and account continuity** — For production iOS, pair [Clerk native registration](https://clerk.com/docs/ios/getting-started/quickstart) and its live Apple App Site Association record with the app target's actual signed Associated Domains entitlement `webcredentials:clerk.getreaderpod.app`; verified on the server does not mean present in the signed binary/profile. Standard Associated Domains is enabled for the ReaderPod app ID, and an equivalent updated Development profile was verified; Distribution remains a separate gate. Keep the share extension's existing app-group scope; don't add an auth domain to it. The existing [native Sign in with Apple](https://clerk.com/docs/ios/guides/configure/auth-strategies/sign-in-with-apple) is not hosted OAuth and does not require an Apple Services ID/private key by default. For a Clerk issuer transition, do not use email or raw Clerk subject as a durable cross-instance app-owner assertion. Before paid acceptance, require a trusted stable owner/billing-identity receipt and prove same-owner continuity plus unrelated-owner isolation; hold paid flows if binding is unknown. Analytics identity is separately consent-gated and must not join subjects automatically. For native caches/queued operations, verify app-owned facts are safely rehydrated or explicitly held, never blindly rekey an old subject's local data.
   - Wrap risky AI, extraction, and UI capabilities behind **PostHog Feature Flags** kill-switches with fail-safe local defaults so production regressions can be mitigated in < 60s without an App Store hotfix.
   - **Production Database Migration & Storage Parity Gates (Big-Tech Expand-and-Contract Discipline)**:
     - **Zero Silent Schema Drift**: Every Django migration merged to `main` MUST follow backward-compatible **Expand-and-Contract** rules (additive columns nullable or with fast Postgres 11+ metadata defaults; never drop/rename live columns in the same release as code changes; lock-safe index creation). Static migration safety linting (`scripts/django-migration-safety-guard.py`) runs in PR CI and pre-deploy gates.
     - **Deep Post-Deploy Readiness Gate**: Shallow Worker-only `/health` checks are insufficient — `deploy-cloudflare.yml` and `scripts/synthetic-canary.sh` MUST verify the **Django Container -> PlanetScale Postgres -> R2** deep readiness endpoint (`GET /v1/health?deep=1` / `/v1/ops/readiness`) reporting `db_ok: true`, `pending_migrations_count: 0`, and `r2_enabled: true` (never silently falling back to ephemeral `/tmp/readerpod-r2` in production).
     - **Dedicated Migration Step (Never Blindly Inside Multi-Instance Gunicorn Workers)**: Production schema migrations MUST execute as an explicit, single-flight, advisory-locked pre-deploy/release step (or explicitly approved PlanetScale Change Gate runbook) BEFORE traffic shifts to new container code, and `migrate_content_markdown --apply` MUST fail closed on PostgreSQL unless real R2 S3 credentials (`CLOUDFLARE_R2_ENDPOINT`, `CLOUDFLARE_R2_ACCESS_KEY_ID`, `CLOUDFLARE_R2_SECRET_ACCESS_KEY`) are active.
   - **Mandatory Post-Incident → Permanent Guard Loop**: Every bugfix or regression resolution MUST add a permanent automated guard (unit test, golden HTML/prompt fixture, contract test, snapshot test, or `scripts/ios-architecture-guard.sh` rule) so the same bug class can never recur.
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

### Mandatory Verification Commands Before Declaring Done

Run every command applicable to the domains you touched (all non-interactive) and report concrete pass/fail output:

```bash
# Enterprise CI workflow, Ruleset & Mergify governance guard
bash scripts/ci-governance-guard.sh

# iOS static architecture, HIG & Anti-AI-Slop guard (55 rules)
bash scripts/ios-architecture-guard.sh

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

# Release Crash-Free Session Rate gate (before TestFlight / App Store promotion)
bash scripts/release-crash-gate.sh
```
