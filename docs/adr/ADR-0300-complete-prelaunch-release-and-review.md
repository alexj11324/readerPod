# ADR-0300: Complete prelaunch release and exact independent acceptance

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#300`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#286](https://github.com/alexj11324/readerPod/pull/286) (`agent/readerpod-direct-readiness-observation-1215`), [#287](https://github.com/alexj11324/readerPod/pull/287) (`docs/project-codex-skills-1215`), [#304](https://github.com/alexj11324/readerPod/pull/304) (`readerpod/protected-direct-ae8-custody-dec16`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Assign complete end-to-end work by GitHub issue, not short report-and-stop tasks. Take the next issue only after verifying the current deliverable. Six independent agents work current open issues; both separate 10- and 30-minute checks begin with the actual open issue list and immediately replenish or correct work when needed. This is staffing oversight, not a gate requiring intermediate user acceptance. Evidence and open issues distinguish confirmed reality from a partial patch.

During the no-external-user phase, use the existing protected direct full backend cut when exact tests, review, safe rollback and live pair checks are satisfied; do not require a multi-day canary or bypass a required gate. Keep routine config changes out of code deployments where possible. Compile one new app/backend pair, verify the complete product and Apple requirements, real signed device and accessibility where required, and independent blinded review on the exact candidate. Reuse the one approved simulator serially; don't create or clone others. A simulator, green CI, TestFlight upload, or PR alone is not ready-to-submit. Do not self-submit App Review.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
