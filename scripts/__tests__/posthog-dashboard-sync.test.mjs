import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  buildPostHogSyncPlan,
  validateReliabilityDashboardSpec,
} from "../posthog-dashboard-sync.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");
const DASHBOARD_PATH = path.join(REPO_ROOT, "docs/governance/posthog-reliability-dashboard.json");
const SYNC_SCRIPT = path.join(REPO_ROOT, "scripts/posthog-dashboard-sync.mjs");

describe("PostHog Reliability Dashboard Sync & Privacy Validator (#30, #49)", () => {
  it("validates committed docs/governance/posthog-reliability-dashboard.json in --dry-run mode", () => {
    const out = execFileSync(process.execPath, [SYNC_SCRIPT, "--dry-run"], {
      encoding: "utf8",
    });
    const parsed = JSON.parse(out);
    assert.equal(parsed.mode, "dry_run");
    assert.equal(parsed.valid, true);
    assert.equal(parsed.events_in_contract, 12);
    assert.equal(parsed.tiles_count, 9);
    assert.equal(parsed.alerts_count, 5);
    assert.equal(parsed.session_replay_enabled, false);
  });

  it("produces deterministic idempotent sync plans across repeated invocations", () => {
    const spec = JSON.parse(fs.readFileSync(DASHBOARD_PATH, "utf8"));
    const plan1 = buildPostHogSyncPlan(spec);
    const plan2 = buildPostHogSyncPlan(spec);
    assert.deepEqual(plan1, plan2);
    assert.ok(plan1.dashboard.tags.includes(`external_id:${plan1.external_id}`));
  });

  it("rejects forbidden PII keys, session replay enablement, mismatched image sampling, and low-traffic alerts", () => {
    const base = JSON.parse(fs.readFileSync(DASHBOARD_PATH, "utf8"));

    // 1. Session replay enabled -> rejected
    const withReplay = structuredClone(base);
    withReplay.sdk.session_replay_enabled = true;
    assert.equal(validateReliabilityDashboardSpec(withReplay).valid, false);

    // 2. Forbidden PII key in tile breakdown -> rejected
    const withPii = structuredClone(base);
    withPii.tiles[0].breakdowns.push("canonical_url");
    assert.equal(validateReliabilityDashboardSpec(withPii).valid, false);

    // 3. Inconsistent image sampling denominator -> rejected
    const badSample = structuredClone(base);
    badSample.telemetry_contract.image_sampling_policy.consistent_denominator = false;
    assert.equal(validateReliabilityDashboardSpec(badSample).valid, false);

    // 4. Low-traffic alert with min_samples < 5 -> rejected
    const noisyAlert = structuredClone(base);
    noisyAlert.alerts[0].condition.min_samples = 2;
    assert.equal(validateReliabilityDashboardSpec(noisyAlert).valid, false);

    // 5. Undeclared event referenced in tile -> rejected
    const badEvent = structuredClone(base);
    badEvent.tiles[0].events.push("nonexistent_event");
    assert.equal(validateReliabilityDashboardSpec(badEvent).valid, false);
  });

  it("fails closed with exit 2 (BLOCKED) on --apply when PostHog credentials are unset", () => {
    let exitStatus = 0;
    try {
      execFileSync(process.execPath, [SYNC_SCRIPT, "--apply"], {
        env: { PATH: process.env.PATH || "" },
        stdio: "pipe",
      });
    } catch (err) {
      exitStatus = err.status;
    }
    assert.equal(exitStatus, 2);
  });
});
