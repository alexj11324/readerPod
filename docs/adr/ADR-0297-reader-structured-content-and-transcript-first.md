# ADR-0297: Structured reading and transcript-first audio

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#297`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: [#275](https://github.com/alexj11324/readerPod/pull/275) (`fix/markdown-table-cell-links-1215`)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

Common parsing preserves clickable original links, Markdown structures (including tables) and eligible article images. A translation may change text, not href identity or table structure. Use selected existing extraction and Swift parsing components; do not flatten rich input to plain text or bypass origin restrictions. For stale reporting, prefer an explicit user feedback action, not repeated publisher requests, article version history, or automatic recrawls.

For podcasts, prefer a permitted publisher-provided transcript and original audio; do not call STT for an already completed transcript and do not expose a re-transcribe action for normal completed results. Use approved commercial services for necessary fallback; do not reactivate the retired RunPod experiment or retry an unknown paid dispatch automatically. Verify real publisher assets separately from local provider mocks and from production release.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
