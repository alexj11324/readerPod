# ADR-0301: Hot-updatable operating policy and durable action audit

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#301`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#303](https://github.com/alexj11324/readerPod/pull/303) (`followup/discover-ft-approved-hold`), [#305](https://github.com/alexj11324/readerPod/pull/305) (`followup/discover-ft-protected-incumbent`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Use the existing PostgreSQL-backed administrative authority for operating values that should change without redeployment: paywall exclusions, approved publisher classifications and concentration limits, and source state/endpoints within the existing source identity model. No generic flag platform, shadow allow/deny list, or per-card policy network call. Fetch one consistent current policy snapshot per operation. Algorithm, parser, schema and client changes still use the ordinary protected release. The FT-only correction is an interim compiled policy change and does not establish hot update availability.

Require an explicitly approved exact change before altering the owner paywall set; a first unapproved write attempt must be rejected and audited. Accept only the subsequent authorized exact attempt with protected proof. Pending proposals do not alter serving eligibility. Record each material request, state change or rejection durably in the existing database: actor or system operation, timestamp, affected source or policy, before/after, reason, outcome and a correlation reference. Restrict access to approval evidence; don't publish private authorizations, passwords, credentials, article text or fabricated historical audit. Apply ordinary access/rights independently of ranking tiers.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
