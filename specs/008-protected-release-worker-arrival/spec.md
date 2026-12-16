# Feature Specification: Worker Arrival for Protected ReaderPod Releases

**Issue**: [#351](https://github.com/alexj11324/readerPod/issues/351)
**Status**: Release candidate; production acceptance pending.

## Scenario

As the protected release operator, I need to know that the new Worker is executing a normal request before sending it a signed readiness ticket. A provider deployment showing 100% traffic is not enough: run 49822323946 got a masked 404 from the incumbent after candidate activation, then restored the incumbent. The earlier downstream timeout is a separate failure mode.

## Requirements

- **FR-001** On the already-configured operator HTTPS host, reuse the ordinary Worker-only GET `/health`. An explicit `X-ReaderPod-Observe-Version: 1` request with no query may receive the actual runtime Worker version UUID as `X-ReaderPod-Worker-Version` with `Cache-Control: private, no-store`. The usual health body and other behavior remain unchanged.
- **FR-002** The arrival marker is not authentication or release authority. It shall not expose tickets, source, image, account, user, or Django details; it adds no endpoint, redirects, preview or version overrides, provider calls from the Worker, scope, or credentials.
- **FR-003** Each unsigned arrival check stops at the earlier of 24 seconds and the original 100-second proof deadline less the 32-second signed HTTP allowance. Reject absent, ambiguous, stale, cached, mismatched, or wrong-host evidence. Recheck owned deployment; do not issue the initial ticket if authority reads consume its 32-second allowance.
- **FR-004** The existing signed nonce, exact Worker, Django source/artifact, migration and PostgreSQL checks remain the only proof of paired readiness. Only a first signed GET returning 404 during protected direct replacement may prompt one fresh verification. It proves neither identity nor readiness. Re-observe the candidate, recheck canonical main and ownership of the exact Worker and Django rollout/revision, then require 32 seconds remaining before issuing a fresh nonce and ticket. Any failure of this confirmation is terminal; no deployment replay.

- **FR-005** In protected direct replacement, before activating the new Worker, the existing Django convergence budget must cover a fresh uncached Django HTTP health check through the incumbent Worker and live control-plane confirmation of the owned rollout/revision and exact running candidate image. Shallow health does not attest the candidate or replace the signed proof. The 210-second convergence budget and signed proof limits do not increase.

## Acceptance Scenarios

1. With old runtime still observed at +14.699 s and candidate next observed within the arrival window, no ticket is minted until the candidate is observed and ownership rechecked.
2. Missing/version mismatch, cached or duplicate marker, redirect, exhausted reserve, or a blocked transport produces no signed request. The original wall timer is restored at the same absolute deadline.
3. Replay run 49831556478: old → new health, then a signed 404 on the old Worker. Only a fresh exact signed pair can pass. A second 404, ownership drift or insufficient time must stop confirmation and preserve ownership-gated recovery.
4. Replay run 49841945527: signed verification times out if it first encounters the approximately 30-second cold Django path plus the 5.2-second authenticated check. Require actual Django HTTP success before the switch, then the full signed check. Invalid/cached health, elapsed budget and unowned or incorrect running images must not permit activation.
5. Production acceptance needs an actual protected forward run and independent exact traffic, running Django and no schema change readback. Synthetic evidence is not a deployment.
