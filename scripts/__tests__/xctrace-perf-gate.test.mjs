import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");
const GATE_SCRIPT = path.join(REPO_ROOT, "scripts/xctrace-perf-gate.sh");

describe("Instruments xctrace Performance Gate & Schema Validator (#30)", () => {
  it("passes clean baseline and rejects all 6 injected regressions/schema faults in --mode=self-test", () => {
    const out = execFileSync("bash", [GATE_SCRIPT, "--mode=self-test"], {
      encoding: "utf8",
    });
    assert.match(out, /PASS: xctrace-perf-gate self-test verified/);
  });

  it("reports honest BLOCKED (exit 2) when physical macOS/iOS hardware is unavailable", () => {
    if (os.platform() === "darwin") {
      // Skip host-OS assertion on macOS developer machines where a device might be attached
      return;
    }
    let exitStatus = 0;
    let stdout = "";
    try {
      execFileSync("bash", [GATE_SCRIPT, "--mode=live"], {
        encoding: "utf8",
        stdio: "pipe",
      });
    } catch (err) {
      exitStatus = err.status;
      stdout = String(err.stdout || "");
    }
    assert.equal(exitStatus, 2, "Expected exit code 2 (BLOCKED) on Linux host");
    const parsed = JSON.parse(stdout);
    assert.equal(parsed.status, "BLOCKED");
    assert.equal(parsed.physical_device_verified, false);
  });
});
