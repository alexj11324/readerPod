#!/usr/bin/env node
/**
 * ReaderPod Performance & Resource Budget Gate Verifier (Issue #30 / Gate B)
 *
 * Usage:
 *   node scripts/verify-perf-budgets.mjs --validate
 *   node scripts/verify-perf-budgets.mjs --self-test
 *   node scripts/verify-perf-budgets.mjs --check <report.json> [--env simulator_ci_smoke|physical_device_release_gate] [--strict-release]
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT_DIR = path.resolve(__dirname, "..");
const DEFAULT_BUDGETS_PATH = path.join(ROOT_DIR, "docs", "governance", "performance-budgets.json");

function loadBudgets(budgetsPath = DEFAULT_BUDGETS_PATH) {
  const raw = fs.readFileSync(budgetsPath, "utf8");
  return JSON.parse(raw);
}

/**
 * Validates structural schema, Apple unit integrity, monotonic thresholds,
 * and strict Simulator vs Physical Device separation in performance-budgets.json.
 */
function validateBudgetSchema(budgets) {
  const errors = [];

  if (!budgets || typeof budgets !== "object") {
    return ["Root budget document must be a JSON object."];
  }
  if (!budgets.schema_version) errors.push("Missing schema_version.");
  if (budgets.issue !== "#30") errors.push(`Expected issue '#30', got '${budgets.issue}'.`);
  if (!budgets.baseline_update_policy?.auto_reset_forbidden) {
    errors.push("baseline_update_policy.auto_reset_forbidden must be true.");
  }

  // Verify Apple unit definitions (60Hz / 120Hz frame budgets and ms/s hitch ratio)
  const defs = budgets.apple_metric_definitions;
  if (!defs) {
    errors.push("Missing apple_metric_definitions.");
  } else {
    if (Math.abs((defs.frame_budget_60hz_ms?.value ?? 0) - 16.67) > 0.05) {
      errors.push("frame_budget_60hz_ms must be ~16.67 ms.");
    }
    if (Math.abs((defs.frame_budget_120hz_ms?.value ?? 0) - 8.33) > 0.05) {
      errors.push("frame_budget_120hz_ms must be ~8.33 ms.");
    }
    if (defs.hitch_time_ratio?.unit !== "ms/s") {
      errors.push(`hitch_time_ratio.unit must be 'ms/s' (Apple XCTest/Instruments definition), got '${defs.hitch_time_ratio?.unit}'.`);
    }
    if (defs.cold_launch?.unit !== "ms") errors.push("cold_launch.unit must be 'ms'.");
    if (defs.memory_peak?.unit !== "MB") errors.push("memory_peak.unit must be 'MB'.");
    if (defs.disk_writes?.unit !== "bytes") errors.push("disk_writes.unit must be 'bytes'.");
    if (defs.network_requests?.unit !== "count") errors.push("network_requests.unit must be 'count'.");
  }

  // Verify strict Simulator vs Physical Device separation
  const sim = budgets.environments?.simulator_ci_smoke;
  const phys = budgets.environments?.physical_device_release_gate;
  if (!sim) errors.push("Missing environments.simulator_ci_smoke.");
  if (!phys) errors.push("Missing environments.physical_device_release_gate.");

  if (sim && sim.not_a_substitute_for_physical_device_release_gate !== true) {
    errors.push("simulator_ci_smoke must set not_a_substitute_for_physical_device_release_gate = true.");
  }

  if (phys) {
    const validStatuses = new Set(["BLOCKED_NO_PHYSICAL_DEVICE", "VERIFIED_ON_PHYSICAL_DEVICE"]);
    if (!validStatuses.has(phys.status)) {
      errors.push(`physical_device_release_gate.status must be one of ${[...validStatuses].join(", ")}, got '${phys.status}'.`);
    }
    if (phys.status === "VERIFIED_ON_PHYSICAL_DEVICE") {
      const capture = phys.baseline_capture;
      if (!capture || typeof capture !== "object") {
        errors.push("physical_device_release_gate claims VERIFIED_ON_PHYSICAL_DEVICE without baseline_capture evidence.");
      } else {
        for (const field of phys.required_evidence_fields ?? []) {
          if (capture[field] === undefined || capture[field] === null || capture[field] === "") {
            errors.push(`physical_device_release_gate baseline_capture missing required evidence field '${field}'.`);
          }
        }
      }
    }
    if (!Array.isArray(phys.required_flows) || phys.required_flows.length < 5) {
      errors.push("physical_device_release_gate.required_flows must enumerate key Feed/Following/Reader flows.");
    }
    if (!Array.isArray(phys.required_release_metrics) || phys.required_release_metrics.length < 4) {
      errors.push("physical_device_release_gate.required_release_metrics must enumerate mandatory release metrics.");
    } else {
      for (const reqMetric of phys.required_release_metrics) {
        if (!phys.metrics?.[reqMetric]) {
          errors.push(`physical_device_release_gate.required_release_metrics references unknown metric '${reqMetric}'.`);
        }
      }
    }
  }

  // Validate metric threshold monotonicity and unit hygiene across both environments
  for (const envName of ["simulator_ci_smoke", "physical_device_release_gate"]) {
    const envBlock = budgets.environments?.[envName];
    if (!envBlock?.metrics) {
      errors.push(`Missing metrics in environments.${envName}.`);
      continue;
    }
    for (const [metricName, spec] of Object.entries(envBlock.metrics)) {
      if (typeof spec.target !== "number" || typeof spec.warning !== "number" || typeof spec.hard_fail !== "number") {
        errors.push(`${envName}.${metricName}: target, warning, and hard_fail must be numbers.`);
        continue;
      }
      if (!(spec.target <= spec.warning && spec.warning <= spec.hard_fail)) {
        errors.push(`${envName}.${metricName}: expected target (${spec.target}) <= warning (${spec.warning}) <= hard_fail (${spec.hard_fail}).`);
      }
      if (metricName.includes("hitch") && spec.unit !== "ms/s") {
        errors.push(`${envName}.${metricName}: hitch metric unit must be 'ms/s', got '${spec.unit}'.`);
      }
      if (typeof spec.max_relative_regression_pct !== "number" || spec.max_relative_regression_pct <= 0) {
        errors.push(`${envName}.${metricName}: max_relative_regression_pct must be > 0.`);
      }
      if (typeof spec.min_samples !== "number" || spec.min_samples < 1) {
        errors.push(`${envName}.${metricName}: min_samples must be >= 1.`);
      }
    }
  }

  if (budgets.production_metrickit_slos?.never_use_as_per_pr_gate !== true) {
    errors.push("production_metrickit_slos.never_use_as_per_pr_gate must be true.");
  }
  if ((budgets.production_metrickit_slos?.min_sample_count_for_alerting ?? 0) < 10) {
    errors.push("production_metrickit_slos.min_sample_count_for_alerting must be >= 10 to prevent low-traffic p95 noise.");
  }

  const telemetry = budgets.telemetry_dashboard_contract;
  if (!telemetry || telemetry.session_replay_policy !== "DISABLED_BY_DEFAULT_FOR_PRIVATE_READING") {
    errors.push("telemetry_dashboard_contract.session_replay_policy must be DISABLED_BY_DEFAULT_FOR_PRIVATE_READING.");
  }

  return errors;
}

/**
 * Evaluates a measurement report against the declared environment budget.
 * Returns { ok: boolean, warnings: string[], failures: string[] }.
 */
function evaluateReport(budgets, report, options = {}) {
  const envName = options.env || report.environment || "simulator_ci_smoke";
  const strictRelease = Boolean(options.strictRelease);
  const envSpec = budgets.environments?.[envName];
  const warnings = [];
  const failures = [];

  if (!envSpec) {
    return {
      ok: false,
      warnings,
      failures: [`Unknown environment '${envName}'.`]
    };
  }

  const measurements = report.metrics;
  if (!measurements || typeof measurements !== "object" || Object.keys(measurements).length === 0) {
    failures.push("Report contains no measured metrics.");
    return { ok: false, warnings, failures };
  }

  if (strictRelease) {
    if (envName !== "physical_device_release_gate") {
      failures.push(`--strict-release requires environment 'physical_device_release_gate', got '${envName}'.`);
    }
    const evidence = report.device_evidence;
    const isBlockedWithoutEvidence =
      envSpec.status === "BLOCKED_NO_PHYSICAL_DEVICE" &&
      (!evidence || typeof evidence !== "object" || Object.keys(evidence).length === 0);
    if (isBlockedWithoutEvidence) {
      failures.push(
        "BLOCKED_NO_PHYSICAL_DEVICE: Release gate cannot pass without physical device evidence (commit_sha, device_model, os_version, display_refresh_hz, xcresult_path, instruments_trace_path)."
      );
    } else {
      for (const field of envSpec.required_evidence_fields ?? []) {
        if (
          !evidence ||
          evidence[field] === undefined ||
          evidence[field] === null ||
          evidence[field] === ""
        ) {
          failures.push(`Missing required physical device evidence field '${field}'.`);
        }
      }
      if (evidence?.device_model && /simulator/i.test(String(evidence.device_model))) {
        failures.push(`Physical device release gate rejected simulator device_model '${evidence.device_model}'.`);
      }
    }

    // Fail closed if any mandatory release metric or display-matched frame commit metric is omitted.
    for (const reqMetric of envSpec.required_release_metrics ?? []) {
      if (!Object.prototype.hasOwnProperty.call(measurements, reqMetric)) {
        failures.push(`Missing required release metric '${reqMetric}' in --strict-release report.`);
      }
    }
    const refreshHz = Number(evidence?.display_refresh_hz ?? 0);
    const requiredFrameMetric = refreshHz >= 120 ? "frame_commit_120hz_ms" : "frame_commit_60hz_ms";
    if (!Object.prototype.hasOwnProperty.call(measurements, requiredFrameMetric)) {
      failures.push(
        `Missing required release metric '${requiredFrameMetric}' for display_refresh_hz=${refreshHz || "unknown"}.`
      );
    }
  }

  const forbiddenHitchUnits = new Set(budgets.apple_metric_definitions?.hitch_time_ratio?.forbidden_units ?? ["%"]);

  for (const [metricName, observed] of Object.entries(measurements)) {
    const spec = envSpec.metrics?.[metricName];
    if (!spec) {
      failures.push(`Unknown metric '${metricName}' for environment '${envName}'.`);
      continue;
    }
    if (typeof observed !== "object" || observed === null) {
      failures.push(`${metricName}: observed entry must be an object with value/unit/samples.`);
      continue;
    }

    const { value, unit, samples, baseline } = observed;
    if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
      failures.push(`${metricName}: invalid non-negative numeric value '${value}'.`);
      continue;
    }
    if (metricName.includes("hitch") && forbiddenHitchUnits.has(unit)) {
      failures.push(`${metricName}: forbidden unit '${unit}'; Apple hitch time ratio must use '${spec.unit}'.`);
      continue;
    }
    if (unit !== spec.unit) {
      failures.push(`${metricName}: unit mismatch (expected '${spec.unit}', got '${unit}').`);
      continue;
    }
    if (typeof samples !== "number" || samples < spec.min_samples) {
      failures.push(`${metricName}: insufficient samples (${samples ?? 0} < min_samples ${spec.min_samples}).`);
    }

    if (value > spec.hard_fail) {
      failures.push(`${metricName}: observed ${value} ${unit} exceeds hard_fail budget (${spec.hard_fail} ${spec.unit}).`);
    } else if (value > spec.warning) {
      warnings.push(`${metricName}: observed ${value} ${unit} exceeds warning threshold (${spec.warning} ${spec.unit}).`);
    }

    if (typeof baseline === "number" && baseline > 0) {
      const regressionPct = ((value - baseline) / baseline) * 100;
      if (regressionPct > spec.max_relative_regression_pct) {
        failures.push(
          `${metricName}: relative regression +${regressionPct.toFixed(1)}% (${value} vs baseline ${baseline} ${unit}) exceeds max_relative_regression_pct (+${spec.max_relative_regression_pct}%).`
        );
      }
    }
  }

  return {
    ok: failures.length === 0,
    warnings,
    failures
  };
}

/**
 * Deterministic positive and negative fixture self-test suite.
 * Proves that out-of-budget metrics, unit mismatches, relative regressions,
 * incomplete release reports, and missing physical-device evidence fail non-zero while valid reports pass.
 */
function runSelfTests(budgets) {
  const cases = [
    {
      name: "positive_simulator_in_budget",
      expectOk: true,
      options: { env: "simulator_ci_smoke", strictRelease: false },
      report: {
        environment: "simulator_ci_smoke",
        metrics: {
          cold_launch_ms: { value: 980, unit: "ms", samples: 3, baseline: 950 },
          scroll_hitch_time_ratio_ms_per_s: { value: 3.2, unit: "ms/s", samples: 3, baseline: 3.0 },
          navigation_hitch_time_ratio_ms_per_s: { value: 4.1, unit: "ms/s", samples: 3, baseline: 3.8 },
          peak_memory_mb: { value: 195, unit: "MB", samples: 3, baseline: 190 },
          cpu_time_ms_per_flow: { value: 480, unit: "ms", samples: 3, baseline: 460 },
          disk_write_bytes_per_flow: { value: 524288, unit: "bytes", samples: 3, baseline: 500000 },
          network_requests_per_flow: { value: 2, unit: "count", samples: 3, baseline: 2 }
        }
      }
    },
    {
      name: "negative_scroll_hitch_exceeds_hard_fail",
      expectOk: false,
      expectedSubstring: "scroll_hitch_time_ratio_ms_per_s",
      options: { env: "simulator_ci_smoke", strictRelease: false },
      report: {
        environment: "simulator_ci_smoke",
        metrics: {
          scroll_hitch_time_ratio_ms_per_s: { value: 18.4, unit: "ms/s", samples: 3 }
        }
      }
    },
    {
      name: "negative_cold_launch_exceeds_hard_fail",
      expectOk: false,
      expectedSubstring: "cold_launch_ms",
      options: { env: "physical_device_release_gate", strictRelease: false },
      report: {
        environment: "physical_device_release_gate",
        metrics: {
          cold_launch_ms: { value: 1850, unit: "ms", samples: 5 }
        }
      }
    },
    {
      name: "negative_memory_peak_bloat_fails",
      expectOk: false,
      expectedSubstring: "peak_memory_mb",
      options: { env: "physical_device_release_gate", strictRelease: false },
      report: {
        environment: "physical_device_release_gate",
        metrics: {
          peak_memory_mb: { value: 412, unit: "MB", samples: 5 }
        }
      }
    },
    {
      name: "negative_sync_disk_write_spike_fails",
      expectOk: false,
      expectedSubstring: "disk_write_bytes_per_flow",
      options: { env: "simulator_ci_smoke", strictRelease: false },
      report: {
        environment: "simulator_ci_smoke",
        metrics: {
          disk_write_bytes_per_flow: { value: 18874368, unit: "bytes", samples: 3 }
        }
      }
    },
    {
      name: "negative_duplicate_network_requests_fail",
      expectOk: false,
      expectedSubstring: "network_requests_per_flow",
      options: { env: "simulator_ci_smoke", strictRelease: false },
      report: {
        environment: "simulator_ci_smoke",
        metrics: {
          network_requests_per_flow: { value: 19, unit: "count", samples: 3 }
        }
      }
    },
    {
      name: "negative_hitch_percent_unit_confusion_fails",
      expectOk: false,
      expectedSubstring: "forbidden unit '%'",
      options: { env: "simulator_ci_smoke", strictRelease: false },
      report: {
        environment: "simulator_ci_smoke",
        metrics: {
          scroll_hitch_time_ratio_ms_per_s: { value: 1.5, unit: "%", samples: 3 }
        }
      }
    },
    {
      name: "negative_relative_regression_exceeds_pct_cap",
      expectOk: false,
      expectedSubstring: "relative regression",
      options: { env: "physical_device_release_gate", strictRelease: false },
      report: {
        environment: "physical_device_release_gate",
        metrics: {
          cold_launch_ms: { value: 680, unit: "ms", samples: 5, baseline: 500 }
        }
      }
    },
    {
      name: "negative_strict_release_blocked_without_physical_device_evidence",
      expectOk: false,
      expectedSubstring: "BLOCKED_NO_PHYSICAL_DEVICE",
      options: { env: "physical_device_release_gate", strictRelease: true },
      report: {
        environment: "physical_device_release_gate",
        metrics: {
          scroll_hitch_time_ratio_ms_per_s: { value: 2.1, unit: "ms/s", samples: 5 }
        }
      }
    },
    {
      name: "negative_strict_release_rejects_simulator_as_device",
      expectOk: false,
      expectedSubstring: "rejected simulator",
      options: { env: "physical_device_release_gate", strictRelease: true },
      report: {
        environment: "physical_device_release_gate",
        device_evidence: {
          commit_sha: "9e55159",
          app_version: "1.0.0",
          app_build: "42",
          device_model: "iPhone 16 Pro Simulator",
          os_version: "iOS 26.0",
          display_refresh_hz: 120,
          captured_at_utc: "2026-12-09T18:00:00Z",
          xcresult_path: "build/perf.xcresult",
          instruments_trace_path: "build/hitches.trace",
          sample_count: 5
        },
        metrics: {
          frame_commit_120hz_ms: { value: 4.8, unit: "ms", samples: 60 },
          scroll_hitch_time_ratio_ms_per_s: { value: 2.1, unit: "ms/s", samples: 5 },
          navigation_hitch_time_ratio_ms_per_s: { value: 2.8, unit: "ms/s", samples: 5 },
          cold_launch_ms: { value: 380, unit: "ms", samples: 5 },
          peak_memory_mb: { value: 168, unit: "MB", samples: 5 },
          disk_write_bytes_per_flow: { value: 420000, unit: "bytes", samples: 5 },
          network_requests_per_flow: { value: 3, unit: "count", samples: 3 }
        }
      }
    },
    {
      name: "negative_strict_release_missing_required_metrics_fails",
      expectOk: false,
      expectedSubstring: "Missing required release metric 'cold_launch_ms'",
      options: { env: "physical_device_release_gate", strictRelease: true },
      report: {
        environment: "physical_device_release_gate",
        device_evidence: {
          commit_sha: "9e55159",
          app_version: "1.0.0",
          app_build: "42",
          device_model: "iPhone17,1",
          os_version: "iOS 26.0",
          display_refresh_hz: 120,
          captured_at_utc: "2026-12-09T18:00:00Z",
          xcresult_path: "build/perf-device.xcresult",
          instruments_trace_path: "build/hitches-device.trace",
          sample_count: 5
        },
        metrics: {
          scroll_hitch_time_ratio_ms_per_s: { value: 2.1, unit: "ms/s", samples: 5 }
        }
      }
    },
    {
      name: "positive_physical_device_release_report_with_evidence",
      expectOk: true,
      options: { env: "physical_device_release_gate", strictRelease: true },
      report: {
        environment: "physical_device_release_gate",
        device_evidence: {
          commit_sha: "9e55159",
          app_version: "1.0.0",
          app_build: "42",
          device_model: "iPhone17,1",
          os_version: "iOS 26.0",
          display_refresh_hz: 120,
          captured_at_utc: "2026-12-09T18:00:00Z",
          xcresult_path: "build/perf-device.xcresult",
          instruments_trace_path: "build/hitches-device.trace",
          sample_count: 5
        },
        metrics: {
          frame_commit_120hz_ms: { value: 4.8, unit: "ms", samples: 60 },
          scroll_hitch_time_ratio_ms_per_s: { value: 3.1, unit: "ms/s", samples: 5 },
          navigation_hitch_time_ratio_ms_per_s: { value: 3.7, unit: "ms/s", samples: 5 },
          cold_launch_ms: { value: 380, unit: "ms", samples: 5 },
          peak_memory_mb: { value: 168, unit: "MB", samples: 5 },
          disk_write_bytes_per_flow: { value: 420000, unit: "bytes", samples: 5 },
          network_requests_per_flow: { value: 3, unit: "count", samples: 3 }
        }
      }
    }
  ];

  let passed = 0;
  let failed = 0;

  for (const tc of cases) {
    const result = evaluateReport(budgets, tc.report, tc.options);
    const matchedOutcome = result.ok === tc.expectOk;
    const matchedReason =
      !tc.expectedSubstring ||
      result.failures.some((msg) => msg.includes(tc.expectedSubstring));

    if (matchedOutcome && matchedReason) {
      passed += 1;
      console.log(`  [PASS] ${tc.name} (expected ok=${tc.expectOk}, got ok=${result.ok})`);
    } else {
      failed += 1;
      console.error(
        `  [FAIL] ${tc.name}: expected ok=${tc.expectOk} substring=${tc.expectedSubstring ?? "none"}, got ok=${result.ok} failures=${JSON.stringify(result.failures)}`
      );
    }
  }

  return { passed, failed, total: cases.length };
}

function main() {
  const args = process.argv.slice(2);
  let doValidate = false;
  let doSelfTest = false;
  let checkPath = null;
  let envName = null;
  let strictRelease = false;
  let budgetsPath = DEFAULT_BUDGETS_PATH;

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "--validate") {
      doValidate = true;
    } else if (arg === "--self-test") {
      doSelfTest = true;
    } else if (arg === "--check") {
      checkPath = args[++i];
    } else if (arg === "--env") {
      envName = args[++i];
    } else if (arg === "--strict-release") {
      strictRelease = true;
    } else if (arg === "--budgets") {
      budgetsPath = args[++i];
    } else if (arg === "-h" || arg === "--help") {
      console.log(
        "Usage: node scripts/verify-perf-budgets.mjs [--validate] [--self-test] [--check <report.json> --env <env> --strict-release]"
      );
      process.exit(0);
    } else {
      console.error(`Unknown argument: ${arg}`);
      process.exit(2);
    }
  }

  if (!doValidate && !doSelfTest && !checkPath) {
    doValidate = true;
  }

  let budgets;
  try {
    budgets = loadBudgets(budgetsPath);
  } catch (err) {
    console.error(`FAIL: Unable to load budgets JSON at ${budgetsPath}: ${err.message}`);
    process.exit(1);
  }

  if (doValidate) {
    const errors = validateBudgetSchema(budgets);
    if (errors.length > 0) {
      console.error("FAIL: performance-budgets.json validation failed:");
      for (const e of errors) console.error(`  - ${e}`);
      process.exit(1);
    }
    const physStatus = budgets.environments.physical_device_release_gate.status;
    console.log(
      `PASS: performance-budgets.json schema valid (schema=${budgets.schema_version}, simulator=${budgets.environments.simulator_ci_smoke.status}, physical_device=${physStatus}).`
    );
  }

  if (doSelfTest) {
    console.log("Running performance-budgets positive & negative fixture self-tests...");
    const summary = runSelfTests(budgets);
    if (summary.failed > 0) {
      console.error(`FAIL: ${summary.failed}/${summary.total} self-tests failed.`);
      process.exit(1);
    }
    console.log(`PASS: ${summary.passed}/${summary.total} positive & negative budget self-tests passed.`);
  }

  if (checkPath) {
    let report;
    try {
      report = JSON.parse(fs.readFileSync(checkPath, "utf8"));
    } catch (err) {
      console.error(`FAIL: Unable to read report JSON at ${checkPath}: ${err.message}`);
      process.exit(1);
    }
    const result = evaluateReport(budgets, report, { env: envName, strictRelease });
    for (const w of result.warnings) {
      console.warn(`WARN: ${w}`);
    }
    if (!result.ok) {
      console.error(`FAIL: Performance budget check failed (${result.failures.length} violation(s)):`);
      for (const f of result.failures) console.error(`  - ${f}`);
      process.exit(1);
    }
    console.log(
      `PASS: Performance report '${checkPath}' satisfies '${envName || report.environment || "simulator_ci_smoke"}' budgets.`
    );
  }
}

main();
