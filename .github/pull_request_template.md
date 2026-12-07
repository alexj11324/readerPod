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

- [ ] Aligned with `.specify/memory/constitution.md` (Matter-first, native iOS/iPadOS only, Cloudflare-first / zero AWS, three-zone privacy isolation).
- [ ] Unverified technical candidates are NOT hardcoded as final decisions without ADR + spike evidence.
- [ ] Requirements changed? `spec.md` and acceptance criteria were updated BEFORE plan/code.
- [ ] No secrets, temporary caches, or hardcoded local machine paths (`/Users/...`, `/home/...`).

---

## Local Real-Environment Verification Evidence (Required Before CI)

<!-- Attach or summarize real test runs, iPhone & iPad screenshots/recordings, real English long-form article checks, and failure-path evidence. Compile-only or mocked screenshots do not count as real acceptance. -->

- **Backend / Unit / Contract Tests**:
- **iPhone & iPad Real Runs (if client touched)**:
- **Failure Paths Verified**:
