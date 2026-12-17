# Implementation Plan: Protected Worker Arrival

**Issue**: [#351](https://github.com/alexj11324/readerPod/issues/351)
**Specification**: [spec.md](spec.md)

## Design

Use the existing Cloudflare runtime version metadata binding in the Worker-only health handler. Create no new route or binding. The protected controller uses a fresh ordinary HTTPS request without a ticket or routing override; only its expected version response, an uncached private marker, and a fresh exact provider position can allow the original signed path.

Implement the bounded arrival poll and earlier wall alarm in the existing single-process direct controller, then restore its original absolute 100-second alarm. Budgeting reserves a full first signed HTTP allowance; it cannot guarantee worst-case latency of every provider read. The same Worker version may not handle the next request, so final signed proof and post-proof ownership are still mandatory.

The scheduler can complete a rollout before Django serves HTTP. Run 49848423749's ordinary W0 forwarding never returned application health; neither Gunicorn listen nor provider rollout is HTTP acceptance. Keep the approved direct cut. After exact W1 arrival, verify HTTP on the same named primary by using the Cloudflare native Container port fetch API with the existing SDK startup configuration. Pass scalar arguments to the existing Durable Object (no signal serialization or compatibility change). Do not change scheduling, namespace, normal traffic transport, or user-facing routes. Use distinct scoped ticket domains for the native ready check and full proof; return only nonce and Worker version for shallow readiness.

## Change and verification order

1. Add the Worker marker and narrow negative/positive tests. Do not change Django, database schema, release environment, or production permissions.
2. For run 49831556478's arrival race, re-use the direct controller's bounded backoff, arrival check and signed gate once after the first signed GET returns 404. Recheck main and the owned rollout immediately before minting. Keep the original deadline, protected producer custody and rollback.
3. Run the Worker marker suite, direct release smoke and custody checks, and formal required repository checks. A separately authorized protected owner release uses a fresh exact artifact from the approved canonical source. No rerun of the failed candidate.
4. Record the signed forward result and independent current runtime readback before clearing the issue. On failed forward proof, use the same protected ownership-gated rollback and verify the restored pair and schema; do not infer success from arrival or build.
