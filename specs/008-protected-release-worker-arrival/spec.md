# Feature Specification: Worker Arrival for Protected ReaderPod Releases

**Issue**: [#351](https://github.com/alexj11324/readerPod/issues/351)
**Status**: Release candidate; production acceptance pending.

## Scenario

As the protected release operator, I need to know that the new Worker is executing a normal request before sending it a signed readiness ticket. A provider deployment showing 100% traffic is not enough: run 49822323946 got a masked 404 from the incumbent after candidate activation, then restored the incumbent. The earlier downstream timeout is a separate failure mode.

## Requirements

- **FR-001** On the already-configured operator HTTPS host, reuse the ordinary Worker-only GET `/health`. An explicit `X-ReaderPod-Observe-Version: 1` request with no query may receive the actual runtime Worker version UUID as `X-ReaderPod-Worker-Version` with `Cache-Control: private, no-store`. The usual health body and other behavior remain unchanged.
- **FR-002** The arrival marker is not authentication or release authority. It shall not expose tickets, source, image, account, user, or Django details; it adds no endpoint, redirects, preview or version overrides, provider calls from the Worker, scope, or credentials.
- **FR-003** The controller shall stop unsigned arrival observation at the earlier of 24 seconds and the existing 100-second proof deadline less the first 32-second signed HTTP allowance. Reject absent, ambiguous, stale, cached, mismatched, or wrong-host evidence. Recheck owned deployment; do not issue the initial ticket if authority reads consume its 32-second allowance.
- **FR-004** The existing signed nonce, exact Worker, Django source/artifact, migration and PostgreSQL checks remain the only proof of paired readiness. Signed 404 remains terminal even after a positive arrival observation; do not weaken containment or migrations policy.

## Acceptance Scenarios

1. With old runtime still observed at +14.699 s and candidate next observed within the arrival window, no ticket is minted until the candidate is observed and ownership rechecked.
2. Missing/version mismatch, cached or duplicate marker, redirect, exhausted reserve, or a blocked transport produces no signed request. The original wall timer is restored at the same absolute deadline.
3. If candidate arrival passes but the signed request gets 404, it is held without retrying that 404. An arrival marker cannot replace the signed paired receipt.
4. Production acceptance needs an actual protected forward run and independent exact traffic, running Django and no schema change readback. Synthetic evidence is not a deployment.
