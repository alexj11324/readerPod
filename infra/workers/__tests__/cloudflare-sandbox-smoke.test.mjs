import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import { JOB } from "../../qa/cloudflare-sandbox/held-job.mjs";
import defaultWorker, {
  DEFAULT_IMAGE,
  EXPECTED_STDOUT,
  SINGLETON_NAME,
  SMOKE_COMMAND,
  SyntheticLinux,
  createWorkerHandlers,
  notInvokedReceipt,
} from "../../qa/cloudflare-sandbox/worker.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SANDBOX_DIR = path.resolve(__dirname, "../../qa/cloudflare-sandbox");

function createFakeStorage(overrides = {}) {
  const data = new Map();
  let alarm = null;
  let putCalls = 0;
  let setAlarmCalls = 0;
  let deleteAlarmCalls = 0;

  return {
    data,
    get alarm() {
      return alarm;
    },
    get stats() {
      return { putCalls, setAlarmCalls, deleteAlarmCalls };
    },
    async get(key) {
      const value = data.get(key);
      return value === undefined ? undefined : structuredClone(value);
    },
    async put(key, value) {
      putCalls += 1;
      if (overrides.onPut) {
        await overrides.onPut(key, value, putCalls);
      }
      data.set(key, structuredClone(value));
    },
    async delete(key) {
      return data.delete(key);
    },
    async setAlarm(timestamp) {
      setAlarmCalls += 1;
      if (overrides.onSetAlarm) {
        await overrides.onSetAlarm(timestamp, setAlarmCalls);
      }
      alarm = timestamp;
    },
    async deleteAlarm() {
      deleteAlarmCalls += 1;
      if (overrides.onDeleteAlarm) {
        await overrides.onDeleteAlarm(deleteAlarmCalls);
      }
      alarm = null;
    },
  };
}

function createFakeContainer(overrides = {}) {
  let running = Boolean(overrides.initiallyRunning);
  const startArgs = [];
  const execCalls = [];
  let inactivityTimeoutMs = null;
  let starts = 0;
  let execs = 0;
  let destroys = 0;
  let inspects = 0;

  return {
    get running() {
      return running;
    },
    get startArgs() {
      return startArgs;
    },
    get execCalls() {
      return execCalls;
    },
    get inactivityTimeoutMs() {
      return inactivityTimeoutMs;
    },
    get counts() {
      return { starts, execs, destroys, inspects };
    },
    start(options) {
      starts += 1;
      startArgs.push(options);
      if (overrides.onStart) {
        overrides.onStart(options, starts);
      }
      running = true;
    },
    async setInactivityTimeout(ms) {
      inactivityTimeoutMs = ms;
      if (overrides.onSetInactivityTimeout) {
        await overrides.onSetInactivityTimeout(ms);
      }
    },
    async exec(cmd, options) {
      execs += 1;
      execCalls.push({ cmd, options });
      if (overrides.onExec) {
        return overrides.onExec(cmd, options, execs);
      }
      return {
        async output() {
          return {
            exitCode: 0,
            stdout: new TextEncoder().encode(EXPECTED_STDOUT).buffer,
            stderr: new ArrayBuffer(0),
          };
        },
      };
    },
    async destroy() {
      destroys += 1;
      if (overrides.onDestroy) {
        await overrides.onDestroy(destroys);
      }
      running = false;
    },
    async inspect() {
      inspects += 1;
      if (overrides.onInspect) {
        return overrides.onInspect(inspects, running);
      }
      return running ? { image: startArgs.at(-1)?.image ?? DEFAULT_IMAGE, labels: {} } : null;
    },
  };
}

function createFakeCtx(storage, container) {
  return {
    storage,
    container,
    async blockConcurrencyWhile(fn) {
      return fn();
    },
  };
}

function createEnvWithDO(doInstance, extra = {}) {
  const lookups = [];
  return {
    lookups,
    SYNTHETIC_LINUX: {
      getByName(name) {
        lookups.push(name);
        assert.equal(name, SINGLETON_NAME);
        return doInstance;
      },
    },
    ...extra,
  };
}

function createLogCollector() {
  const entries = [];
  const logger = (line) => {
    entries.push(JSON.parse(line));
  };
  return { entries, logger };
}

describe("Isolated Cloudflare Linux Smoke (Issue #346 / PR #348)", () => {
  it("stays dormant and isolated by default in held-job.mjs, wrangler.jsonc, and default export", async () => {
    assert.equal(Object.isFrozen(JOB), true);
    assert.deepEqual(JOB, {
      enabled: false,
      slot: 0,
      cron: "",
      image: DEFAULT_IMAGE,
    });

    const wrangler = JSON.parse(fs.readFileSync(path.join(SANDBOX_DIR, "wrangler.jsonc"), "utf8"));
    assert.equal(wrangler.name, "readerpod-synthetic-linux");
    assert.equal(wrangler.workers_dev, false);
    assert.equal(wrangler.preview_urls, false);
    assert.deepEqual(wrangler.triggers?.crons, []);
    assert.equal(wrangler.observability?.enabled, true);
    assert.equal(wrangler.observability?.logs?.enabled, true);
    assert.equal(wrangler.observability?.logs?.invocation_logs, true);
    assert.equal(wrangler.observability?.traces?.enabled, true);
    assert.equal(wrangler.routes, undefined);
    assert.equal(wrangler.r2_buckets, undefined);
    assert.equal(wrangler.queues, undefined);
    assert.equal(wrangler.workflows, undefined);
    assert.equal(wrangler.ai, undefined);
    assert.equal(wrangler.send_email, undefined);

    const resp = await defaultWorker.fetch(new Request("https://qa.internal/receipt"), {});
    assert.equal(resp.status, 404);

    let doCalled = false;
    const schedResult = await defaultWorker.scheduled(
      { scheduledTime: 1_765_888_200_000, cron: "30 12 16 12 *" },
      {
        SYNTHETIC_LINUX: {
          getByName() {
            doCalled = true;
            throw new Error("should_not_invoke_when_disabled");
          },
        },
      },
    );
    assert.equal(doCalled, false);
    assert.deepEqual(schedResult, {
      invoked: false,
      reason: "disabled",
      receipt: null,
    });
  });

  it("reports not_invoked cleanly before any run without touching container APIs", async () => {
    const storage = createFakeStorage();
    const container = createFakeContainer();
    const logs = createLogCollector();
    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { logger: logs.logger });

    const latest = await stub.getReceipt();
    assert.deepEqual(latest, notInvokedReceipt(null));
    const bySlot = await stub.getReceipt(1_765_888_200_000);
    assert.deepEqual(bySlot, notInvokedReceipt(1_765_888_200_000));
    assert.deepEqual(container.counts, { starts: 0, execs: 0, destroys: 0, inspects: 0 });
    assert.equal(logs.entries.length, 0);
  });

  it("emits explicit skipped reasons for disabled, invalid_job, slot_mismatch, cron_mismatch, too_early, and too_late", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    const cases = [
      {
        name: "disabled",
        job: { enabled: false, slot, cron, image: DEFAULT_IMAGE },
        event: { scheduledTime: slot, cron },
        now: () => slot + 1_000,
        expectedReason: "disabled",
      },
      {
        name: "invalid_job",
        job: { enabled: true, slot: 0, cron: "", image: DEFAULT_IMAGE },
        event: { scheduledTime: slot, cron },
        now: () => slot + 1_000,
        expectedReason: "invalid_job",
      },
      {
        name: "slot_mismatch",
        job: { enabled: true, slot, cron, image: DEFAULT_IMAGE },
        event: { scheduledTime: slot + 60_000, cron },
        now: () => slot + 1_000,
        expectedReason: "slot_mismatch",
      },
      {
        name: "cron_mismatch",
        job: { enabled: true, slot, cron, image: DEFAULT_IMAGE },
        event: { scheduledTime: slot, cron: "*/15 * * * *" },
        now: () => slot + 1_000,
        expectedReason: "cron_mismatch",
      },
      {
        name: "too_early",
        job: { enabled: true, slot, cron, image: DEFAULT_IMAGE },
        event: { scheduledTime: slot, cron },
        now: () => slot - 1,
        expectedReason: "too_early",
      },
      {
        name: "too_late",
        job: { enabled: true, slot, cron, image: DEFAULT_IMAGE },
        event: { scheduledTime: slot, cron },
        now: () => slot + 120_001,
        expectedReason: "too_late",
      },
    ];

    for (const tc of cases) {
      const logs = createLogCollector();
      const worker = createWorkerHandlers({
        job: tc.job,
        now: tc.now,
        logger: logs.logger,
      });
      let invoked = false;
      const result = await worker.scheduled(tc.event, {
        SYNTHETIC_LINUX: {
          getByName() {
            invoked = true;
            throw new Error("should_not_be_called");
          },
        },
      });
      assert.equal(invoked, false, tc.name);
      assert.deepEqual(result, { invoked: false, reason: tc.expectedReason, receipt: null }, tc.name);
      assert.equal(logs.entries.length, 1, tc.name);
      assert.equal(logs.entries[0].event, "readerpod_synthetic_linux", tc.name);
      assert.equal(logs.entries[0].stage, "skipped", tc.name);
      assert.equal(logs.entries[0].reason, tc.expectedReason, tc.name);
    }
  });

  it("records verified success + confirmed cleanup using real /usr/bin/uname -s output and deletes alarm", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 500;
    const now = () => {
      clock += 250;
      return clock;
    };
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    const storage = createFakeStorage();
    const logs = createLogCollector();
    const container = createFakeContainer({
      onExec(cmd) {
        assert.deepEqual(cmd, SMOKE_COMMAND);
        const proc = spawnSync(cmd[0], cmd.slice(1));
        assert.equal(proc.error, undefined);
        const stdoutCopy = new Uint8Array(proc.stdout);
        return {
          async output() {
            return {
              exitCode: proc.status,
              stdout: stdoutCopy.buffer,
              stderr: new ArrayBuffer(0),
            };
          },
        };
      },
    });

    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });
    const worker = createWorkerHandlers({ job, now, logger: logs.logger });
    const env = createEnvWithDO(stub);

    const outcome = await worker.scheduled({ scheduledTime: slot, cron }, env);
    assert.equal(outcome.invoked, true);
    assert.equal(outcome.reason, null);

    const receipt = outcome.receipt;
    assert.equal(receipt.status, "passed");
    assert.equal(receipt.command, "passed");
    assert.equal(receipt.cleanup, "confirmed");
    assert.equal(receipt.passed, true);
    assert.equal(receipt.slot, slot);
    assert.equal(receipt.cron, cron);
    assert.equal(receipt.image, DEFAULT_IMAGE);
    assert.equal(receipt.exitCode, 0);
    assert.equal(receipt.errorCode, null);
    assert.equal(receipt.cleanupError, null);
    assert.equal(receipt.cleanupAttempts, 1);
    assert.ok(receipt.claimedAt > slot);
    assert.ok(receipt.finishedAt >= receipt.claimedAt);
    assert.ok(receipt.closedAt >= receipt.finishedAt);

    assert.equal(container.startArgs.length, 1);
    assert.equal(container.startArgs[0].image, DEFAULT_IMAGE);
    assert.equal(container.startArgs[0].instance, "lite");
    assert.equal(container.startArgs[0].enableInternet, false);
    assert.equal(container.inactivityTimeoutMs, 30_000);
    assert.deepEqual(container.counts, { starts: 1, execs: 1, destroys: 1, inspects: 2 });
    assert.equal(storage.alarm, null);

    assert.deepEqual(
      logs.entries.map((entry) => entry.stage),
      ["invoked", "claimed", "smoke_passed"],
    );
    assert.equal(logs.entries[2].slot, slot);
    assert.equal(logs.entries[2].cron, cron);
    assert.equal(logs.entries[2].passed, true);

    const readBack = await stub.getReceipt(slot);
    assert.deepEqual(readBack, receipt);
  });

  it("records startup_failed + confirmed cleanup without leaking exception messages", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 1_000;
    const now = () => (clock += 100);
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    const storage = createFakeStorage();
    const logs = createLogCollector();
    const container = createFakeContainer({
      onStart() {
        throw new TypeError("secret_internal_url=https://internal.local/token");
      },
    });

    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });
    const receipt = await stub.run(slot);

    assert.equal(receipt.status, "failed");
    assert.equal(receipt.command, "startup_failed");
    assert.equal(receipt.cleanup, "confirmed");
    assert.equal(receipt.passed, false);
    assert.equal(receipt.exitCode, null);
    assert.equal(receipt.errorCode, "startup_failed:TypeError");
    assert.equal(receipt.cleanupError, null);
    assert.equal(receipt.cleanupAttempts, 1);
    assert.equal(storage.alarm, null);
    assert.deepEqual(container.counts, { starts: 1, execs: 0, destroys: 1, inspects: 2 });

    const serializedLogs = JSON.stringify(logs.entries);
    assert.equal(serializedLogs.includes("secret_internal_url"), false);
    assert.equal(serializedLogs.includes("internal.local"), false);
  });

  it("records exec_failed + confirmed cleanup with bounded error code", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 1_000;
    const now = () => (clock += 100);
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    const storage = createFakeStorage();
    const logs = createLogCollector();
    const container = createFakeContainer({
      onExec() {
        const err = new Error("do not expose this raw message");
        err.code = "ECONNRESET";
        throw err;
      },
    });

    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });
    const receipt = await stub.run(slot);

    assert.equal(receipt.status, "failed");
    assert.equal(receipt.command, "exec_failed");
    assert.equal(receipt.cleanup, "confirmed");
    assert.equal(receipt.passed, false);
    assert.equal(receipt.errorCode, "exec_failed:ECONNRESET");
    assert.equal(storage.alarm, null);
    assert.equal(JSON.stringify(logs.entries).includes("do not expose"), false);
  });

  it("records command_failed + confirmed cleanup for nonzero exit, wrong stdout, and oversized stdout", async () => {
    const slotBase = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    const subcases = [
      {
        label: "nonzero_exit",
        exitCode: 2,
        stdout: "Linux\n",
        expectedErrorCode: "nonzero_exit",
      },
      {
        label: "unexpected_output",
        exitCode: 0,
        stdout: "Darwin\n",
        expectedErrorCode: "unexpected_output",
      },
      {
        label: "oversized_output",
        exitCode: 0,
        stdout: "Linux\n0123456789abcdef",
        expectedErrorCode: "unexpected_output",
      },
    ];

    for (let i = 0; i < subcases.length; i += 1) {
      const sc = subcases[i];
      const slot = slotBase + i * 60_000;
      let clock = slot + 1_000;
      const now = () => (clock += 100);
      const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
      const storage = createFakeStorage();
      const logs = createLogCollector();
      const container = createFakeContainer({
        onExec() {
          return {
            async output() {
              return {
                exitCode: sc.exitCode,
                stdout: new TextEncoder().encode(sc.stdout).buffer,
                stderr: new ArrayBuffer(0),
              };
            },
          };
        },
      });

      const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });
      const receipt = await stub.run(slot);

      assert.equal(receipt.status, "failed", sc.label);
      assert.equal(receipt.command, "command_failed", sc.label);
      assert.equal(receipt.exitCode, sc.exitCode, sc.label);
      assert.equal(receipt.errorCode, sc.expectedErrorCode, sc.label);
      assert.equal(receipt.cleanup, "confirmed", sc.label);
      assert.equal(receipt.passed, false, sc.label);
      assert.equal(storage.alarm, null, sc.label);
      assert.deepEqual(container.counts, { starts: 1, execs: 1, destroys: 1, inspects: 2 }, sc.label);
    }
  });

  it("records timed_out + confirmed cleanup on exec abort and on interrupted worker alarm", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 1_000;
    const now = () => (clock += 100);
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    const storage = createFakeStorage();
    const logs = createLogCollector();

    const controller = new AbortController();
    const container = createFakeContainer({
      onExec() {
        controller.abort(new DOMException("aborted", "TimeoutError"));
        throw controller.signal.reason;
      },
    });

    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, {
      job,
      now,
      logger: logs.logger,
      createAbortSignal: () => controller.signal,
    });
    const receipt = await stub.run(slot);

    assert.equal(receipt.status, "timed_out");
    assert.equal(receipt.command, "timed_out");
    assert.equal(receipt.errorCode, "exec_timeout");
    assert.equal(receipt.cleanup, "confirmed");
    assert.equal(receipt.passed, false);
    assert.equal(storage.alarm, null);
    assert.deepEqual(container.counts, { starts: 1, execs: 1, destroys: 1, inspects: 2 });

    // Interrupted execution case: state was claimed, worker died before finally, alarm fires past deadline.
    const crashStorage = createFakeStorage();
    const crashContainer = createFakeContainer({ initiallyRunning: true });
    const crashLogs = createLogCollector();
    const claimedAt = slot + 500;
    const deadline = claimedAt + 45_000;
    await crashStorage.put("state", {
      activeSlot: slot,
      latestSlot: slot,
      receipts: {
        [String(slot)]: {
          status: "running",
          slot,
          cron,
          image: DEFAULT_IMAGE,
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
        },
      },
    });
    await crashStorage.setAlarm(deadline);

    const crashStub = new SyntheticLinux(createFakeCtx(crashStorage, crashContainer), {}, {
      job: { enabled: false, slot: 0, cron: "", image: DEFAULT_IMAGE },
      now: () => deadline + 1_000,
      logger: crashLogs.logger,
    });
    await crashStub.alarm();
    const crashReceipt = await crashStub.getReceipt(slot);
    assert.equal(crashReceipt.status, "timed_out");
    assert.equal(crashReceipt.command, "timed_out");
    assert.equal(crashReceipt.errorCode, "deadline_exceeded");
    assert.equal(crashReceipt.cleanup, "confirmed");
    assert.equal(crashReceipt.passed, false);
    assert.equal(crashReceipt.slot, slot);
    assert.equal(crashReceipt.cron, cron);
    assert.deepEqual(crashContainer.counts, { starts: 0, execs: 0, destroys: 1, inspects: 1 });
    assert.equal(crashStorage.alarm, null);
  });

  it("rolls back claim state when setAlarm fails so the DO is not wedged (Cubic fix #1)", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 1_000;
    const now = () => (clock += 100);
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    let failAlarm = true;

    const storage = createFakeStorage({
      onSetAlarm() {
        if (failAlarm) {
          throw new Error("alarm_backend_unavailable");
        }
      },
    });
    const container = createFakeContainer();
    const logs = createLogCollector();
    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });

    const firstAttempt = await stub.run(slot);
    assert.equal(firstAttempt.status, "not_invoked");
    assert.equal(storage.data.has("state"), false);
    assert.equal(storage.alarm, null);
    assert.deepEqual(container.counts, { starts: 0, execs: 0, destroys: 0, inspects: 1 });
    assert.equal(logs.entries[0].stage, "claim_failed");
    assert.equal(logs.entries[0].slot, slot);

    // Retry once alarm subsystem recovers: DO must NOT be wedged!
    failAlarm = false;
    const secondAttempt = await stub.run(slot);
    assert.equal(secondAttempt.status, "passed");
    assert.equal(secondAttempt.cleanup, "confirmed");
    assert.equal(secondAttempt.passed, true);
    assert.deepEqual(container.counts, { starts: 1, execs: 1, destroys: 1, inspects: 3 });

    // Also verify storage.put failure during claim never starts container or sets alarm.
    const failingPutStorage = createFakeStorage({
      onPut() {
        throw new Error("storage_write_failed");
      },
    });
    const untouchedContainer = createFakeContainer();
    const failingStub = new SyntheticLinux(
      createFakeCtx(failingPutStorage, untouchedContainer),
      {},
      { job, now, logger: logs.logger },
    );
    await assert.rejects(() => failingStub.run(slot), /storage_write_failed/);
    assert.deepEqual(untouchedContainer.counts, { starts: 0, execs: 0, destroys: 0, inspects: 1 });
    assert.equal(failingPutStorage.alarm, null);
  });

  it("retries cleanup via alarm without re-execing and preserves persisted slot/cron after JOB reset (Cubic fix #2)", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 1_000;
    const now = () => (clock += 500);
    const activeJob = { enabled: true, slot, cron, image: DEFAULT_IMAGE };
    const dormantJob = { enabled: false, slot: 0, cron: "", image: DEFAULT_IMAGE };

    const storage = createFakeStorage();
    const logs = createLogCollector();
    let destroyAttempts = 0;
    const container = createFakeContainer({
      onDestroy() {
        destroyAttempts += 1;
        if (destroyAttempts === 1) {
          const err = new Error("transient destroy timeout");
          err.code = "ETIMEDOUT";
          throw err;
        }
      },
      onInspect(_count, isRunning) {
        // On attempt 2, destroy() resolved but inspect() still reports running.
        if (destroyAttempts === 2) {
          return { image: DEFAULT_IMAGE, labels: {} };
        }
        return isRunning ? { image: DEFAULT_IMAGE, labels: {} } : null;
      },
    });

    const firstInstance = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: activeJob, now, logger: logs.logger, cleanupRetryDelayMs: 5_000, maxCleanupAttempts: 5 },
    );
    const afterRun = await firstInstance.run(slot);
    assert.equal(afterRun.status, "running");
    assert.equal(afterRun.command, "passed");
    assert.equal(afterRun.cleanup, "pending");
    assert.equal(afterRun.cleanupAttempts, 1);
    assert.equal(afterRun.cleanupError, "destroy_failed:ETIMEDOUT");
    assert.equal(afterRun.passed, false);
    assert.ok(storage.alarm !== null);

    // Simulate Worker reset back to dormant held-job.mjs before alarm retries run.
    const resetInstance = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: dormantJob, now, logger: logs.logger, cleanupRetryDelayMs: 5_000, maxCleanupAttempts: 5 },
    );

    // Alarm attempt 2: destroy resolves, inspect still sees container running -> still pending.
    await resetInstance.alarm();
    const afterRetry1 = await resetInstance.getReceipt(slot);
    assert.equal(afterRetry1.cleanup, "pending");
    assert.equal(afterRetry1.cleanupAttempts, 2);
    assert.equal(afterRetry1.cleanupError, "container_still_running");
    assert.equal(afterRetry1.slot, slot);
    assert.equal(afterRetry1.cron, cron);
    assert.ok(storage.alarm !== null);

    // Alarm attempt 3: destroy succeeds and inspect confirms null -> confirmed!
    await resetInstance.alarm();
    const finalReceipt = await resetInstance.getReceipt(slot);
    assert.equal(finalReceipt.status, "passed");
    assert.equal(finalReceipt.command, "passed");
    assert.equal(finalReceipt.cleanup, "confirmed");
    assert.equal(finalReceipt.cleanupError, null);
    assert.equal(finalReceipt.cleanupAttempts, 3);
    assert.equal(finalReceipt.passed, true);
    assert.equal(finalReceipt.slot, slot);
    assert.equal(finalReceipt.cron, cron);
    assert.equal(storage.alarm, null);

    // Command was NEVER re-executed during cleanup retries.
    assert.equal(container.counts.starts, 1);
    assert.equal(container.counts.execs, 1);
    assert.equal(container.counts.destroys, 3);

    // Every cleanup log after JOB reset still carried original persisted slot & cron (never 0 / "").
    const cleanupLogs = logs.entries.filter((entry) =>
      ["cleanup_retry_scheduled", "smoke_passed"].includes(entry.stage),
    );
    assert.equal(cleanupLogs.length, 3);
    for (const entry of cleanupLogs) {
      assert.equal(entry.slot, slot);
      assert.equal(entry.cron, cron);
    }
  });

  it("caps cleanup retries at maxCleanupAttempts, marks cleanup unconfirmed, and blocks new slots", async () => {
    const slot1 = 1_765_888_200_000;
    const slot2 = 1_765_888_800_000;
    const cron = "30 12 16 12 *";
    let clock = slot1 + 1_000;
    const now = () => (clock += 500);
    const storage = createFakeStorage();
    const logs = createLogCollector();
    const container = createFakeContainer({
      onDestroy() {
        throw new Error("persistent destroy failure");
      },
    });

    const stub1 = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: { enabled: true, slot: slot1, cron, image: DEFAULT_IMAGE }, now, logger: logs.logger, maxCleanupAttempts: 3 },
    );
    await stub1.run(slot1);
    assert.ok(storage.alarm !== null);
    await stub1.alarm();
    assert.ok(storage.alarm !== null);
    await stub1.alarm();

    // Exhausted after 3 attempts: stops retrying, clears alarm, never counts as passed.
    assert.equal(storage.alarm, null);
    const receipt1 = await stub1.getReceipt(slot1);
    assert.equal(receipt1.status, "failed");
    assert.equal(receipt1.command, "passed");
    assert.equal(receipt1.cleanup, "unconfirmed");
    assert.equal(receipt1.cleanupError, "destroy_failed");
    assert.equal(receipt1.cleanupAttempts, 3);
    assert.equal(receipt1.passed, false);
    assert.equal(logs.entries.at(-1).stage, "cleanup_unconfirmed");
    assert.equal(logs.entries.at(-1).slot, slot1);

    // Attempting a fresh slot while previous cleanup is unconfirmed must be refused.
    clock = slot2 + 1_000;
    const stub2 = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: { enabled: true, slot: slot2, cron, image: DEFAULT_IMAGE }, now, logger: logs.logger, maxCleanupAttempts: 3 },
    );
    const receipt2 = await stub2.run(slot2);
    assert.equal(receipt2.status, "not_invoked");
    assert.equal(container.counts.starts, 1);
    assert.equal(logs.entries.at(-1).stage, "skipped");
    assert.equal(logs.entries.at(-1).reason, "previous_cleanup_unconfirmed");
  });

  it("enforces one-shot per slot while allowing a fresh approved slot after confirmed teardown", async () => {
    const slot1 = 1_765_888_200_000;
    const slot2 = 1_765_888_800_000;
    const cron1 = "30 12 16 12 *";
    const cron2 = "40 12 16 12 *";
    let clock = slot1 + 500;
    const now = () => (clock += 200);
    const storage = createFakeStorage();
    const container = createFakeContainer();
    const logs = createLogCollector();

    const stub1 = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: { enabled: true, slot: slot1, cron: cron1, image: DEFAULT_IMAGE }, now, logger: logs.logger },
    );
    const r1 = await stub1.run(slot1);
    assert.equal(r1.passed, true);

    // Re-running the same slot must be a no-op and return the original receipt.
    const r1Repeat = await stub1.run(slot1);
    assert.deepEqual(r1Repeat, r1);
    assert.equal(container.counts.starts, 1);
    assert.equal(logs.entries.at(-1).reason, "already_claimed");

    // A new approved slot succeeds after clean teardown, and both receipts remain queryable.
    clock = slot2 + 500;
    const stub2 = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: { enabled: true, slot: slot2, cron: cron2, image: DEFAULT_IMAGE }, now, logger: logs.logger },
    );
    const r2 = await stub2.run(slot2);
    assert.equal(r2.passed, true);
    assert.equal(r2.slot, slot2);
    assert.equal(r2.cron, cron2);
    assert.equal(container.counts.starts, 2);

    assert.deepEqual(await stub2.getReceipt(slot1), r1);
    assert.deepEqual(await stub2.getReceipt(slot2), r2);
    assert.deepEqual(await stub2.getReceipt(), r2);
  });

  it("exposes fail-closed token-protected GET /receipt readback without waking containers (Cubic fix #3)", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 500;
    const now = () => (clock += 200);
    const storage = createFakeStorage();
    const container = createFakeContainer();
    const logs = createLogCollector();
    const job = { enabled: true, slot, cron, image: DEFAULT_IMAGE };

    const stub = new SyntheticLinux(createFakeCtx(storage, container), {}, { job, now, logger: logs.logger });
    const worker = createWorkerHandlers({ job, now, logger: logs.logger });
    const token = "operator-read-token-example-value";

    // Without QA_RECEIPT_TOKEN configured: always 404.
    const envClosed = createEnvWithDO(stub);
    const closedResp = await worker.fetch(new Request("https://qa.internal/receipt"), envClosed);
    assert.equal(closedResp.status, 404);

    // With QA_RECEIPT_TOKEN configured: strict path, method, auth, and slot validation.
    const envOpen = createEnvWithDO(stub, { QA_RECEIPT_TOKEN: token });

    const wrongPath = await worker.fetch(
      new Request("https://qa.internal/run", { headers: { Authorization: `Bearer ${token}` } }),
      envOpen,
    );
    assert.equal(wrongPath.status, 404);

    const wrongMethod = await worker.fetch(
      new Request("https://qa.internal/receipt", {
        method: "POST",
        headers: { Authorization: `Bearer ${token}` },
      }),
      envOpen,
    );
    assert.equal(wrongMethod.status, 405);
    assert.equal(wrongMethod.headers.get("Allow"), "GET");

    const noAuth = await worker.fetch(new Request("https://qa.internal/receipt"), envOpen);
    assert.equal(noAuth.status, 401);

    const badAuth = await worker.fetch(
      new Request("https://qa.internal/receipt", {
        headers: { Authorization: "Bearer wrong-token" },
      }),
      envOpen,
    );
    assert.equal(badAuth.status, 401);

    const badSlot = await worker.fetch(
      new Request("https://qa.internal/receipt?slot=not-a-number", {
        headers: { Authorization: `Bearer ${token}` },
      }),
      envOpen,
    );
    assert.equal(badSlot.status, 400);

    // Valid read before any run: returns not_invoked and NEVER touches container.
    const beforeRun = await worker.fetch(
      new Request("https://qa.internal/receipt", {
        headers: { Authorization: `Bearer ${token}` },
      }),
      envOpen,
    );
    assert.equal(beforeRun.status, 200);
    assert.equal(beforeRun.headers.get("Cache-Control"), "no-store");
    assert.deepEqual(await beforeRun.json(), notInvokedReceipt(null));
    assert.deepEqual(container.counts, { starts: 0, execs: 0, destroys: 0, inspects: 0 });

    // Run once via scheduled, then read back latest and exact slot via GET /receipt.
    const sched = await worker.scheduled({ scheduledTime: slot, cron }, envOpen);
    assert.equal(sched.receipt.passed, true);
    const countsAfterRun = { ...container.counts };

    const latestResp = await worker.fetch(
      new Request("https://qa.internal/receipt", {
        headers: { Authorization: `Bearer ${token}` },
      }),
      envOpen,
    );
    assert.equal(latestResp.status, 200);
    assert.deepEqual(await latestResp.json(), sched.receipt);

    const slotResp = await worker.fetch(
      new Request(`https://qa.internal/receipt?slot=${slot}`, {
        headers: { Authorization: `Bearer ${token}` },
      }),
      envOpen,
    );
    assert.equal(slotResp.status, 200);
    assert.deepEqual(await slotResp.json(), sched.receipt);

    // Readback never woke or inspected the container.
    assert.deepEqual(container.counts, countsAfterRun);
  });

  it("reads legacy PR #348 single-object storage shape without failing", async () => {
    const slot = 1_765_888_200_000;
    const storage = createFakeStorage();
    await storage.put("state", {
      receiptVersion: 1,
      phase: "verified",
      slot,
      claimedAt: slot + 100,
      deadline: slot + 45_100,
      command: "verified",
      cleanup: "confirmed",
      closedAt: slot + 2_000,
    });
    const container = createFakeContainer();
    const stub = new SyntheticLinux(createFakeCtx(storage, container), {});

    const receipt = await stub.getReceipt(slot);
    assert.equal(receipt.status, "passed");
    assert.equal(receipt.command, "passed");
    assert.equal(receipt.cleanup, "confirmed");
    assert.equal(receipt.passed, true);
    assert.equal(receipt.slot, slot);
    assert.deepEqual(container.counts, { starts: 0, execs: 0, destroys: 0, inspects: 0 });
  });

  it("finalizes as cleanup unconfirmed immediately if scheduling a cleanup retry alarm fails", async () => {
    const slot = 1_765_888_200_000;
    const cron = "30 12 16 12 *";
    let clock = slot + 500;
    const now = () => (clock += 200);
    let alarmCall = 0;
    const storage = createFakeStorage({
      onSetAlarm() {
        alarmCall += 1;
        if (alarmCall >= 2) {
          throw new Error("alarm_quota_exceeded");
        }
      },
    });
    const container = createFakeContainer({
      onDestroy() {
        throw new Error("destroy_rpc_failed");
      },
    });
    const logs = createLogCollector();
    const stub = new SyntheticLinux(
      createFakeCtx(storage, container),
      {},
      { job: { enabled: true, slot, cron, image: DEFAULT_IMAGE }, now, logger: logs.logger },
    );

    const receipt = await stub.run(slot);
    assert.equal(receipt.status, "failed");
    assert.equal(receipt.command, "passed");
    assert.equal(receipt.cleanup, "unconfirmed");
    assert.equal(receipt.cleanupError, "retry_alarm_failed");
    assert.equal(receipt.passed, false);
    assert.equal(storage.alarm, null);
    assert.equal(logs.entries.at(-1).stage, "cleanup_unconfirmed");
  });
});

it("cleanup always terminates within budget and never repeats the command across instance resets", async () => {
  const slot = 1_765_888_200_000;
  const cron = "30 12 16 12 *";
  for (const budget of [1, 2, 3, 5]) {
    for (let failures = 0; failures <= budget + 1; failures++) {
      let clock = slot;
      let attempts = 0;
      const storage = createFakeStorage();
      const container = createFakeContainer({
        onDestroy() { if (++attempts <= failures) throw new Error("synthetic retry"); },
      });
      const logs = createLogCollector();
      const instance = enabled => new SyntheticLinux(createFakeCtx(storage, container), {}, {
        job: { enabled, slot: enabled ? slot : 0, cron: enabled ? cron : "", image: DEFAULT_IMAGE },
        now: () => (clock += 500), logger: logs.logger, maxCleanupAttempts: budget, cleanupRetryDelayMs: 5_000,
      });
      let receipt = await instance(true).run(slot);
      for (let step = 1; step < budget && receipt.cleanup === "pending"; step++) {
        assert.equal(receipt.passed, false);
        assert.notEqual(storage.alarm, null);
        const recovered = instance(false);
        await recovered.alarm();
        receipt = await recovered.getReceipt(slot);
      }
      assert.equal(receipt.slot, slot);
      assert.equal(receipt.cron, cron);
      assert.equal(receipt.passed, failures < budget);
      assert.equal(receipt.cleanup, failures < budget ? "confirmed" : "unconfirmed");
      assert.equal(receipt.cleanupAttempts, Math.min(failures + 1, budget));
      assert.equal(container.counts.execs, 1);
      assert.equal(container.counts.starts, 1);
      assert.equal(storage.alarm, null);
    }
  }
});
