# Verification Plan: Protected Worker Arrival

**Traceability**: [spec.md](spec.md) · [plan.md](plan.md) · [tasks.md](tasks.md)

| Contract | Test or evidence |
| --- | --- |
| FR-001/002: opt-in Worker-only marker and unchanged ordinary behavior | Run the existing Worker release-readiness tests via Backend CI. Verify exact UUID only on the established HTTPS operator host/path/method and opt-in headers; ordinary response, wrong host, malformed marker and wrong method are not treated as evidence. |
| FR-003: actual candidate precedes ticket | `python -B scripts/readerpod-prelaunch-direct-smoke.py`: old at +14.699 seconds then candidate at +17.699, same fixed wall clock, candidate then owned-position check then a single ticket. Missing, stale, cache-hit, duplicate, wrong version, redirect, and exhausted first-attempt reserve produce no ticket. |
| FR-003: hard wall limits | Exact simulated blocked opener disregards socket timing and is interrupted by the real inner alarm; a healthy inner exit restores the original absolute outer alarm. No extension of the 100-second wall limit. |
| FR-004: no bypass or false pairing | Direct smoke: replay 49831556478 through the controller, fresh nonce/ticket and full paired verification. Confirm no extra activation, no third probe on a second 404 or timeout, no second ticket on ownership drift or an exhausted reserve. Generic 404s remain terminal; custody checks are unchanged. |
| FR-005: exact native HTTP readiness, not application attestation | Replay cold startup with the same primary reporting running before the port listens, one protected readiness ticket, delayed native HTTP and no SDK-healthy-state dependency. Reject purpose swap, stale identity, actual HTTP failure, elapsed budget and drift. No mounted assignment or final release success without the separate signed proof. Keep the full protected receipt and rollback gates. |
| Production | Exact required canonical checks plus one separately authorized protected run; report exact source, artifact, Worker sole 100%, running Django digest, database/migration result, and signed pair receipt. If forward is held, record verified rollback and keep the issue open. |

Run the synthetic scenarios without production calls, models or user data. A test pass and an observed health marker each stop short of verifying a production deployment.
