import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const comparator = fileURLToPath(new URL("../../scripts/matrix-baseline.mjs", import.meta.url));

function compare(t, records, handles) {
  const dir = mkdtempSync(join(tmpdir(), "matrix-identity-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const store = join(dir, "store.json");
  const baseline = join(dir, "baseline.json");
  const output = join(dir, "result.json");
  const objects = Object.fromEntries(Object.entries(records).map(([key, record]) => [
    "authors/" + key + ".json", { value: Buffer.from(JSON.stringify(record)).toString("base64") },
  ]));
  writeFileSync(store, JSON.stringify({ objects }));
  writeFileSync(baseline, JSON.stringify(Object.fromEntries(handles.map((handle) => [
    handle + "@x.com", { expected_urls: [], exhaustive: true },
  ]))));
  execFileSync(process.execPath, [comparator], {
    stdio: "pipe",
    env: {
      ...process.env,
      BASELINE_R2_STORE_PATH: store,
      BASELINE_EXTERNAL_PATH: baseline,
      BASELINE_OUTPUT_PATH: output,
      BASELINE_SEEDS: handles.map((handle) => "person:" + handle + " | " + handle + " (@" + handle + ")@x.com").join("\n"),
    },
  });
  return JSON.parse(readFileSync(output, "utf8"));
}

test("an empty X baseline needs an exhausted numeric walk for the requested account", (t) => {
  const records = {};
  for (const handle of ["blocked", "empty", "wrong", "extra"]) {
    const edge = {
      publisher_domain: "x.com", corroborated: true, x_user_id: "123",
      corroboration_url: "https://x.com/" + handle,
      recall_official_total: 0, recall_work_count: 0, recall_exhausted: true, recall_failure: "none",
    };
    if (handle === "blocked") Object.assign(edge, { recall_exhausted: false, recall_failure: "profile_discovery_failed" });
    if (handle === "wrong") edge.corroboration_url = "https://otherx.com/wrong";
    records["by-key/x.com::" + handle] = { author_id: handle };
    records["by-id/" + handle] = {
      author_id: handle, domain: "x.com", display_name: handle, cross_platform_evidence: [edge],
      articles: handle === "extra" ? [{ url: "https://x.com/extra/status/123", content_kind: "x_article" }] : [],
    };
  }
  const result = compare(t, records, ["blocked", "empty", "wrong", "extra", "missing"]);
  assert.deepEqual(result.rows.map((r) => r.precision_positive_zero), [null, true, null, false, null]);
  assert.equal(result.summary.zero_baseline_unverified, 3);
  assert.equal(result.summary.positive_zero_precision_failures, 1);
});

test("resolve retired composite IDs, report unattached live IDs and never score their works by name", (t) => {
  const result = compare(t, {
    "by-key/x.com::writer": { author_id: "old" },
    "by-id/old": { alias_of: "current" },
    "by-id/current": { author_id: "current", domain: "x.com", display_name: "writer", articles: [] },
    "by-id/other": { author_id: "other", domain: "x.com", display_name: "writer", articles: [{ url: "https://x.com/other/status/456" }] },
    "by-key/x.com::broken": { author_id: "cycle" },
    "by-id/cycle": { alias_of: "cycle" },
  }, ["writer", "broken"]);
  assert.equal(result.rows[0].persisted_author_id, "current");
  assert.equal(result.rows[0].observed_count_in_scope, 0);
  assert.equal(result.rows[1].match_verified, false);
  assert.deepEqual(result.identity_audit.unreferenced_live.map((r) => r.author_id), ["other"]);
  assert.deepEqual(result.identity_audit.unresolved_keys, ["authors/by-key/x.com::broken.json"]);
  assert.equal(result.summary.persons_duplicate_live, 0);
});
