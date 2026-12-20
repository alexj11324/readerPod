import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { createFileBackedR2Bucket } from "../../scripts/coldstart-validation.mjs";

test("competing cold-start claims select one writer for each stored version", async () => {
  for (const n of [1, 2, 5, 32]) {
    for (const initial of [{ etagDoesNotMatch: "*" }, new Headers({ "if-none-match": "*" })]) {
      const bucket = createFileBackedR2Bucket(new Map());
      let onlyIf = initial;
      for (let round = 0; round < 4; round++) {
        const contenders = Array.from({ length: n }, (_, i) => "delivery-" + round + "-" + i);
        const result = await Promise.all(contenders.map((id, i) =>
          bucket.put("run", i % 2 ? new Response(id).body : id, { onlyIf })
        ));
        const winners = result.filter(Boolean);
        assert.equal(winners.length, 1);
        const stored = await bucket.get("run");
        assert.equal(stored.etag, winners[0].etag);
        assert.equal(await stored.text(), contenders[result.indexOf(winners[0])]);
        assert.equal(await bucket.put("run", "stale", { onlyIf }), null);
        onlyIf = { etagMatches: stored.etag };
      }
    }
  }
});

test("file-backed walks visit every selected author exactly once across page boundaries", async () => {
  for (const n of [0, 1, 5, 999, 1000, 1001, 2037]) {
    const keys = Array.from({ length: n }, (_, i) => "authors/by-id/" + i);
    const data = new Map(["other", ...keys.toReversed()].map(key => [key, { value: "" }]));
    const bucket = createFileBackedR2Bucket(data);
    for (const limit of [29, 1000, undefined]) {
      const seen = [];
      let cursor;
      do {
        const page = await bucket.list({ prefix: "authors/by-id/", limit, cursor });
        seen.push(...page.objects.map(item => item.key));
        if (page.truncated) assert.ok(page.cursor && (!cursor || page.cursor > cursor));
        assert.equal(page.truncated, seen.length < n);
        cursor = page.cursor;
      } while (cursor);
      assert.deepEqual(seen, keys.toSorted());
    }
  }
});

const harness = fileURLToPath(new URL("../../scripts/coldstart-validation.mjs", import.meta.url));
const loader = new URL("./ts-loader.mjs", import.meta.url).href;
function run(t, names, manifest) {
  const dir = mkdtempSync(join(tmpdir(), "author-validation-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const summary = join(dir, "summary.json");
  const overlay = join(dir, "overlay.json");
  writeFileSync(overlay, manifest);
  // All external origins are offline. Shorten only this child process's idle checks.
  const setup = `
    globalThis.fetch = async () => new Response(null, { status: 404 });
    const original = globalThis.setTimeout;
    globalThis.setTimeout = (fn, ms, ...args) => original(fn, [200, 3000, 8000].includes(ms) ? 5 : ms, ...args);
  `;
  const result = spawnSync(process.execPath, ["--import", loader, "--import", "data:text/javascript," + encodeURIComponent(setup), harness], {
    encoding: "utf8", timeout: 20000,
    env: {
      PATH: process.env.PATH,
      COLD_START_VALIDATION_NAMES: names, COLD_START_OVERLAY_MANIFEST: overlay,
      COLD_START_R2_PATH: join(dir, "store.json"), COLD_START_SUMMARY_PATH: summary,
      COLD_START_PROGRESS_PATH: join(dir, "progress.json"),
      COLD_START_VALIDATION_WORKERS: "2", COLD_START_REVALIDATE_DELAY_SECONDS: "0",
      COLD_START_TRIGGER: "incomplete_revalidate",
    },
  });
  if (result.error) throw result.error;
  return { ...result, report: result.status === 0 ? JSON.parse(readFileSync(summary, "utf8")) : null };
}

test("invalid seeds and absent exact overlay entries cannot silently reduce the sample", t => {
  for (const [names, manifest, reason] of [
    ["person:missing | Writer", "{}", /invalid overlay seed/],
    ["@journal.example", "{}", /invalid overlay seed/],
    ["Taylor@", "{}", /invalid overlay seed/],
    ["person:one | Taylor (@writer)@x.com", '{"x.com::taylor":{}}', /missing exact entry for seed key x.com::writer/],
    ["Taylor@journal.example", "{bad", /malformed JSON/],
  ]) {
    const result = run(t, names, manifest);
    assert.equal(result.status, 2, result.stderr);
    assert.match(result.stderr, reason);
  }
});

test("the offline validation report scopes rows and cost measurements to the input seeds", t => {
  const manifest = JSON.stringify({
    "journal.example::taylor-reed": { profileUrl: "https://journal.example/by/taylor-reed" },
    "weekly.example::taylor-reed": { profileUrl: "https://weekly.example/by/taylor-reed" },
    "other.example::unselected": {},
  });
  const names = ["person:one | Taylor Reed@journal.example", "person:one | Taylor Reed@weekly.example"];
  for (const list of [names, names.toReversed()]) {
    const result = run(t, list.join("\n"), manifest);
    assert.equal(result.status, 0, result.stderr);
    const report = result.report;
    assert.equal(report.input_seed_count, 2);
    assert.equal(report.unique_seed_keys, 2);
    assert.equal(report.reconciliation_exact, true);
    assert.equal(report.admitted + report.incomplete + report.missing_registry_record, 2);
    assert.deepEqual(report.rows.map(r => r.seed_key).sort(), ["journal.example::taylor-reed", "weekly.example::taylor-reed"]);
    assert.equal(report.provenance.harness_config.overlay_manifest_sha256, createHash("sha256").update(manifest).digest("hex"));
    assert.equal(report.time_compression.compressed, true);
    assert.equal(report.cost_instrumentation.active, true);
    assert.equal(report.cost_instrumentation.jev_configured, false);
    assert.equal(report.cost_instrumentation.firecrawl_configured, false);
    assert.equal(report.cost_instrumentation.requests_total, report.cost_instrumentation.by_status_class["4xx"]);
  }
});
