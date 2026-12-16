# ADR-0294: One Discover pager and a bounded serving path

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#294`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#290](https://github.com/alexj11324/readerPod/pull/290) (`readerpod/trace-discover-authority-rpc-dec16`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Use one serving/pagination owner over the shared qualified inventory. Use bounded current-page reads; remove competing pagers and redundant request-path scans, repeated per-card checks and repeated ranking. Preserve interest-based ordering with freshness and older unread articles where suitable; preferences are not blanket topic exclusion. The same signed account's meaningfully read articles are suppressed from its first screen; ordinary opening or listening alone is not reading. Explicit mark-unread and Recently read use the existing shared account state.

An unsuccessful page or unresolved result must not silently advance past items. Test full traversal, retry on the same position, history and modern candidates, qualification changes, and account isolation. Compile and validate the replacement client with the exact backend pair; do not add an old-client compatibility path in this prelaunch cut. Do not declare migration permission or completion from this decision.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
