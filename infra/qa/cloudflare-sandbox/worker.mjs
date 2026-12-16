import { DurableObject } from "cloudflare:workers";
import { JOB } from "./held-job.mjs";

export const SINGLETON_NAME = "readerpod-synthetic-linux-v1";
export const DEFAULT_IMAGE = "cloudflare/debian-trixie";
export const SMOKE_COMMAND = Object.freeze(["/usr/bin/uname", "-s"]);
export const EXPECTED_STDOUT = "Linux\n";

const STORAGE_KEY = "state";
const MAX_STORED_RECEIPTS = 20;
const MAX_LATENESS_MS = 120_000;
const IDLE_TIMEOUT_MS = 30_000;
const LIFETIME_MS = 45_000;
const EXEC_TIMEOUT_MS = 20_000;
const CLEANUP_RETRY_DELAY_MS = 10_000;
const MAX_CLEANUP_ATTEMPTS = 5;
const MAX_STDOUT_BYTES = 16;
const CONTAINER_ENTRYPOINT = Object.freeze([
  "/usr/bin/timeout", "--kill-after=5s", "35s", "/usr/bin/sleep", "infinity",
]);

const KNOWN_INTERNAL_ERRORS = new Set(["no_container", "container_still_running"]);
const SAFE_PROP_CODE_RE = /^[A-Za-z0-9_.-]{1,48}$/;
const SAFE_NAME_RE = /^[A-Za-z][A-Za-z0-9_]{0,47}$/;

const emptyStore = () => ({ activeSlot: null, latestSlot: null, receipts: {} });

function normalizeLegacyState(raw) {
  const slot = Number.isSafeInteger(raw.slot) && raw.slot > 0 ? raw.slot : null;
  if (slot === null) return emptyStore();
  const cmdMap = {
    verified: "passed",
    startup_or_exec_failed: "exec_failed",
    command_failed: "command_failed",
    timed_out: "timed_out",
    unknown: "pending",
  };
  const command = cmdMap[raw.command] ?? "pending";
  const cleanup = raw.cleanup === "confirmed" ? "confirmed" : raw.phase === "claimed" ? "pending" : "unconfirmed";
  const passed = command === "passed" && cleanup === "confirmed";
  const status = cleanup === "pending" ? "running" : passed ? "passed" : command === "timed_out" ? "timed_out" : "failed";
  const receipt = {
    status,
    slot,
    cron: typeof raw.cron === "string" ? raw.cron : null,
    image: typeof raw.image === "string" ? raw.image : DEFAULT_IMAGE,
    command,
    cleanup,
    passed,
    exitCode: null,
    errorCode: null,
    cleanupError: cleanup === "unconfirmed" ? "legacy_unconfirmed" : null,
    cleanupAttempts: cleanup === "pending" ? 0 : 1,
    claimedAt: Number.isSafeInteger(raw.claimedAt) ? raw.claimedAt : null,
    deadline: Number.isSafeInteger(raw.deadline) ? raw.deadline : null,
    finishedAt: Number.isSafeInteger(raw.closedAt) ? raw.closedAt : null,
    closedAt: Number.isSafeInteger(raw.closedAt) ? raw.closedAt : null,
  };
  return {
    activeSlot: cleanup === "pending" ? slot : null,
    latestSlot: slot,
    receipts: { [String(slot)]: receipt },
  };
}

function toPublicReceipt(r) {
  return {
    status: r.status,
    slot: r.slot,
    cron: r.cron ?? null,
    image: r.image ?? null,
    command: r.command,
    cleanup: r.cleanup,
    passed: Boolean(r.passed),
    exitCode: Number.isInteger(r.exitCode) ? r.exitCode : null,
    errorCode: r.errorCode ?? null,
    cleanupError: r.cleanupError ?? null,
    cleanupAttempts: Number.isInteger(r.cleanupAttempts) ? r.cleanupAttempts : 0,
    claimedAt: Number.isSafeInteger(r.claimedAt) ? r.claimedAt : null,
    finishedAt: Number.isSafeInteger(r.finishedAt) ? r.finishedAt : null,
    closedAt: Number.isSafeInteger(r.closedAt) ? r.closedAt : null,
  };
}

export function notInvokedReceipt(slot = null) {
  return {
    status: "not_invoked",
    slot: Number.isSafeInteger(slot) && slot > 0 ? slot : null,
    cron: null,
    image: null,
    command: "not_invoked",
    cleanup: "not_applicable",
    passed: false,
    exitCode: null,
    errorCode: null,
    cleanupError: null,
    cleanupAttempts: 0,
    claimedAt: null,
    finishedAt: null,
    closedAt: null,
  };
}

function putReceipt(store, receipt, { activeSlot }) {
  const nextReceipts = { ...store.receipts, [String(receipt.slot)]: receipt };
  const keys = Object.keys(nextReceipts);
  if (keys.length > MAX_STORED_RECEIPTS) {
    const keep = new Set([activeSlot, receipt.slot].filter(Number.isSafeInteger).map(String));
    const evictable = keys
      .filter((k) => !keep.has(k))
      .sort((a, b) => (nextReceipts[a]?.claimedAt ?? 0) - (nextReceipts[b]?.claimedAt ?? 0));
    while (Object.keys(nextReceipts).length > MAX_STORED_RECEIPTS && evictable.length > 0) {
      delete nextReceipts[evictable.shift()];
    }
  }
  return { activeSlot, latestSlot: receipt.slot, receipts: nextReceipts };
}

function sanitizeErrorCode(err, fallback) {
  if (err && typeof err === "object") {
    if (typeof err.message === "string" && KNOWN_INTERNAL_ERRORS.has(err.message)) return err.message;
    if (typeof err.code === "string" && SAFE_PROP_CODE_RE.test(err.code)) return `${fallback}:${err.code}`;
    if (typeof err.name === "string" && SAFE_NAME_RE.test(err.name) && err.name !== "Error") {
      return `${fallback}:${err.name}`;
    }
  }
  return fallback;
}

function emitStructuredLog(logger, stage, fields, now) {
  logger(JSON.stringify({ event: "readerpod_synthetic_linux", stage, at: now(), ...fields }));
}

export function evaluateSchedule(event, job = JOB, now = Date.now, maxLatenessMs = MAX_LATENESS_MS) {
  if (!job?.enabled) return { ok: false, reason: "disabled" };
  if (!Number.isSafeInteger(job.slot) || job.slot <= 0 || typeof job.cron !== "string" || !job.cron) {
    return { ok: false, reason: "invalid_job" };
  }
  if (event?.scheduledTime !== job.slot) return { ok: false, reason: "slot_mismatch" };
  if (event?.cron !== job.cron) return { ok: false, reason: "cron_mismatch" };
  const current = now();
  if (current < job.slot) return { ok: false, reason: "too_early" };
  if (current - job.slot > maxLatenessMs) return { ok: false, reason: "too_late" };
  return { ok: true, reason: null };
}

function timingSafeEqualBytes(a, b) {
  if (a.byteLength !== b.byteLength) return false;
  if (typeof crypto?.subtle?.timingSafeEqual === "function") return crypto.subtle.timingSafeEqual(a, b);
  let diff = 0;
  for (let i = 0; i < a.byteLength; i += 1) diff |= a[i] ^ b[i];
  return diff === 0;
}

async function verifyBearerToken(authHeader, expectedToken) {
  if (typeof authHeader !== "string" || !authHeader.startsWith("Bearer ")) return false;
  const provided = authHeader.slice("Bearer ".length).trim();
  if (!provided) return false;
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(provided)),
    crypto.subtle.digest("SHA-256", enc.encode(expectedToken)),
  ]);
  return timingSafeEqualBytes(new Uint8Array(a), new Uint8Array(b));
}

function parseSlotQuery(rawSlot) {
  if (rawSlot === null) return { ok: true, slot: null };
  if (!/^\d+$/.test(rawSlot)) return { ok: false, slot: null };
  const parsed = Number(rawSlot);
  return Number.isSafeInteger(parsed) && parsed > 0 ? { ok: true, slot: parsed } : { ok: false, slot: null };
}

function decodeBoundedStdout(rawStdout) {
  const bytes = rawStdout instanceof ArrayBuffer
    ? new Uint8Array(rawStdout)
    : ArrayBuffer.isView(rawStdout)
      ? new Uint8Array(rawStdout.buffer, rawStdout.byteOffset, rawStdout.byteLength)
      : null;
  return bytes && bytes.byteLength <= MAX_STDOUT_BYTES ? new TextDecoder().decode(bytes) : null;
}

export class SyntheticLinux extends DurableObject {
  #job;
  #now;
  #logger;
  #maxLatenessMs;
  #idleMs;
  #lifetimeMs;
  #execTimeoutMs;
  #cleanupRetryDelayMs;
  #maxCleanupAttempts;
  #createAbortSignal;

  constructor(ctx, env, options = {}) {
    super(ctx, env);
    this.#job = options.job ?? JOB;
    this.#now = options.now ?? Date.now;
    this.#logger = options.logger ?? console.log;
    this.#maxLatenessMs = options.maxLatenessMs ?? MAX_LATENESS_MS;
    this.#idleMs = options.idleMs ?? IDLE_TIMEOUT_MS;
    this.#lifetimeMs = options.lifetimeMs ?? LIFETIME_MS;
    this.#execTimeoutMs = options.execTimeoutMs ?? EXEC_TIMEOUT_MS;
    this.#cleanupRetryDelayMs = options.cleanupRetryDelayMs ?? CLEANUP_RETRY_DELAY_MS;
    this.#maxCleanupAttempts = options.maxCleanupAttempts ?? MAX_CLEANUP_ATTEMPTS;
    this.#createAbortSignal = options.createAbortSignal ?? ((ms) => AbortSignal.timeout(ms));
  }

  async #loadStore() {
    const raw = await this.ctx.storage.get(STORAGE_KEY);
    if (!raw || typeof raw !== "object") return { exists: false, store: emptyStore() };
    if (raw.receipts && typeof raw.receipts === "object") {
      return {
        exists: true,
        store: {
          activeSlot: Number.isSafeInteger(raw.activeSlot) ? raw.activeSlot : null,
          latestSlot: Number.isSafeInteger(raw.latestSlot) ? raw.latestSlot : null,
          receipts: { ...raw.receipts },
        },
      };
    }
    return { exists: true, store: typeof raw.phase === "string" ? normalizeLegacyState(raw) : emptyStore() };
  }

  #log(stage, record) {
    emitStructuredLog(this.#logger, stage, record, this.#now);
  }

  async #finalizeUnconfirmed(store, pendingReceipt, cleanupError) {
    const receipt = {
      ...pendingReceipt,
      status: pendingReceipt.command === "timed_out" ? "timed_out" : "failed",
      cleanup: "unconfirmed",
      cleanupError,
      passed: false,
      closedAt: this.#now(),
    };
    await this.ctx.storage.put(STORAGE_KEY, putReceipt(store, receipt, { activeSlot: null }));
    try {
      await this.ctx.storage.deleteAlarm();
    } catch {
      // Stale alarms are safe no-ops once activeSlot is cleared.
    }
    const pub = toPublicReceipt(receipt);
    this.#log("cleanup_unconfirmed", pub);
    return { confirmed: false, receipt: pub };
  }

  // Pure read-only receipt lookup. Never starts, inspects, or wakes a container.
  async getReceipt(slot = null) {
    const { store } = await this.#loadStore();
    if (slot !== null && slot !== undefined) {
      const found = store.receipts[String(slot)];
      return found ? toPublicReceipt(found) : notInvokedReceipt(slot);
    }
    const latest = store.latestSlot !== null ? store.receipts[String(store.latestSlot)] : null;
    return latest ? toPublicReceipt(latest) : notInvokedReceipt(null);
  }

  async run(expectedSlot) {
    const job = this.#job;
    const now = this.#now;
    const image = typeof job?.image === "string" && job.image ? job.image : DEFAULT_IMAGE;

    if (!job?.enabled || !Number.isSafeInteger(job.slot) || job.slot <= 0 || !job.cron) {
      this.#log("skipped", {
        slot: Number.isSafeInteger(job?.slot) && job.slot > 0 ? job.slot : null,
        cron: job?.cron || null,
        reason: "disabled",
      });
      return this.getReceipt(expectedSlot ?? null);
    }
    if (expectedSlot !== undefined && expectedSlot !== job.slot) {
      this.#log("skipped", { slot: expectedSlot, expectedSlot: job.slot, cron: job.cron, reason: "slot_mismatch" });
      return this.getReceipt(expectedSlot);
    }

    const container = this.ctx.container;
    if (!container) {
      this.#log("skipped", { slot: job.slot, cron: job.cron, image, reason: "no_container" });
      return this.getReceipt(job.slot);
    }

    const skip = (reason, extra = {}, receipt = null) => {
      this.#log("skipped", { slot: job.slot, cron: job.cron, image, reason, ...extra });
      return { claimed: false, receipt };
    };

    const claimOutcome = await this.ctx.blockConcurrencyWhile(async () => {
      const claimedAt = now();
      if (claimedAt < job.slot) return skip("too_early");
      if (claimedAt - job.slot > this.#maxLatenessMs) return skip("too_late");

      const { exists, store } = await this.#loadStore();
      const existingForSlot = store.receipts[String(job.slot)];
      if (existingForSlot) return skip("already_claimed", {}, toPublicReceipt(existingForSlot));
      if (store.activeSlot !== null) return skip("cleanup_pending", { activeSlot: store.activeSlot });

      const unconfirmed = Object.values(store.receipts).find((r) => r?.cleanup === "unconfirmed");
      if (unconfirmed) return skip("previous_cleanup_unconfirmed", { previousSlot: unconfirmed.slot });
      if (await container.inspect()) return skip("container_already_running");

      const deadline = claimedAt + this.#lifetimeMs;
      const claim = {
        status: "running",
        slot: job.slot,
        cron: job.cron,
        image,
        command: "pending",
        cleanup: "pending",
        passed: false,
        exitCode: null,
        errorCode: null,
        cleanupError: null,
        cleanupAttempts: 0,
        claimedAt,
        deadline,
        finishedAt: null,
        closedAt: null,
      };
      await this.ctx.storage.put(STORAGE_KEY, putReceipt(store, claim, { activeSlot: job.slot }));

      try {
        await this.ctx.storage.setAlarm(deadline);
      } catch (err) {
        // Roll back the claim if alarm registration fails so the DO cannot wedge.
        if (exists) await this.ctx.storage.put(STORAGE_KEY, store);
        else await this.ctx.storage.delete(STORAGE_KEY);
        this.#log("claim_failed", {
          slot: job.slot,
          cron: job.cron,
          image,
          errorCode: sanitizeErrorCode(err, "alarm_registration_failed"),
        });
        return { claimed: false, receipt: null };
      }

      this.#log("claimed", toPublicReceipt(claim));
      return { claimed: true, slot: job.slot, deadline };
    });

    if (!claimOutcome.claimed) return claimOutcome.receipt ?? this.getReceipt(job.slot);

    let command = "startup_failed";
    let exitCode = null;
    let errorCode = null;
    let executionSignal;
    let started = false;

    try {
      if (now() >= claimOutcome.deadline) {
        command = "timed_out";
        errorCode = "deadline_exceeded";
      } else {
        container.start({ image, instance: "lite", entrypoint: CONTAINER_ENTRYPOINT, enableInternet: false });
        await container.setInactivityTimeout(this.#idleMs);
        started = true;

        const remaining = claimOutcome.deadline - now();
        if (remaining <= 0) {
          command = "timed_out";
          errorCode = "deadline_exceeded";
        } else {
          command = "exec_failed";
          executionSignal = this.#createAbortSignal(Math.min(this.#execTimeoutMs, remaining));
          const handle = await container.exec(SMOKE_COMMAND, { signal: executionSignal });
          const out = await handle.output();
          exitCode = Number.isInteger(out?.exitCode) ? out.exitCode : null;

          if (executionSignal.aborted || now() >= claimOutcome.deadline) {
            command = "timed_out";
            errorCode = "exec_timeout";
          } else if (exitCode === 0 && decodeBoundedStdout(out?.stdout) === EXPECTED_STDOUT) {
            command = "passed";
            errorCode = null;
          } else {
            command = "command_failed";
            errorCode = exitCode !== 0 ? "nonzero_exit" : "unexpected_output";
          }
        }
      }
    } catch (err) {
      if (executionSignal?.aborted || now() >= claimOutcome.deadline) {
        command = "timed_out";
        errorCode = "exec_timeout";
      } else {
        command = started ? "exec_failed" : "startup_failed";
        errorCode = sanitizeErrorCode(err, command);
      }
    } finally {
      await this.reap({ slot: claimOutcome.slot, command, exitCode, errorCode, finishedAt: now() });
    }

    return this.getReceipt(claimOutcome.slot);
  }

  async reap(observedResult = null) {
    return this.ctx.blockConcurrencyWhile(async () => {
      const { store } = await this.#loadStore();
      const targetSlot = observedResult?.slot ?? store.activeSlot;
      if (targetSlot === null || targetSlot === undefined) return { confirmed: true, receipt: null };

      const existing = store.receipts[String(targetSlot)];
      if (!existing || existing.cleanup !== "pending") {
        return {
          confirmed: existing?.cleanup === "confirmed",
          receipt: existing ? toPublicReceipt(existing) : null,
        };
      }

      const now = this.#now;
      const attempt = (Number.isInteger(existing.cleanupAttempts) ? existing.cleanupAttempts : 0) + 1;

      // Preserve the first observed command outcome; alarm retries only clean up
      // and never overwrite an earlier command result or re-run the command.
      let { command, exitCode, errorCode, finishedAt } = existing;
      if (command === "pending") {
        if (observedResult?.command && observedResult.command !== "pending") {
          command = observedResult.command;
          exitCode = Number.isInteger(observedResult.exitCode) ? observedResult.exitCode : null;
          errorCode = observedResult.errorCode ?? null;
          finishedAt = Number.isSafeInteger(observedResult.finishedAt) ? observedResult.finishedAt : now();
        } else {
          const timedOut = Number.isSafeInteger(existing.deadline) && now() >= existing.deadline;
          command = timedOut ? "timed_out" : "exec_failed";
          errorCode = timedOut ? "deadline_exceeded" : "worker_interrupted";
          finishedAt = now();
        }
      }

      const pendingReceipt = {
        ...existing,
        command,
        exitCode,
        errorCode,
        finishedAt,
        cleanup: "pending",
        cleanupAttempts: attempt,
      };
      await this.ctx.storage.put(STORAGE_KEY, putReceipt(store, pendingReceipt, { activeSlot: existing.slot }));

      const container = this.ctx.container;
      try {
        if (!container) throw new Error("no_container");
        await container.destroy();
        if (await container.inspect()) throw new Error("container_still_running");

        const passed = command === "passed";
        const closedReceipt = {
          ...pendingReceipt,
          status: passed ? "passed" : command === "timed_out" ? "timed_out" : "failed",
          cleanup: "confirmed",
          cleanupError: null,
          passed,
          closedAt: now(),
        };
        await this.ctx.storage.put(STORAGE_KEY, putReceipt(store, closedReceipt, { activeSlot: null }));
        try {
          await this.ctx.storage.deleteAlarm();
        } catch {
          // Receipt is already terminal; any stale alarm firing later is a safe no-op.
        }
        const pub = toPublicReceipt(closedReceipt);
        this.#log(passed ? "smoke_passed" : "smoke_failed", pub);
        return { confirmed: true, receipt: pub };
      } catch (err) {
        const cleanupError = sanitizeErrorCode(err, "destroy_failed");
        if (attempt >= this.#maxCleanupAttempts) {
          return this.#finalizeUnconfirmed(store, pendingReceipt, cleanupError);
        }
        try {
          await this.ctx.storage.setAlarm(now() + this.#cleanupRetryDelayMs);
        } catch (alarmErr) {
          return this.#finalizeUnconfirmed(
            store,
            pendingReceipt,
            sanitizeErrorCode(alarmErr, "retry_alarm_failed"),
          );
        }
        const retryReceipt = { ...pendingReceipt, cleanup: "pending", cleanupError, passed: false };
        await this.ctx.storage.put(STORAGE_KEY, putReceipt(store, retryReceipt, { activeSlot: existing.slot }));
        const pub = toPublicReceipt(retryReceipt);
        this.#log("cleanup_retry_scheduled", pub);
        return { confirmed: false, receipt: pub };
      }
    });
  }

  async alarm() {
    await this.reap(null);
  }
}

export function createWorkerHandlers(options = {}) {
  const job = options.job ?? JOB;
  const now = options.now ?? Date.now;
  const logger = options.logger ?? console.log;
  const maxLatenessMs = options.maxLatenessMs ?? MAX_LATENESS_MS;

  return {
    async fetch(request, env) {
      const token = typeof env?.QA_RECEIPT_TOKEN === "string" ? env.QA_RECEIPT_TOKEN.trim() : "";
      if (!token) return new Response(null, { status: 404 });

      const url = new URL(request.url);
      if (url.pathname !== "/receipt" && url.pathname !== "/receipt/") {
        return new Response(null, { status: 404 });
      }
      if (request.method !== "GET") {
        return new Response(null, { status: 405, headers: { Allow: "GET" } });
      }
      if (!await verifyBearerToken(request.headers.get("Authorization"), token)) {
        return Response.json({ error: "unauthorized" }, { status: 401, headers: { "Cache-Control": "no-store" } });
      }
      const parsedSlot = parseSlotQuery(url.searchParams.get("slot"));
      if (!parsedSlot.ok) {
        return Response.json({ error: "invalid_slot" }, { status: 400, headers: { "Cache-Control": "no-store" } });
      }
      if (!env?.SYNTHETIC_LINUX) {
        return Response.json({ error: "binding_unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
      }

      const receipt = await env.SYNTHETIC_LINUX.getByName(SINGLETON_NAME).getReceipt(parsedSlot.slot);
      return Response.json(receipt, { status: 200, headers: { "Cache-Control": "no-store" } });
    },

    async scheduled(event, env) {
      const verdict = evaluateSchedule(event, job, now, maxLatenessMs);
      if (!verdict.ok) {
        emitStructuredLog(logger, "skipped", {
          reason: verdict.reason,
          slot: Number.isSafeInteger(event?.scheduledTime) ? event.scheduledTime : null,
          expectedSlot: Number.isSafeInteger(job?.slot) && job.slot > 0 ? job.slot : null,
          cron: typeof event?.cron === "string" ? event.cron : null,
        }, now);
        return { invoked: false, reason: verdict.reason, receipt: null };
      }

      const image = typeof job.image === "string" && job.image ? job.image : DEFAULT_IMAGE;
      emitStructuredLog(logger, "invoked", { slot: job.slot, cron: job.cron, image }, now);
      const receipt = await env.SYNTHETIC_LINUX.getByName(SINGLETON_NAME).run(job.slot);
      return { invoked: true, reason: null, receipt };
    },
  };
}

export default createWorkerHandlers();
