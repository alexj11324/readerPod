# ReaderPod protected application releases

Issue: [#325](https://github.com/alexj11324/readerPod/issues/325).

For a reviewed direct prelaunch application cut with unchanged database
migrations, Wrangler configuration, production schedules and rollback
compatibility, dispatch the existing protected producer on canonical main
with the unique artifact ID, operation ID, approved Python image digest and
`reviewed_target=<main commit SHA>:<backend tree SHA>:<infra tree SHA>`
(replace each placeholder with its reviewed 40-character SHA). After verifying
its immutable manifest, use the existing protected paired deployment with the same reviewed
target and change ID and that exact producer run. Runtime acceptance still
requires the signed paired response and verification of production placement.

Neither workflow takes the previous Worker version, old source, old Django
digest, rollout revision or previous run ID as an input. The current provider
control plane identifies the one actively serving Worker and the current
owned Django revision. That Worker identifies the source and artifact; the
official protected run and step must confirm that deployment, and the
checksum-verified producer manifest must match both mounted artifacts. The
candidate's immutable inputs are then matched to that independently resolved
incumbent. The old signed ticket must have been valid when proof was recorded
and expired before proceeding. Fresh provider checks still precede mutation
and guard rollback under the same serialized workflow. A conflicting deploy
or rollout, or an ambiguous/partial receipt, stops the cut.

A failed cut that restores the owner-approved prior pair can also be the base
for the next normal release. The reverse Django rollout identifies its
protected workflow run in its existing operation descriptor. Only after the
exact reverse rollout, deployed Worker, running fleet, and deep readiness
are verified does the protected step record a typed restoration outcome.
That outcome binds the restored provider incarnation and the original
signed deployment. The next preflight requires both the exact restored
incarnation and the independently verified original signed receipt and
producer artifact. Older rollbacks without this bound evidence still hold.

There is no requirement to have deployed recently. Release producer
artifacts inherit the existing repository retention rather than expiring
after two days. GitHub retention is bounded, does not extend old artifacts
retroactively, and also governs step logs. If the exact log or archive
expired, the workflow holds before publication or activation. Do not pick a
different successful run or fabricate a replacement receipt. Escalate to
the release owner for an exact, separately reviewed recovery plan; use an
existing authorized scoped recovery workflow only if its own proof and
compatibility requirements apply. There is no automatic or generic
re-attestation path for missing historical evidence.

This path does not give authority to alter schedules, apply migrations,
change account policy, or deploy an incompatible service. In particular a
signed-only activation cannot assume a previous guest-capable build is an
approved rollback. The historical Worker-only controller remains limited to
its previous explicit reviewed operation; this change does not activate it.

Offline verification:

```sh
python3 -B scripts/readerpod-release-custody-smoke.py
python3 -B scripts/readerpod-prelaunch-direct-smoke.py
python3 -B scripts/readerpod-current-capability-smoke.py
python3 -B scripts/readerpod-resume-worker-smoke.py
```
