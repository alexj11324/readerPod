# ReaderPod engineering instructions

Define success and what must stay intact. Choose how to verify and deliver it within the [Constitution](.specify/memory/constitution.md), [architecture governance](docs/architecture/governance.md) and relevant [decisions](docs/adr/README.md). Use only relevant [skills](.agents/skills/README.md). Examples never authorize secret access, feedback, dependency or infrastructure changes, or skipped checks.

## 1. Product boundaries

- ReaderPod is a personal reading and knowledge library anchored by one native Swift project with adaptive SwiftUI layouts for iPhone and iPad, complemented by the first-party **ReaderPod Web App** (`web/`, Cloudflare Workers Static Assets on `app.getreaderpod.app`) and the **Chromium MV3 extension** (`extensions/readerpod-chromium/`, pure OAuth 2.0 PKCE import + non-intrusive open-web `CSS.highlights` highlighting). macOS, Safari/Firefox extensions, Android/Windows/Linux native clients, and cross-platform mobile frameworks (Flutter, React Native, KMP, iOS WebView shells) are out of scope.
- Keep four tabs in order. **Discover** uses editorial carousels, **Feeds** and **Queue** use vertical lists for subscriptions and saved items, and **Search** spans the catalog and library. Notebook and Archive remain secondary. Preserve the wire states `inbox` (Feeds), `queue` and `archive`.
- Translation, original and translated audio, annotations and **Folio** belong in the reader. Name it `Folio` in copy, files, symbols and prompts. Support `en` → `zh-Hans` with language-independent contracts. Preserve offline reading, native DRM-free PDFs and article-first delivery. EPUB is P1.
- Isolate public metadata (Zone A), private libraries (B) and authorized content (C) by user across storage, caches and APIs. Never bypass paywalls, share credentials or expose private data in discovery.

## 2. Discover and publisher rights

Keep [one durable pool](docs/adr/ADR-0291-durable-unbounded-discover-intake.md) of all qualifying historical and new items. No daily, source, age or global cap may truncate it. Bound individual operations, persist resumable work and apply ranking, diversity and pagination only to display.

Only the [owner’s paywall list](docs/adr/ADR-0301-runtime-policy-and-durable-action-audit.md) can exclude domains editorially. Reject and audit the first change attempt. Require subsequent explicit written owner approval for that exact change. Keep the wording private and attach a non-sensitive audit reference to the revision. No self-approval or shadow lists. Independently enforce SSRF protection, administrative extraction safety, provider authorization, availability and per-item rights.

## 3. Architecture

- Use Django Ninja, PlanetScale Postgres and Cloudflare Workers, Containers and R2. No AWS. Preserve Django transactions and async safety. Use pinned Wrangler for Cloudflare, `pscale` for PlanetScale inspection and management, and PostgreSQL connections for Django. Read-only diagnostics are allowed. Production database writes, schema, role, branch or configuration changes require explicit human approval, a named Change ID and rollback plan.
- Fetch once at the edge. Use [Defuddle with Readability fallback](docs/adr/ADR-0019-unified-defuddle-extraction-and-ssot.md) and `createMarkdownContent`, or verified direct Markdown. Keep [R2 UTF-8 markdown_v1](docs/adr/ADR-0033-markdown-first-content-architecture.md) as the sole body with stable `locator_id`, UTF-16 offsets, rich spans and media in the sidecar. Use the existing [conforming](evals/markdown-v1-conformance.json) AST parsers in Edge, Django and Swift. Never convert by regex or parse in SwiftUI, scroll or playback hot paths.
- Verify providers, licenses, costs and credits with a spike and ADR before adoption.

## 4. Work and review

The coordinator delegates each change, including docs and infra, to a dedicated worker. Use one isolated worktree, one branch from fresh `origin/main` and one PR per task. Preserve unrelated work. Remove the worktree after merge.

**Owner-reported defects execute directly.** When the owner reports a bug, performance issue, or visual/UX defect, diagnose the root cause and launch the full fix immediately (isolated worktree, whole-family audit, tests, blind review, PR) without asking permission to proceed — pausing only for explicitly gated owner approvals (§2 paywall list, §3 production DB/infra mutations, §7 App Store/release-state changes) or genuine ambiguous product-design forks.

For features and architecture, follow the [roadmap](specs/ROADMAP.md) and [Spec Kit skills](docs/development.md#standard-feature-lifecycle). Update `spec.md` and acceptance criteria first, then plan, contracts and tasks. Complete required spikes, ADRs and analysis before coding. Verify against the spec and include all [required PR links](.github/pull_request_template.md).

**Blind review before push or PR.** Authors verify locally, commit and hand off worktree, commit and evidence. A fresh independent reviewer without author history checks Git status, the full diff against `origin/main`, actual test runs and any UI changes in live Simulator screenshots for visual, network and copy defects. Require a binary verdict. On `FAIL`, fix every finding, retest, commit and repeat with a fresh reviewer. Only the coordinator may push or open a PR, and only after explicit `PASS`.

## 5. Lightweight Track (Docs & Small Fixes)

Docs, typos, behavior-neutral dependency bumps and isolated single-module fixes may omit the spec and plan if contracts, schemas, privacy and workflows stay unchanged. Declare **Lightweight Track** in the PR with rationale and verification evidence. Hygiene, blind review and applicable CI still apply.

## 6. Evidence and repository hygiene

Run non-interactively. Never commit secrets, `.env`, caches or machine paths. Use real content when available. Before feature PRs, run the verification plan locally on the affected app and local/staging services, including failure paths. Report results, marking blocked, unverified or inapplicable checks accurately.

Each fix needs a failing example and permanent automated coverage of observable behavior across inputs. Run affected tests, including indirect callers, and required full suites. Never weaken, skip or re-record checks to pass. Explain changed expectations, preserve coverage and provide separate before/after evidence for intentional baseline changes. When replacing a [historical check](docs/testing/historical-properties.md), update its references and run `python3 scripts/verify-regression-history.py --strict-labels` with full history.

## 7. Required checks by affected domain

Run applicable [checks](docs/architecture/big-tech-qa-and-anti-regression-audit.md) under `scripts/`.

- **D1 · Runtime.** Enforce Swift 6 strict concurrency (complete), warnings as errors, MetricKit and performance budgets. Run `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`. For runtime or UI changes run `ios-device-smoke.sh` on connected hardware and verify no new crash reports.
- **D2 · UI.** Use stable accessibility identifiers, deterministic waits without sleeps and `performAccessibilityAudit()`. Verify iPhone and iPad, light/dark, default/AX3 and English/Simplified Chinese. Capture long-form English articles and cold start, offline, paywall and failure paths on simulators or devices.
- **D3 · Persistence.** Keep UserDefaults under 64 KB for scalar preferences. Use GRDB or bounded TTL/LRU disk caches for larger data. Test forward migrations and concurrent App Group WAL access by the app and Share Extension.
- **D4 · Extraction and media.** Preserve structure, media and provenance. Run `extraction-regression-gate.sh`, retain runtime `quality_signals` and PostHog drop telemetry, and use `synthetic-canary.sh` for live extraction, media and edge verification under D7.
- **D5 · AI.** Version external prompts. For model, prompt or handler changes run `node scripts/ai-eval-gate.mjs` and CJK/Markdown normalization tests. Check schema, grounding, non-refusal, latency and token budgets.
- **D6 · Contracts.** Keep `/v1/*`, OpenAPI, Edge and Swift DTOs compatible. Version breaking changes with an ADR. Run `contract-check.sh`. Use `ReaderPodAPIClient` / `ResilientHTTPClient` with timeouts, jittered 429/5xx retries and circuit breaking. Preserve Edge rate limits, Retry-After and fail-closed authentication.
- **D7 · Release and CI.** For governance run `adr-governance-check.sh`. For CI changes run `ci-governance-guard.sh`, `ruby scripts/__tests__/test_ci_queue_rules.rb` and `python3 scripts/__tests__/test_release_crash_gate.py`.
- **D8 · Visual design.** Use DesignTokens, scaled type and the 4/8 pt grid. Reserve Liquid Glass for floating controls and navigation, honor Reduce Transparency and avoid redundant controls or nested cards. Have an independent reviewer compare live Simulator captures with [Figma](https://www.figma.com/design/JS5EViwJvH8J0uUVNWff23). Launch once and switch screens with `sim-capture.sh`. Relaunch only after installing a fresh build. Full parity audits require every page and sub-screen, with actual Figma PNGs side by side.
- **D9 · Publisher handling.** Infer from web signals. No hardcoded publisher, CSS or CDN heuristics. Never guess feeds, override conflicting bylines or use a publisher icon for an unverified author. Keep approved policy, brand, editorial and protocol registries single-source and parity-tested.
- **D10 · Apple implementation.** Evaluate public Apple APIs with deployment-target fallbacks, mature permissive OSS, then existing ReaderPod services. No duplicate parsers, GPL/AGPL copying or unapproved LGPL. Custom exceptions require gap evidence, an owner and ISO expiry in the [inventory](docs/governance/native-first-oss-inventory.md) and [registry](docs/governance/code-architecture-rule-registry.json). No wildcard suppressions.

### Apple builds and diagnostics

Use [scripts/readerpod-xcodebuild.sh](docs/architecture/xcode-worktree-cache.md) with worktree-local DerivedData. Share only the user CAS with worktree prefix mappings. For Swift run `python3 scripts/reader-test-impact.py --base origin/main` and execute [affected tests](docs/testing/reader-regressions.md) on a Mac with an available destination.

Run `ios-architecture-guard.sh`, `supply-chain-and-release-guard.sh`, `node scripts/test-gate-c-guards.mjs` and both `--validate-only` and `--self-test` on `verify-apple-gates.sh` as applicable. Keep [diagnostics](docs/governance/apple-diagnostics-gate-registry.json) and test plans wired through `ios/project.yml`. Separate ASan, TSan (64-bit Simulator/macOS only) and Release performance runs. Never retry away runtime or sanitizer faults.

### D7 release rules

- Required CI checks must always report. Skip heavy jobs and deployment for docs-only changes using job-level filtering. Keep top-level read-only contents permissions, job timeouts, PR cancellation, Node 24 actions and production triggers restricted to `main`.
- Protected backend merges publish Worker and Django once through [Backend CI](.github/workflows/backend-ci.yml) after `Backend CI Gate` succeeds. Use direct prelaunch replacement. No local or alternate deploys, added approvals, warm-up, canary, smoke or receipt gates for ordinary production releases. Separate [high-risk exposure](docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md) using approved flags with safe defaults.
- When migrations differ from `APPLIED_MIGRATION_SOURCE`, treat even subsequent pushes as schema releases until applied. Use lock-safe expand/contract migrations and the §3 approval process. Apply once under advisory lock before switching traffic, then update the baseline by protected merge. Never migrate at Gunicorn startup or use ephemeral production R2. Require real R2 credentials for `migrate_content_markdown --apply` on Postgres.
- Report CI, deployment and observed behavior separately. Publishing errors fail. Record live versions and affected behavior from monitoring or authorized checks. Missing live evidence leaves the outcome unverified without blocking ordinary merge or deployment. Restore the last known-good pair through authorized rollback on confirmed regression.
- Isolate Debug, Staging and Release. Keep test keys and preview URLs out of Release. Before TestFlight or App Store promotion run `release-crash-gate.sh` and verify ≥99.8% crash-free sessions. Unmeasured builds supply no evidence. Live statistics never gate a PR.
- **Only a fresh personal owner command for the exact action** permits App Store Review submission, cancellation, withdrawal, developer rejection or any release-state change. Report defects in review immediately and await the owner's decision. Archive validation or an authorized TestFlight upload grants none of these permissions.
