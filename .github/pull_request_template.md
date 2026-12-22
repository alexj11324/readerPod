## Summary

<!-- Briefly describe what this PR changes and why. -->

Related Issue: `#`

---

## Change Track (Select One)

- [ ] **Formal Feature / Architecture Change (SDD Track)** — Links required below.
- [ ] **Lightweight Track (Pure Docs / Isolated Small Fix)** — No contract, schema, privacy-boundary, or user-workflow changes. Rationale: `...`

---

## Spec & Architecture Traceability (Required for SDD Track)

- **Feature Spec**: `specs/###-feature-name/spec.md`
- **Implementation Plan**: `specs/###-feature-name/plan.md`
- **Task List**: `specs/###-feature-name/tasks.md`
- **Cross-Artifact Analysis**: `specs/###-feature-name/analysis-report.md` (or `/speckit-analyze` summary)
- **Verification Plan**: `specs/###-feature-name/verification-plan.md`
- **Related ADR(s)** (if applicable): `docs/adr/NNNN-*.md`

---

## Constitution & Quality Gates

- [ ] Aligned with `.specify/memory/constitution.md` (personal reading library, native iOS/iPadOS only, Cloudflare-first / zero AWS, three-zone privacy isolation).
- [ ] Unverified technical candidates are NOT hardcoded as final decisions without ADR + spike evidence.
- [ ] Requirements changed? `spec.md` and acceptance criteria were updated BEFORE plan/code.
- [ ] **Native-First / OSS-Second (Gate C)**: Checked Apple iOS 18+ public APIs first, then mature permissive OSS (zero unapproved GPL/AGPL/LGPL); any new custom parser/UI primitive/dependency records gap, license, security, owner & expiry in `docs/governance/native-first-oss-inventory.md` / ADR.
- [ ] No secrets, temporary caches, or hardcoded local machine paths (`/Users/...`, `/home/...`).

---

## Capacity & Complexity Checklist (Pillar 6 — ADR-0930)

<!-- Mandatory for any PR touching Edge Workers (`infra/workers/`), Django backend (`backend/`), migrations, or data pipelines. See docs/adr/ADR-0930-root-cause-perf-architecture-and-ci-gates.md and specs/010-perf-engineering-and-root-cause-arch/spec.md. -->

- [ ] **Root-Cause Fix vs. Time-Boxed Mitigation**: Select one — [ ] **Root-Cause Fix** (eliminates underlying architectural bottleneck) OR [ ] **Time-Boxed Mitigation** (every temporary hot-path workaround is annotated `TEMP-PATCH(expires=YYYY-MM-DD, issue=#NNN)` linked to a root-cause remediation GitHub Issue; expired/malformed annotations fail CI).
- [ ] **Whole-Family Audit Completed**: Audited all sibling endpoints, stores, and call sites in the same component/route family in one pass (no whack-a-mole fix on a single surface).
- [ ] **10× Scale Cliff Checked**: Verified behavior at 10× volume (e.g., 1,000 Discover sources, 5,000 catalog items, 500 library articles, 100 sync mutations, 200 bulk ops) — bounded subrequests/CPU/memory; no unbounded in-RAM `list(qs)` or full-table scans. Notes: `...`
- [ ] **Max SQL / R2 / HTTP Budget Declared**: Worst-case per-request budget (`SQL: _`, `R2: _`, `Django/HTTP/RC hops: _`); zero N+1 loops, zero loop `.save()`/`.create()`, shared R2 client singleton (`get_r2_client()`), zero dynamic cross-table regex/ILIKE filters on high-frequency reads, and `CanonicalArticle.content_json` deferred unless explicitly required.
- [ ] **Zero External I/O in DB Transactions**: Confirmed zero R2/S3/HTTP calls or multi-MB binary parsing inside `transaction.atomic()` / `select_for_update()` (uses 3-phase state machine, `transaction.on_commit()`, or durable outbox/queue).
- [ ] **Cache-Before-Quota Invariant**: Any metered Edge AI/translation/HN/TTS route enforces Auth + Zone C ownership -> R2 cache check -> quota/RevenueCat (`withCacheThenQuota()`), guaranteeing `0` quota charge and `0` synchronous external SaaS RPC (RevenueCat) calls on 100% cache hits, and `0` Django hops on pure-Edge asset routes.
- [ ] **N/A** (pure docs / copy / non-runtime change)

---

## Replacing a Live Path? (Otherwise N/A)

- **Cutover and retirement:** Name the one live path and the old routes, writers, jobs, or flags this change disables/removes. If a verified caller forces a temporary exception, link the cleanup issue and name its owner and removal date.
- **Post-deploy evidence:** State how to confirm the new path serves requests and the old path no longer serves or writes. This evidence is collected after normal deployment, not a merge/deploy gate. Keep any destructive data cleanup separate.

## Regression Guard Added

<!-- Mandatory for bugfix, incident, or reliability PRs. Every production incident must permanently eliminate its bug class. -->

<!-- For a fix, give the failing example, the inputs you varied and the result that must hold.
If a check already covers the failure and needs no edits, copy this line outside the comment
with the real file and test name or title. See docs/testing/historical-properties.md.
Existing guard — path/to/test#testName
-->

<!--
If you replace Swift expectations, explain the old and new outcomes and name
the active replacement test from scripts/reader-test-impact.py. Copy the relevant
lines below outside this comment and replace the examples.
Reader impact — Describe the previous and proposed experience.
Regression check — ExampleTests/testReaderOutcome
Repeat for each affected test. For a rename or move, use the following form.
Regression check — OldTests/testPrevious -> NewTests/testReplacement
For changes to tracked reference PNGs include two separate links.
Before — link to previous appearance
After — link to proposed appearance
-->

- [ ] **Unit / Contract / TSan Test**: `...` (link test file & test name)
- [ ] **Golden Extraction / AI Eval Fixture**: `...` (link fixture or eval item, if applicable)
- [ ] **Static Architecture / CI Guard Rule**: `...` (e.g., `scripts/ios-architecture-guard.sh` rule or workflow check)
- [ ] **N/A** (pure docs / initial greenfield scaffolding with no defect class)

---

## Independent Visual Critique (HIG & Anti-AI-Slop)

<!-- Mandatory for any PR touching iOS UI (`ios/Apps/ReaderPodApp/` or `ios/Apps/ShareExtension/`). Never self-approve visual craft. -->

- [ ] **Figma 1:1 Parity Checked**: Side-by-side live Simulator PNGs vs. Figma (`JS5EViwJvH8J0uUVNWff23`) across all touched screens.
- [ ] **Apple iOS 26 HIG & Liquid Glass**: Liquid Glass strictly limited to floating navigation/control chrome (zero content-layer glass cards); `Reduce Transparency` & Dynamic Type `AX3` verified.
- [ ] **Cognitive Load (Cowan <= 4) & Anti-AI-Slop**: No raw hex/color literals outside `DesignTokens`, no redundant inline `Copy`/`Retry` pill clusters, no clunky inline status banners, crisp 4pt/8pt spatial rhythm.
- [ ] **Independent Reviewer Sign-Off**: Reviewed by someone other than the PR author (`@reviewer`).
- [ ] **N/A** (non-UI PR)

---

## Local Real-Environment Verification Evidence (Required Before CI)

<!-- Attach or summarize real test runs, iPhone & iPad screenshots/recordings, real English long-form article checks, and failure-path evidence. Compile-only or mocked screenshots do not count as real acceptance. -->

- **Backend / Unit / Contract Tests**:
- **iPhone & iPad Real Runs (if client touched)**:
- **Failure Paths Verified**:
