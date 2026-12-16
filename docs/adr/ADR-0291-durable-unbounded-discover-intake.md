# ADR-0291: Durable intake into one unbounded Discover pool

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#291`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#278](https://github.com/alexj11324/readerPod/pull/278) (`fix/discover-ordinary-feed-review-continuation`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Every approved source adapter (publisher RSS, public index, or other verified input) produces canonical candidates into one collection path. No source must try RSS before another allowed adapter. Evaluate both newly fetched and historical candidates under the same qualification; today's edition is not a replacement for earlier eligibility. Do not filter by calendar date, cap eligible inventory, or discard a source because an allocation is exhausted.

Bound input bytes, individual requests, concurrent work, editorial-review spend and each processing batch. Persist continuation before truncating captured work, resume idempotently, and keep source backlogs recoverable. Unpublished, withdrawn, duplicate, and invalid states are distinct. Valid historical rows remain eligible without artificial refresh, per-article versions, or invented origin evidence.

Verify more than 700 inputs and a zero-initial-budget adapter over multiple resumptions, including both RSS and an index; record real capture, eligibility, and serving counts separately.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
