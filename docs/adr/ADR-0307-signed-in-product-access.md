# ADR-0307: ReaderPod product features require sign-in

- **Status**: Accepted (product decision; implementation tracked separately)
- **Date**: 2026-12-15
- **Related Issue**: `#307`
- **Decision record branch**: `docs/readerpod-dec15-decisions`
- **Implementation references**: `work/307-verified-product-access` tracks the paired implementation. Follow #307 for exact tests and release evidence; the work branch is not a production receipt.
- **Updates**: [ADR 0003](0003-ios-local-storage-auth-and-observability.md), [ADR-0014](ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md) (anonymous access only)

## Context

The prior prelaunch behavior does not fully implement this contract. Existing PRs listed above may be prerequisites or partial implementation only; the related issue tracks release and verification.

## Decision and acceptance

There is no anonymous product experience. Gate all product APIs before reading content, account, or provider work; missing/invalid authentication is rejected. A verified identity still grants access only to that user's permission scope. The native app, deep links, Share extension and cached views must not expose or enqueue product work when signed out; clearing or switching accounts must fence prior-owner data. Existing authenticated owner-scoped offline behavior is retained only within the authenticated app contract.

Sign-in, registration/recovery, public support/privacy/marketing and health probes remain reachable; internal service routes keep their existing service authentication rather than becoming user-public. No second identity provider or permission model. This decision supersedes anonymous Discover and guest-content assumptions in ADR-0014 and supplements ADR 0003; the auth technology itself is unchanged. Verify authenticated positive access, anonymous and invalid-token denial, wrong owner denial, cached sign-out, expired logout and sign-in callbacks across the same new app/backend pair.

## Consequences

The policy applies to the applicable features after its exact implementation is reviewed and verified. Do not interpret this ADR as a production receipt or permission to bypass existing controls.

### Application owner after sign-in

A valid Clerk session proves identity, not an existing ReaderPod owner. The app explicitly enrolls that identity through `POST /v1/users/session/initialize`. This operation is idempotent and uses the same PostgreSQL owner fence as account erasure. No ordinary view or operator/service credential creates an owner. If the shared fence has frozen a subject, bootstrap and existing-owner checks deny the old session even if its JWT has not expired.

The Worker confirms the existing owner through the established private Django binding before serving a protected cache entry or invoking a content provider. It does not keep a separate revocation/profile cache or expose the check as a product endpoint. Public help, auth entry, health, and independently authenticated services keep their previous boundaries. A live owner proof and end-to-end signed-client check are release acceptance, not a status-only CI result.
