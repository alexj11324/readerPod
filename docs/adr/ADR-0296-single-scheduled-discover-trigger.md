# ADR-0296: One scheduled producer per Discover collection cycle

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#296`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#289](https://github.com/alexj11324/readerPod/pull/289) (`followup/discover-single-cron`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Keep one scheduled producer for the daily Discover collection cycle. Remove retired duplicate scheduling code and registered triggers when the new runtime is confirmed ready. Preserve the distinct supported Inbox and legitimate withdrawal work, and keep replay-safe consumer idempotency.

Migrate the handler before removing a trigger its predecessor needs. Check live registered schedules and the next natural run; a single completion record alone is not proof that only one job was enqueued. Keep the protected manual collection rule in ADR-0293.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
