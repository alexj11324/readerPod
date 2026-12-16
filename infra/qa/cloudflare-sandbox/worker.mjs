import { DurableObject } from "cloudflare:workers";
import { JOB } from "./held-job.mjs";

const maxLatenessMs = 120_000;
const idleMs = 30_000;
const lifetimeMs = 45_000;
const singleton = "readerpod-synthetic-linux-v1";
const closedCommands = new Set(["unknown", "startup_or_exec_failed", "timed_out", "command_failed", "verified"]);
function logReceipt(outcome, state = {}) {
  // Provider metadata supplies the deployed Worker version. Log only bounded
  // fields after their matching state change; never include argv or output.
  console.log({
    event: "readerpod_synthetic_linux", receiptVersion: 1, slot: JOB.slot, outcome,
    at: Date.now(),
    claimedAt: Number.isSafeInteger(state.claimedAt) ? state.claimedAt : null,
    command: closedCommands.has(state.command) ? state.command : "unknown",
    cleanup: state.cleanup === "confirmed" ? "confirmed" : "not_confirmed",
  });
}
function expected(event) {
  return JOB.enabled && Number.isSafeInteger(JOB.slot) && JOB.slot > 0 &&
    event.scheduledTime === JOB.slot && event.cron === JOB.cron &&
    Date.now() >= JOB.slot && Date.now() - JOB.slot <= maxLatenessMs;
}

export class SyntheticLinux extends DurableObject {
  async run() {
    if (!JOB.enabled) return;
    const container = this.ctx.container;
    if (!container) return;
    const cutoff = await this.ctx.blockConcurrencyWhile(async () => {
      const now = Date.now();
      if (now < JOB.slot || now - JOB.slot > maxLatenessMs ||
          await this.ctx.storage.get("state")) return null;
      if (await container.inspect()) return null;
      // Reaping alarm is recorded before starting any native process. This DO is
      // one-use; failed/ambiguous execution never authorizes another attempt.
      const deadline = now + lifetimeMs;
      const claim = {receiptVersion:1, phase:"claimed", deadline, slot:JOB.slot, claimedAt:now, command:"unknown", cleanup:"not_confirmed"};
      await this.ctx.storage.put("state", claim);
      await this.ctx.storage.setAlarm(deadline);
      logReceipt("claimed", claim);
      return deadline;
    });
    if (cutoff === null) return;
    let command = "startup_or_exec_failed";
    let executionSignal;
    try {
      if (Date.now() >= cutoff) { command = "timed_out"; return; }
      container.start({
        image: "cloudflare/debian-trixie", instance: "lite",
        entrypoint: ["/usr/bin/timeout", "--kill-after=5s", "35s", "/usr/bin/sleep", "infinity"],
        enableInternet: false,
      });
      await container.setInactivityTimeout(idleMs);
      const remaining = cutoff - Date.now();
      if (remaining <= 0) { command = "timed_out"; return; }
      executionSignal = AbortSignal.timeout(Math.min(20_000, remaining));
      const handle = await container.exec(["/usr/bin/uname", "-s"], {signal:executionSignal});
      const out = await handle.output();
      command = (executionSignal.aborted || Date.now() >= cutoff) ? "timed_out" : out.exitCode === 0 && out.stdout.byteLength <= 16 &&
        new TextDecoder().decode(out.stdout) === "Linux\n" ? "verified" : "command_failed";
    } catch {
      if (executionSignal?.aborted || Date.now() >= cutoff) command = "timed_out";
      // Never log argv, output, exception, environment or internal URLs.
    } finally {
      await this.reap(command);
    }
  }

  async reap(command) {
    return this.ctx.blockConcurrencyWhile(async () => {
      const state = await this.ctx.storage.get("state");
      if (state?.phase !== "claimed") return true;
      const container = this.ctx.container;
      const observed = state.command && state.command !== "unknown" ? state.command :
        command ?? (Date.now() >= state.deadline ? "timed_out" : "unknown");
      const receipt = {...state, command:observed, cleanup:"not_confirmed"};
      // The alarm retries cleanup only. Preserve the first command witness
      // before calling provider teardown; never let a retry become an exec.
      await this.ctx.storage.put("state", receipt);
      try {
        if (!container) throw Error("no_container");
        await container.destroy();
        if (await container.inspect()) throw Error("not_stopped");
        const closedAt = Date.now();
        const verified = command === "verified" && observed === "verified" && closedAt < state.deadline;
        const stopped = {...receipt, phase:verified ? "verified" : "stopped", cleanup:"confirmed", closedAt};
        await this.ctx.storage.put("state", stopped);
        await this.ctx.storage.deleteAlarm();
        logReceipt(verified ? "linux_smoke_pass" : "stopped_no_pass", stopped);
        return true;
      } catch {
        // Failed cleanup cannot count as success. Keep the claim/alarm;
        // the protected operator independently verifies provider teardown.
        logReceipt("stop_unconfirmed", receipt);
        return false;
      }
    });
  }
  async alarm() {
    if (!await this.reap(undefined)) throw Error("synthetic_linux_stop_unconfirmed");
  }
}

export default {
  fetch() { return new Response(null, {status:404}); },
  async scheduled(event, env) {
    if (!expected(event)) return;
    logReceipt("invoked");
    await env.SYNTHETIC_LINUX.getByName(singleton).run();
  },
};
