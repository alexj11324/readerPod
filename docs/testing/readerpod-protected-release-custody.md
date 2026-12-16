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

## Routine main releases (#349)

The Backend and Security workflows run on every `main` push. If a
non-runtime commit advances main while a runtime change is waiting, check
the newest SHA and compare it with the **serving** backend and Worker.
Do not republish if the serving runtime already matches. A PR check,
superseded main check, or read-only eligibility report cannot authorize
a release.

The coordinator is held: no workflow or timer invokes it by default.
Enable only after a real signed forward release and independent review
have both passed, on a genuine unattended wake that can use the existing
owner GitHub CLI without sign-in prompts and can read fresh protected
provider custody. Do not copy credentials to the scheduler or Mac. Start with
the explicitly reviewed routine business modules; changes to a shared route,
source/paywall rules, or any unclassified runtime path stay manual.
Use the already approved Python base digest and a fixed reviewed control
commit. Fetch the existing canonical origin's main into its remote-tracking
ref only, and require that the fetched SHA matches the GitHub read. Keep one
writer and one private journal in the stable Git common
directory, shared between worktrees. For break-glass, stop the watcher
and resolve any in-flight attempt before using the existing manual route.

The trusted watcher supplies actual serving custody and a separate
forward check for the exact signed pair and changed user path. If custody
or owner authentication is missing, hold rather than guessing. When an
eligible exact-main attempt builds, consume its unique immutable manifest
and dispatch the protected pair with that run ID. A lost acknowledgement
is an unknown attempt, not permission to resend. Review the official run
evidence without clearing the journal or rerunning the failed candidate.
A verified rollback is a failed candidate, even when the old service is
healthy. Completion requires the actual forward pair and online proof.

The same existing scheduled owner wake runs one pinned, clean checkout
invocation of `scripts/readerpod-protected-auto-tick.py` in a private,
transient PTY (no persistent process or extra token). It starts in dry mode.
Use the immutable version of `scripts/readerpod-release-provider-projection.mjs`
as the Cloudflare connector code for each new `serving` challenge. Do
not reuse results across challenges. Reply on the same session with one
ASCII JSON line: `{protocol, phase, nonce, observed_at, facts}`. Only
the projected typed metadata crosses. A missing, expired, malformed, wrong
target, or rolled-back precondition holds and cannot dispatch. After a
normal exact protected result, use `forward` with a fresh provider
projection and a real authorized signed client read on a known synthetic
saved public article. No content, account ID, cookie, or bearer is retained
in this bridge. Never substitute client cache, a raw R2 GET, deep health
alone, or an unsigned production request. If no approved production client
is available, leave the run awaiting verification and do not re-arm.
The signed receipt can be checked immediately after release; expiry of the
previous worker's signer still gates subsequent writes.

Verification: run `python3 -B scripts/readerpod-release-coordinator-smoke.py`
and `python3 -B scripts/readerpod-release-coordinator-tick-smoke.py`.
