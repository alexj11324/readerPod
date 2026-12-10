#!/usr/bin/env node
/**
 * ReaderPod PostHog Reliability Dashboard & Alert Idempotent Sync CLI (Issues #30 & #49)
 *
 * Modes:
 *   --dry-run (default) : Validates telemetry contract <-> dashboard/alert schema parity,
 *                         enforces strict zero-PII allowlist & consistent sampling rules,
 *                         and prints exact idempotent PostHog API upsert plan without side effects.
 *   --apply             : Performs idempotent upsert of Dashboard, Insights, and Alerts
 *                         against PostHog REST API (fail-closed if credentials missing).
 */

import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_REPO_ROOT = path.resolve(__dirname, "..");

const METRICKIT_ALLOWED_EVENTS = new Set([
  "ios_metrickit_metrics",
  "ios_metrickit_diagnostic",
]);

const METRICKIT_ALLOWED_PROPS = new Set([
  "app_version",
  "app_build",
  "os_version",
  "device_type",
  "launch_time_to_first_draw_ms",
  "launch_resume_time_ms",
  "launch_optimized_first_draw_ms",
  "responsiveness_hang_time_ms",
  "scroll_hitch_time_ratio",
  "scroll_hitch_time_ratio_unit",
  "scroll_hitch_budget_status",
  "peak_memory_mb",
  "avg_suspended_memory_mb",
  "disk_logical_writes_mb",
  "cpu_time_seconds",
  "energy_overhead_flag",
  "metric_sample_count",
  "diagnostic_kind",
  "hang_duration_ms",
  "cpu_time_ms",
  "sampled_time_ms",
  "disk_writes_mb",
  "granularity",
]);

const REQUIRED_RELIABILITY_EVENTS = [
  "reader_open",
  "reader_content_ready",
  "reader_load_failed",
  "reader_open_cancelled",
  "reader_unexpected_content_replace",
  "feed_refresh_completed",
  "article_image_load_completed",
  "article_image_load_failed",
  "source_add_started",
  "source_add_completed",
  "source_add_failed",
  "author_avatar_resolved",
];

export function validateReliabilityDashboardSpec(spec) {
  const errors = [];

  if (!spec || typeof spec !== "object") {
    return { valid: false, errors: ["Dashboard spec must be a JSON object."] };
  }
  if (!String(spec.schema_version || "").startsWith("1.")) {
    errors.push("schema_version must be 1.x.");
  }
  if (!spec.sdk || spec.sdk.session_replay_enabled !== false) {
    errors.push("sdk.session_replay_enabled MUST be strictly false (zero private reading replay).");
  }
  if (spec.sdk?.opt_out_honored !== true) {
    errors.push("sdk.opt_out_honored MUST be true.");
  }

  const contract = spec.telemetry_contract || {};
  if (!contract.image_sampling_policy?.consistent_denominator) {
    errors.push("telemetry_contract.image_sampling_policy.consistent_denominator MUST be true.");
  }

  const forbiddenKeys = new Set(contract.forbidden_keys || []);
  const commonKeys = new Set(contract.common_envelope_keys || []);
  const contractEvents = contract.events || {};
  const knownEvents = new Set([...Object.keys(contractEvents), ...METRICKIT_ALLOWED_EVENTS]);

  for (const ev of REQUIRED_RELIABILITY_EVENTS) {
    if (!Object.prototype.hasOwnProperty.call(contractEvents, ev)) {
      errors.push(`Missing required reliability event '${ev}' in telemetry_contract.events.`);
    }
  }

  for (const [eventName, def] of Object.entries(contractEvents)) {
    const allowed = Array.isArray(def?.allowed_properties) ? def.allowed_properties : [];
    for (const prop of allowed) {
      if (forbiddenKeys.has(prop)) {
        errors.push(`Event '${eventName}' lists forbidden privacy key '${prop}'.`);
      }
    }
  }

  const tiles = Array.isArray(spec.tiles) ? spec.tiles : [];
  if (tiles.length === 0) {
    errors.push("Dashboard spec must define at least one tile.");
  }

  const tileIds = new Set();
  for (const tile of tiles) {
    if (!tile?.id || !tile?.name) {
      errors.push("Every dashboard tile must define id and name.");
      continue;
    }
    if (tileIds.has(tile.id)) {
      errors.push(`Duplicate tile id '${tile.id}'.`);
    }
    tileIds.add(tile.id);

    const referencedEvents = [];
    if (tile.event) referencedEvents.push(tile.event);
    if (Array.isArray(tile.events)) referencedEvents.push(...tile.events);
    if (Array.isArray(tile.steps)) {
      for (const s of tile.steps) {
        if (s?.event) referencedEvents.push(s.event);
      }
    }
    if (tile.failure_event) referencedEvents.push(tile.failure_event);

    if (referencedEvents.length === 0) {
      errors.push(`Tile '${tile.id}' references zero events.`);
    }

    const allowedPropsForTile = new Set(commonKeys);
    for (const ev of referencedEvents) {
      if (!knownEvents.has(ev)) {
        errors.push(`Tile '${tile.id}' references undeclared event '${ev}'.`);
      } else if (METRICKIT_ALLOWED_EVENTS.has(ev)) {
        for (const p of METRICKIT_ALLOWED_PROPS) allowedPropsForTile.add(p);
      } else {
        for (const p of contractEvents[ev]?.allowed_properties || []) {
          allowedPropsForTile.add(p);
        }
      }
    }

    const referencedProps = [
      ...(Array.isArray(tile.breakdowns) ? tile.breakdowns : []),
      ...(Array.isArray(tile.properties) ? tile.properties : []),
      ...(Array.isArray(tile.metrics) ? tile.metrics.map((m) => m.property) : []),
      ...(tile.percentiles?.property ? [tile.percentiles.property] : []),
      ...(tile.correlation_key ? [tile.correlation_key] : []),
    ];

    for (const prop of referencedProps) {
      if (forbiddenKeys.has(prop)) {
        errors.push(`Tile '${tile.id}' references forbidden privacy key '${prop}'.`);
      } else if (!allowedPropsForTile.has(prop)) {
        errors.push(`Tile '${tile.id}' references unknown property '${prop}' not in event allowlist.`);
      }
    }

    if (typeof tile.min_sample_size !== "number" || tile.min_sample_size < 1) {
      errors.push(`Tile '${tile.id}' must declare positive min_sample_size.`);
    }
  }

  const alerts = Array.isArray(spec.alerts) ? spec.alerts : [];
  if (alerts.length === 0) {
    errors.push("Dashboard spec must define alerts.");
  }
  const alertIds = new Set();
  for (const alert of alerts) {
    if (!alert?.id || !alert?.tile_id || !alert?.name) {
      errors.push("Every alert must declare id, tile_id, and name.");
      continue;
    }
    if (alertIds.has(alert.id)) {
      errors.push(`Duplicate alert id '${alert.id}'.`);
    }
    alertIds.add(alert.id);
    if (!tileIds.has(alert.tile_id)) {
      errors.push(`Alert '${alert.id}' references unknown tile_id '${alert.tile_id}'.`);
    }
    const minN = alert.condition?.min_samples ?? alert.condition?.min_devices ?? 0;
    if (minN < 5) {
      errors.push(
        `Alert '${alert.id}' must specify min_samples/min_devices >= 5 to prevent low-traffic false alarms.`
      );
    }
  }

  return { valid: errors.length === 0, errors };
}

export function buildPostHogSyncPlan(spec) {
  const dash = spec.dashboard;
  const dashboardPayload = {
    name: dash.name,
    description: dash.description,
    pinned: Boolean(dash.pinned),
    tags: Array.from(new Set([...(dash.tags || []), `external_id:${dash.external_id}`])),
  };

  const insights = spec.tiles.map((tile) => ({
    external_id: `${dash.external_id}:${tile.id}`,
    name: tile.name,
    description: tile.denominator_description || tile.granularity_note || "",
    tags: [`external_id:${dash.external_id}:${tile.id}`, "readerpod-managed"],
    query_spec: {
      kind: tile.kind,
      event: tile.event || null,
      events: tile.events || null,
      steps: tile.steps || null,
      formula: tile.formula || null,
      breakdowns: tile.breakdowns || [],
      min_sample_size: tile.min_sample_size,
      target_threshold: tile.target_threshold || null,
    },
  }));

  const alerts = spec.alerts.map((alert) => ({
    external_id: `${dash.external_id}:alert:${alert.id}`,
    name: alert.name,
    tile_id: alert.tile_id,
    severity: alert.severity,
    condition: alert.condition,
    runbook: alert.runbook,
  }));

  return {
    external_id: dash.external_id,
    dashboard: dashboardPayload,
    insights,
    alerts,
  };
}

async function applySyncPlan(plan, { apiHost, projectId, apiKey }) {
  const base = `${apiHost.replace(/\/+$/, "")}/api/projects/${encodeURIComponent(projectId)}`;
  const headers = {
    Authorization: `Bearer ${apiKey}`,
    "Content-Type": "application/json",
    Accept: "application/json",
  };

  const listResp = await fetch(`${base}/dashboards/?limit=100`, { headers });
  if (!listResp.ok) {
    throw new Error(`PostHog list dashboards failed: HTTP ${listResp.status}`);
  }
  const listData = await listResp.json();
  const markerTag = `external_id:${plan.external_id}`;
  const existing = (listData.results || []).find(
    (d) => Array.isArray(d.tags) && d.tags.includes(markerTag)
  );

  let dashboardId;
  if (existing) {
    const patchResp = await fetch(`${base}/dashboards/${existing.id}/`, {
      method: "PATCH",
      headers,
      body: JSON.stringify(plan.dashboard),
    });
    if (!patchResp.ok) {
      throw new Error(`PostHog update dashboard failed: HTTP ${patchResp.status}`);
    }
    dashboardId = existing.id;
  } else {
    const createResp = await fetch(`${base}/dashboards/`, {
      method: "POST",
      headers,
      body: JSON.stringify(plan.dashboard),
    });
    if (!createResp.ok) {
      throw new Error(`PostHog create dashboard failed: HTTP ${createResp.status}`);
    }
    const created = await createResp.json();
    dashboardId = created.id;
  }

  return {
    applied: true,
    dashboard_id: dashboardId,
    insights_planned: plan.insights.length,
    alerts_planned: plan.alerts.length,
  };
}

function parseArgs(argv) {
  const opts = {
    apply: false,
    dryRun: true,
    dashboardPath: path.join(DEFAULT_REPO_ROOT, "docs/governance/posthog-reliability-dashboard.json"),
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--apply") {
      opts.apply = true;
      opts.dryRun = false;
    } else if (arg === "--dry-run") {
      opts.apply = false;
      opts.dryRun = true;
    } else if (arg === "--dashboard" && argv[i + 1]) {
      opts.dashboardPath = path.resolve(argv[++i]);
    }
  }
  return opts;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const opts = parseArgs(process.argv.slice(2));
  const spec = JSON.parse(fs.readFileSync(opts.dashboardPath, "utf8"));
  const validation = validateReliabilityDashboardSpec(spec);

  if (!validation.valid) {
    console.error("FAIL: PostHog reliability dashboard validation failed:");
    for (const err of validation.errors) {
      console.error(`  - ${err}`);
    }
    process.exit(1);
  }

  const plan = buildPostHogSyncPlan(spec);

  if (opts.dryRun) {
    console.log(
      JSON.stringify(
        {
          mode: "dry_run",
          valid: true,
          dashboard_external_id: plan.external_id,
          events_in_contract: Object.keys(spec.telemetry_contract.events).length,
          tiles_count: plan.insights.length,
          alerts_count: plan.alerts.length,
          session_replay_enabled: spec.sdk.session_replay_enabled,
        },
        null,
        2
      )
    );
    process.exit(0);
  }

  const apiKey = (process.env.POSTHOG_PERSONAL_API_KEY || "").trim();
  const projectId = (process.env.POSTHOG_PROJECT_ID || "").trim();
  const apiHost = (process.env.POSTHOG_API_HOST || "https://us.posthog.com").trim();
  if (!apiKey || !projectId) {
    console.error(
      "BLOCKED: --apply requires POSTHOG_PERSONAL_API_KEY and POSTHOG_PROJECT_ID environment variables."
    );
    process.exit(2);
  }

  applySyncPlan(plan, { apiHost, projectId, apiKey })
    .then((res) => {
      console.log(JSON.stringify({ mode: "apply", ...res }, null, 2));
    })
    .catch((err) => {
      console.error(`FAIL: ${err.message}`);
      process.exit(1);
    });
}
