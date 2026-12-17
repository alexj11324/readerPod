# ADR-0293: On-demand collection is separate from app refresh

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#293`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#284](https://github.com/alexj11324/readerPod/pull/284) (`followup/discover-manual-preenable-recovery`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Use the existing protected operator trigger for incremental collection at any time, even after today's cycle. It shares the ordinary source adapters, eligibility rules and queues; it does not replay completed collection or publication, create a second pool, or duplicate model charges. A unique run identifier, a durable claim and resumable progress describe each operation.

User Discover refresh reads and reranks eligible items. It does not collect new URLs, rerun production, republish an edition, or automatically translate, transcribe or generate audio. If the eligible catalog cannot be read, expose an honest error rather than starting a collection job. Verify permissions, duplicate requests, midnight crossing and independent refreshes. The manual runtime must be verified before it is described as available.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
