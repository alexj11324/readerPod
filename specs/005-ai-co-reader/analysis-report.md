# Specification Analysis Report — 005 AI Co-Reader / Issue #107 Amendment

**Date**: 2026-12-10  
**Scope**: Cross-artifact consistency review of `spec.md`, `plan.md`, `tasks.md`, `verification-plan.md`, and `docs/adr/ADR-0107-vercel-ai-sdk-cloudflare-ai-gateway-migration.md` for the Vercel AI SDK + Cloudflare AI Gateway migration.

## Findings

| ID | Category | Severity | Location(s) | Summary | Recommendation |
|----|----------|----------|-------------|---------|----------------|
| C1 | Coverage | Low | `tasks.md` T031 | Translation-array and entity-resolution migrations are implemented and locally verified, but live Cloudflare AI Gateway + Vertex behavior remains post-deploy verification. | Keep Issue `#107` open until T031 live verification is recorded; do not use local production deploys. |
| R1 | Runtime Risk | Low | `verification-plan.md` | Cloudflare AI Gateway + Vertex structured Summary was verified in production after PR #111; the Q&A, translation-array, and entity-resolution schemas still require post-deploy live verification before declaring production rollout complete. | Run the Q&A live/staging verification in `verification-plan.md` after CI deployment; do not use local production deploys. |
| T1 | Terminology | Low | `spec.md` legacy sections | Older requirements use legacy `Co-Reader` naming while new implementation uses canonical `Folio` naming. | Preserve existing API-path compatibility; use `Folio` for all new files/symbols/copy and clean legacy terminology in a later docs-only pass. |
| D1 | External Retrieval | Medium | `spec.md` FR-013 / ADR-0107 | UI Message Stream and iOS support standard `source-url` parts, but no external retrieval provider is enabled because Exa/Firecrawl remain cost-governance-disabled pending verification. | Treat external retrieval as a later verified extension; do not imply live external source coverage in this phase. |

No CRITICAL constitution violations, conflicting requirements, or zero-coverage baseline requirements were found for the Phase 0/1/2/3 scope.

## Coverage Summary

| Requirement Key | Has Task? | Task IDs | Notes |
|-----------------|-----------|----------|-------|
| FR-006 Cloudflare AI Gateway Abstraction | Yes | T024, T027, T029 | Edge/TypeScript migrated paths use `@ai-sdk/openai-compatible`; Python/Django remains on the existing `openai` SDK boundary. |
| FR-011 Structured Summary Output | Yes | T023–T028 | Implemented and live-verified for Summary with Zod validation, server-authoritative prompts, clean bullets, cache isolation, regression tests, and production Gateway verification. |
| FR-012 No Duplicate Retry Loops | Yes | T024, T027, T029, T030 | Gateway retry headers are authoritative; migrated AI SDK calls disable SDK retries and app-level Summary/Q&A/translation hedging. |
| FR-013 Structured Folio Q&A UI Stream | Yes | T029 | Implemented for Q&A with structured output, explicit UI Message Stream negotiation, same-output legacy adapter, and pure Swift decoder. |
| SC-006 Structured Summary Cleanliness & Compatibility | Yes | T025–T028 | Worker regression coverage and live production verification are complete. |
| FR-014 Structured Translation & Entity Resolution | Yes | T030, T031 | Implemented with `Output.array` / `elementStream`, structured entity resolution, regression coverage, deletion of private separator/hedge parsing paths; live post-deploy verification remains open in T031. |
| FR-015 Client Legacy Regex Cleanup | Yes | T032 | Implemented by deleting `stripLeakedLocatorIDs`; locator-like prose preservation and CJK emphasis normalization are covered by focused Swift tests. |
| SC-007 Structured Q&A Protocol Integrity | Yes | T029 | Worker/Swift regression coverage is complete; live post-deploy verification remains required before final production acceptance. |
| SC-008 Structured Translation & Entity Integrity | Yes | T030, T031 | Worker regression coverage validates locator fidelity, cache behavior, malformed-output rejection, Markdown/CJK protection, bounded structured fallback, and Gate D fail-closed behavior; live verification remains open in T031. |

## Constitution Alignment

- Cloudflare-first / zero AWS: preserved.
- Native iOS/iPadOS only: preserved; no JavaScript dependency added to the Apple client.
- Cost governance: Gate D admission/reconciliation remains fail-closed before outbound AI calls.
- Production deployment: unchanged and CI-only through `.github/workflows/deploy-cloudflare.yml`.
- Spec-first traceability: Issue `#107` amendment is recorded in `spec.md`, `plan.md`, `tasks.md`, `verification-plan.md`, and ADR-0107.
