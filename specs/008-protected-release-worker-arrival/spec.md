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

- **FR-005** On protected direct replacement only, complete the owned Django rollout, directly activate exact W1, observe that Worker on the normal pinned authority, then perform one purpose-signed native readiness read on the existing private route. The same primary Durable Object uses its existing startup lifecycle and Cloudflare native TCP-port HTTP to verify the existing Django health response. This proves HTTP readiness only, not the mounted artifact. Recheck exact rollout ownership before the separate purpose-signed proof over that same native transport. After that signed response, verify the actual running candidate image and recheck ownership. The final proof still requires the exact nonce, Worker, Django, PostgreSQL and migrations. Keep one 210-second convergence window, up to 45 seconds for the one readiness read, and the existing final 100/32-second proof limits; restore the incumbent if owned readiness fails.

## Acceptance Scenarios

1. With old runtime still observed at +14.699 s and candidate next observed within the arrival window, no ticket is minted until the candidate is observed and ownership rechecked.
2. Missing/version mismatch, cached or duplicate marker, redirect, exhausted reserve, or a blocked transport produces no signed request. The original wall timer is restored at the same absolute deadline.
3. Replay run 49831556478: old → new health, then a signed 404 on the old Worker. Only a fresh exact signed pair can pass. A second 404, ownership drift or insufficient time must stop confirmation and preserve ownership-gated recovery.
4. Replay run 49848423749: ordinary W0 health never produces HTTP. Native readiness on exact authorized W1 must wait for the existing Django application response on the same primary, then the separate signed proof. Invalid, unready or late replies never count as readiness; a conflicting rollout does not permit either a success or an unauthorized restore.
5. Production acceptance needs an actual protected forward run and independent exact traffic, running Django and no schema change readback. Synthetic evidence is not a deployment.

## Automatic trigger commissioning ([#349](https://github.com/alexj11324/readerPod/issues/349))

- Use one native GitHub Actions run triggered by an authorized protected-main merge; isolate the tests from production credentials. For eligible changes, one immutable artifact and one serialized production job must replace neither the exact-SHA nor the predecessor/rollback checks above. The current ReaderPod release controller stays the only paired publisher.
- The commissioning workflow is read-only: prove the push, unique GitHub first attempt and exact linked Mergify merges, then report **shadow** or a hold. Its push-only scope is diagnostic, not the publication decision. It has no production environment, credentials, artifact push or workflow dispatch.
- Activation requires separately verified independent protection for changes to the release controls, a genuinely verified incumbent and ordinary authorized application access. A stale or duplicate attempt holds. A docs-only merge that supersedes queued work must recalculate the cumulative serving-to-current diff; genuinely unchanged backend/infra must not build or deploy.
- Final acceptance is one ordinary eligible merge with one immutable build, one verified protected production run, ordinary authorized changed-path evidence and no replay. A shadow result is not acceptance.
