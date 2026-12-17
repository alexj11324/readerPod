# ReaderPod Isolated Cloudflare Linux Smoke

This directory holds a standalone, off-by-default Cloudflare Worker + Durable Object container smoke harness (`readerpod-synthetic-linux`) for verifying basic Linux container execution and teardown in isolation.

- **Not a release gate**: It does not block CI or production deploys and is never deployed automatically.
- **Isolated & dormant by default**: `held-job.mjs` defaults to `enabled: false`; `wrangler.jsonc` sets `workers_dev: false`, `preview_urls: false`, `triggers.crons: []`, `enableInternet: false`, and zero production bindings/data.
- **Scope**: When explicitly activated for a single UTC slot, it tests only container startup (`cloudflare/debian-trixie`, Cloudflare's built-in managed image for `durable_object` scheduling), `/usr/bin/uname -s` returning `Linux\n` with exit code `0`, and container teardown (`destroy()` + `inspect() === null`). It is separate from production Worker/Django/PostgreSQL integration and managed Queue delivery.

## Receipt States

Each run persists a bounded receipt in Durable Object storage (up to 20 recent slots) and emits structured JSON logs with `event: "readerpod_synthetic_linux"`.

| Field | Values |
|---|---|
| `status` | `not_invoked`, `running`, `passed`, `failed`, `timed_out` |
| `command` | `not_invoked`, `pending`, `passed`, `startup_failed`, `exec_failed`, `command_failed`, `timed_out` |
| `cleanup` | `not_applicable`, `pending`, `confirmed`, `unconfirmed` |
| `passed` | `true` only when `command === "passed"` **and** `cleanup === "confirmed"` |

- Every state-backed receipt and log carries its persisted `slot`, `cron`, `image`, `claimedAt`, `finishedAt`, `closedAt`, `exitCode`, `errorCode`, `cleanupError`, and `cleanupAttempts` (never bound to a reset `held-job.mjs` slot).
- If a scheduled trigger fires while dormant or outside the approved slot/cron/lateness window, the Worker emits `stage: "skipped"` with an explicit `reason` (`disabled`, `invalid_job`, `slot_mismatch`, `cron_mismatch`, `too_early`, `too_late`) instead of failing silently.
- If `destroy()` or `inspect()` fails, an alarm retries **cleanup only** (never re-executing the command) up to 5 attempts. If teardown still cannot be confirmed, the receipt closes with `cleanup: "unconfirmed"` and `passed: false`, and subsequent slots are blocked until teardown is verified.

## Inspecting Results & Teardown

A smoke run counts as passed **only** when the receipt for the approved `slot` and `cron` has `status: "passed"`, `command: "passed"`, `cleanup: "confirmed"`, and `passed: true`, followed by an independent check that the temporary cron schedule is cleared and zero active container instances remain.

Operators can inspect results in three read-only ways (none of them start or wake a container):

1. **Cloudflare Workers Logs** (`invocation_logs` and `traces` are enabled in `wrangler.jsonc`): filter for `event: "readerpod_synthetic_linux"` matching the approved `slot` and `cron` (`invoked` -> `claimed` -> `smoke_passed` / `smoke_failed` / `cleanup_unconfirmed`).
2. **Durable Object RPC**: call `SYNTHETIC_LINUX.getByName("readerpod-synthetic-linux-v1").getReceipt(slot)` (or omit `slot` for the latest receipt).
3. **Optional token-protected HTTP readback**: `fetch` returns `404` whenever the `QA_RECEIPT_TOKEN` secret is unset. If an operator configures `QA_RECEIPT_TOKEN` as a Worker secret and attaches a temporary private route, `GET /receipt` (or `GET /receipt?slot=<epoch_ms>`) with `Authorization: Bearer <token>` returns the stored JSON receipt (`Cache-Control: no-store`). Non-`GET` methods are rejected (`405`).

## Local Verification

```bash
cd infra
node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/cloudflare-sandbox-smoke.test.mjs
```
