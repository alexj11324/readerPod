import { DurableObject } from "cloudflare:workers";
import { JOB } from "./held-job.mjs";

const maxLatenessMs = 120_000;
const idleMs = 30_000;
const lifetimeMs = 45_000;
const singleton = "readerpod-synthetic-linux-v1";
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
      await this.ctx.storage.put("state", {phase:"claimed", deadline});
      await this.ctx.storage.setAlarm(deadline);
      return deadline;
    });
    if (cutoff === null) return;
    let good = false;
    try {
      if (Date.now() >= cutoff) return;
      container.start({
        image: "cloudflare/debian-trixie", instance: "lite",
        entrypoint: ["/usr/bin/timeout", "--kill-after=5s", "35s", "/usr/bin/sleep", "infinity"],
        enableInternet: false,
      });
      await container.setInactivityTimeout(idleMs);
      const remaining = cutoff - Date.now();
      if (remaining <= 0) return;
      const handle = await container.exec(["/usr/bin/uname", "-s"], {
        signal: AbortSignal.timeout(Math.min(20_000, remaining)),
      });
      const out = await handle.output();
      good = out.exitCode === 0 && out.stdout.byteLength <= 16 &&
        new TextDecoder().decode(out.stdout) === "Linux\n";
    } catch {
      // Never log argv, output, exception, environment or internal URLs.
    } finally {
      await this.reap(good);
    }
  }

  async reap(good) {
    return this.ctx.blockConcurrencyWhile(async () => {
      const state = await this.ctx.storage.get("state");
      if (state?.phase !== "claimed") return true;
      const container = this.ctx.container;
      try {
        if (!container) throw Error("no_container");
        await container.destroy();
        if (await container.inspect()) throw Error("not_stopped");
        const verified = good && Date.now() < state.deadline;
        await this.ctx.storage.put("state", {phase: verified ? "verified" : "stopped"});
        await this.ctx.storage.deleteAlarm();
        console.log({event:"readerpod_synthetic_linux", outcome:verified ? "linux_smoke_pass" : "stopped_no_pass"});
        return true;
      } catch {
        // Failed cleanup cannot count as success. Keep the claim/alarm;
        // the protected operator independently verifies provider teardown.
        console.log({event:"readerpod_synthetic_linux", outcome:"stop_unconfirmed"});
        return false;
      }
    });
  }
  async alarm() {
    if (!await this.reap(false)) throw Error("synthetic_linux_stop_unconfirmed");
  }
}

export default {
  fetch() { return new Response(null, {status:404}); },
  async scheduled(event, env) {
    if (!expected(event)) return;
    await env.SYNTHETIC_LINUX.getByName(singleton).run();
  },
};
