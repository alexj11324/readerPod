# Specification Analysis Report — 005 AI Co-Reader / Issue #107 Amendment

**Date**: 2026-12-10  
**Scope**: Cross-artifact consistency review of `spec.md`, `plan.md`, `tasks.md`, `verification-plan.md`, and `docs/adr/ADR-0107-vercel-ai-sdk-cloudflare-ai-gateway-migration.md` for the Vercel AI SDK + Cloudflare AI Gateway migration.

## Findings

| ID | Category | Severity | Location(s) | Summary | Recommendation |
|----|----------|----------|-------------|---------|----------------|
| C1 | Coverage | Medium | `tasks.md` T028–T030 | Live structured-output verification, Q&A UI Message Stream migration, and translation/entity migrations remain intentionally open. | Keep Issue `#107` open after this phase; do not delete legacy Q&A/translation machinery or enable cross-provider dynamic fallback until those tasks close. |
| T1 | Terminology | Low | `spec.md` legacy sections | Older requirements use legacy `Co-Reader` naming while new implementation uses canonical `Folio` naming. | Preserve existing API-path compatibility; use `Folio` for all new files/symbols/copy and clean terminology during the Phase 2 protocol migration. |
| R1 | Runtime Risk | Medium | `tasks.md` T028, ADR-0107 | Google documents `response_format: json_schema` support for OpenAI-compatible Vertex, and Worker contract tests verify the exact request shape, but a live paid Gemini call through Cloudflare AI Gateway has not yet been executed from this environment. | Run T028 with production-safe credentials before enabling broader rollout/fallback; no production mutation is required for this PR. |

No CRITICAL constitution violations, conflicting requirements, or zero-coverage baseline requirements were found for the Phase 0/1 scope.

## Coverage Summary

| Requirement Key | Has Task? | Task IDs | Notes |
|-----------------|-----------|----------|-------|
| FR-006 Cloudflare AI Gateway Abstraction | Yes | T024, T027 | Edge/TypeScript migrated paths use `@ai-sdk/openai-compatible`; Python/Django remains on the existing `openai` SDK boundary. |
| FR-011 Structured Summary Output | Yes | T023, T025, T026, T027 | Implemented for Summary with Zod validation, server-authoritative prompts, clean bullets, cache isolation, and regression tests. |
| FR-012 No Duplicate Retry Loops | Yes | T024, T027 | Gateway retry headers are authoritative; migrated AI SDK calls disable SDK retries and app-level Summary hedging. |
| SC-006 Structured Summary Cleanliness & Compatibility | Yes | T025–T028 | Worker regression coverage is complete; live/device acceptance remains part of T028. |

## Constitution Alignment

- Cloudflare-first / zero AWS: preserved.
- Native iOS/iPadOS only: preserved; no JavaScript dependency added to the Apple client.
- Cost governance: Gate D admission/reconciliation remains fail-closed before outbound AI calls.
- Production deployment: unchanged and CI-only through `.github/workflows/deploy-cloudflare.yml`.
- Spec-first traceability: Issue `#107` amendment is recorded in `spec.md`, `plan.md`, `tasks.md`, `verification-plan.md`, and ADR-0107.
