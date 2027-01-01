# Implementation plan

Constitution check: native UI only; no new data, services, permissions, dependencies, provider or wire/schema; preserve tenant/locator boundaries, existing offline content and Apple native controls. Reuse one bounded EdgeQuotaError decoder and existing transport policy. Existing 003/005 canonical behavior remains.

Phase 0: source evidence: `infra/workers/user-quota-do.ts` emits code, actual reason, current_tier, required_tier, reset_at, retry_after_seconds; `infra/workers/index.ts` HN digest consumes Folio and HN comments translation. `QuotaStatusModels.swift` currently strict only for translation, generic 402 assumes tier. HN `validateStatus` loses structured fields; Folio stream status check ignores body and may alternate thread. No raw diagnostics in UI.

Phase 1: add strict AI admission opt-in on same parser, HN raw response before generic validateStatus, reuse no-blind-429 transport policy. Folio parse bounded non-success body before fallback; apply same typed reason in fallback request. Shared presentation/action mapping for four affected surfaces; existing store plan and sign-in destinations. Known reset/cooldown checked at action time; keep cache/partial. Reuse app catalog keys and add only missing seven-locale keys.

Phase 2: failing-before and permanent tests, exact Native/Core/contract validation and visual matrix. No device or simulator changes without coordinator scheduling and authorization. See contracts and verification plan.
