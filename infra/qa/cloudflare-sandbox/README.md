# ReaderPod isolated Cloudflare QA
The Worker denies HTTP requests and is disabled by default. A deliberately activated, one-slot smoke proves only container start, one fixed Linux command, and verified stop. It has no production bindings or data, no public route and no Internet egress. It is not the paired Worker/Django/PostgreSQL result.
Keep the Sandbox disposable. Verify exact source and image digest before real testing. Retain redacted receipts, not test-database state. Clear the dedicated smoke schedule on completion or ambiguity and separately verify that no instance remains. Never use production resources.

## Receipt and independent teardown

For a separately approved slot, look up `readerpod_synthetic_linux` events for the exact Worker version and UTC slot. `invoked` shows that the schedule reached the Worker; `claimed` follows the stored claim and cleanup alarm. The terminal row binds the same slot and claim time to command outcome and teardown status. `stop_unconfirmed`, a wrong or missing slot, or a missing terminal row is **not** a pass. An absent log alone does not prove the schedule never invoked the Worker.

Preserve a redacted copy of the matching terminal event in the issue or the approved test receipt store; provider logs are not the durable copy. Separately clear and read back the exact dedicated schedule and confirm zero active instances for that same attempt. A local Linux fixture, a Worker/Django/PostgreSQL test, and actual managed Queue delivery are different evidence and must be reported separately.
