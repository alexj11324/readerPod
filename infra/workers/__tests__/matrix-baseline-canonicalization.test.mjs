import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

test("matrix comparator resolves canonical www-stripped and punctuation-normalized composite keys", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "matrix-baseline-canonical-"));
  const infraRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
  const storePath = path.join(tmp, "store.json");
  const baselinePath = path.join(tmp, "baseline.json");
  const outputPath = path.join(tmp, "out.json");
  const manifestPath = path.join(tmp, "manifest.json");
  fs.writeFileSync(manifestPath, JSON.stringify({
    "noahpinion.blog::noah-smith": { profileUrl: "https://www.noahpinion.blog/about", homepageUrl: null },
  }));

  const rec = (authorId, domain, name, articles) => ({
    schema_version: 2,
    author_id: authorId,
    domain,
    display_name: name,
    normalized_name: name.toLowerCase(),
    articles,
    cross_platform_evidence: [],
    same_as: [],
    enrichment_status: "completed",
  });
  const enc = (value) => ({ value: Buffer.from(JSON.stringify(value), "utf8").toString("base64") });
  const noah = { ...rec("11111111-1111-4111-8111-111111111111", "noahpinion.blog", "Noah Smith", [
    { title: "Expected", url: "https://www.noahpinion.blog/p/expected", content_kind: "article" },
  ]), same_as: ["https://www.noahpinion.blog/about"] };
  const sven = rec("22222222-2222-4222-8222-222222222222", "svenbeckert.com", "Sven Beckert", []);
  const casey = rec("33333333-3333-4333-8333-333333333333", "platformer.news", "Casey Newton", []);
  fs.writeFileSync(storePath, JSON.stringify({
    objects: {
      "authors/by-key/noahpinion.blog::noah-smith.json": enc(noah),
      "authors/by-key/x.com::sven-beckert.json": enc(sven),
      "authors/by-key/x.com::caseynewton.json": enc(casey),
    },
  }));
  fs.writeFileSync(baselinePath, JSON.stringify({
    "Noah Smith@www.noahpinion.blog": {
      expected_urls: ["https://www.noahpinion.blog/p/expected"],
      exhaustive: true,
      source: "test",
      baseline_query: "test",
      crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
    "Sven Beckert@x.com": {
      expected_urls: [],
      exhaustive: true,
      source: "test",
      baseline_query: "test",
      crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
    "Casey Newton@x.com": {
      expected_urls: [],
      exhaustive: true,
      source: "test",
      baseline_query: "test",
      crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
  }));

  const seeds = [
    "person:noah-smith | Noah Smith@www.noahpinion.blog",
    "person:sven-beckert | Sven Beckert (@Sven_Beckert)@x.com",
    "person:casey-newton | Casey Newton (@CaseyNewton)@x.com",
  ].join("\n");
  execFileSync(process.execPath, [path.join(infraRoot, "scripts/matrix-baseline.mjs")], {
    cwd: infraRoot,
    env: {
      ...process.env,
      BASELINE_SEEDS: seeds,
      BASELINE_EXTERNAL_PATH: baselinePath,
      BASELINE_R2_STORE_PATH: storePath,
      BASELINE_OUTPUT_PATH: outputPath,
      BASELINE_OVERLAY_MANIFEST: manifestPath,
    },
    stdio: "pipe",
  });
  const artifact = JSON.parse(fs.readFileSync(outputPath, "utf8"));
  assert.equal(artifact.rows.length, 3);
  for (const row of artifact.rows) {
    assert.equal(row.match_verified, true, `${row.author}@${row.domain} must verify through canonical production composite keys`);
    assert.equal(row.persisted_found, true);
  }
  const noahRow = artifact.rows.find((row) => row.author === "Noah Smith");
  assert.equal(noahRow.observed_count_in_scope, 1);
  assert.equal(noahRow.recall_vs_baseline, 1);
});
