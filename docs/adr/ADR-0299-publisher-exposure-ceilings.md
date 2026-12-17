# ADR-0299: Hard publisher exposure ceilings after recommendation selection

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#299`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: Implementation PR is not linked yet; follow the related issue for the exact branch and release evidence.

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

After normal eligibility and editorial or AI selection, cap each ordinary publisher at 5% of actual distinct recommendations; designated leading publishers may reach at most 10%. Reuters is the confirmed initial 10% entry, subject to normal eligibility and source status. No minimum, score boost, reserved allocation, quota-filling, or exception for an excluded publisher. Operator-approved designations are distinct from access approvals. Classify by canonical editorial publisher, not an RSS protocol or domain alias.

An independent site may additionally contribute at most two distinct recommendations per signed reader/day across refreshed Discover surfaces. Duplicate sightings or retries do not reset this limit. No mathematical rounding that exceeds a ceiling and no padding with unsuitable items. Keep unshown qualified works in the pool. Test sparse and skewed supply, exact boundaries, cross-page behavior, concurrent refreshes and expiry. Do not turn this into a restriction on opening an explicitly selected publisher's page.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
