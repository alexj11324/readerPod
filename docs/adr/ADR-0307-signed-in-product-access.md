# ADR-0307: ReaderPod product features require sign-in

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#307`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: Implementation PR is not linked yet; follow the related issue for the exact branch and release evidence.
- **Updates**: [ADR 0003](0003-ios-local-storage-auth-and-observability.md), [ADR-0014](ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md) (anonymous access only)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

There is no anonymous product experience. Gate all product APIs before reading content, account, or provider work; missing/invalid authentication is rejected. A verified identity still grants access only to that user's permission scope. The native app, deep links, Share extension and cached views must not expose or enqueue product work when signed out; clearing or switching accounts must fence prior-owner data. Existing authenticated owner-scoped offline behavior is retained only within the authenticated app contract.

Sign-in, registration/recovery, public support/privacy/marketing and health probes remain reachable; internal service routes keep their existing service authentication rather than becoming user-public. No second identity provider or permission model. This decision supersedes anonymous Discover and guest-content assumptions in ADR-0014 and supplements ADR 0003; the auth technology itself is unchanged. Verify authenticated positive access, anonymous and invalid-token denial, wrong owner denial, cached sign-out, expired logout and sign-in callbacks across the same new app/backend pair.

The gateway admits product traffic only after an existing-owner receipt from the same private Django service. Django ordinary auth is read-only and rejects held/removed owners; native setup is the only creation entry. The browser extension and service callbacks keep their own credential types and existing scopes. No second user registry, persistent edge permit, or shared HTTP product cache.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.
