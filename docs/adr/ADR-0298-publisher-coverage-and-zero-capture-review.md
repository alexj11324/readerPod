# ADR-0298: Publisher source health and zero-capture review

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#298`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: Implementation PR is not linked yet; follow the related issue for the exact branch and release evidence.

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Treat a recognized publication as one publisher independent of its feeds, hosts, adapters or aliases. Prefer verified publisher-controlled inputs where available; allow a public index through the same normalized pipeline, never requiring RSS. BBC, Reuters and ABC warrant collection, selection, and source-state diagnosis separately. Do not infer active enrollment from code or infer an operator/reason from a combined skipped counter.

Every designated priority publisher with zero distinct captured items on a completed day requires a review and a durable result: verify whether it published, collection was skipped or failed, input was misparsed, or all candidates were already known; explicitly record unknowns. Capture-source health may pace and monitor batches, not limit eligible catalog membership or reserve a recommendation slot. A low-coverage warning such as capturing fewer than five when at least five eligible-to-collect new links can be observed is a candidate monitoring threshold, not a promised minimum. Respect origin access and existing rights; never guess historical source identity to fill a result.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
