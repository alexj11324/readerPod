// Regression (Alex): single-seed no-handle name-derived composite keys must stay
// diagnostic-only even with keyCollisionCount===1 — person B's retry/shard must never
// verify through person A's same-host same-name record. Handle positive control preserved.
import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

test("uncorroborated name-derived composite key never verifies, even single-seed", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "matrix-weak-key-"));
  const infraRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
  const storePath = path.join(tmp, "store.json");
  const baselinePath = path.join(tmp, "baseline.json");
  const outputPath = path.join(tmp, "out.json");
  const overlayPath = path.join(tmp, "overlay-manifest.json");

  const rec = (authorId, domain, name, articles, sameAs = [], profileUrl = null) => ({
    schema_version: 2,
    author_id: authorId,
    domain,
    display_name: name,
    normalized_name: name.toLowerCase(),
    articles,
    cross_platform_evidence: [],
    same_as: sameAs,
    profile_url: profileUrl,
    enrichment_status: "completed",
  });
  const enc = (value) => ({ value: Buffer.from(JSON.stringify(value), "utf8").toString("base64") });
  // Person A's existing record at the same host+name.
  const personA = rec("aaaaaaaa-1111-4111-8111-111111111111", "examplepub.com", "Sam Smith", [
    { title: "A work", url: "https://examplepub.com/p/a-work", content_kind: "article" },
  ]);
  // Handle-corroborated positive control record.
  const controlled = rec("bbbbbbbb-2222-4222-8222-222222222222", "x.com", "Jo Smith", [
    { title: "Jo work", url: "https://x.com/josmith/status/1", content_kind: "x_article" },
  ], ["https://x.com/josmith"]);
  // Exact author-archive/profile-corroborated positive control.
  const profiled = rec("cccccccc-3333-4333-8333-333333333333", "examplepub.com", "Roe Smith", [
    { title: "Roe work", url: "https://examplepub.com/p/roe-work", content_kind: "article" },
  ], [], "https://examplepub.com/authors/roe-smith");
  // Substack immutable-person oracle positive: bare publication roots cannot verify, but
  // independently collected first-party uid/handle evidence can select the correct record.
  const correctSubstack = rec("dddddddd-4444-4444-8444-444444444444", "thebignewsletter.com", "Matt Stoller", [
    { title: "Matt work", url: "https://thebignewsletter.com/p/matt-work", content_kind: "newsletter", substack_user_id: "759128", substack_byline_handle: "mattstoller" },
  ]);
  correctSubstack.bibliography_exhausted = true;
  correctSubstack.next_archive_urls = [];
  const wrongSubstack = rec("eeeeeeee-5555-4555-8555-555555555555", "thebignewsletter.com", "Matt Stoller", [
    { title: "Wrong matt work", url: "https://thebignewsletter.com/p/wrong-matt-work", content_kind: "newsletter", substack_user_id: "999999", substack_byline_handle: "wrongmatt" },
  ]);
  fs.writeFileSync(storePath, JSON.stringify({
    objects: {
      "authors/by-key/examplepub.com::sam-smith.json": enc(personA),
      "authors/by-key/x.com::josmith.json": enc(controlled),
      "authors/by-key/examplepub.com::roe-smith.json": enc(profiled),
      "authors/by-key/thebignewsletter.com::matt-stoller.json": enc(correctSubstack),
      "authors/by-key/x.com::matt-stoller.json": enc(wrongSubstack),
    },
  }));
  fs.writeFileSync(baselinePath, JSON.stringify({
    "Sam Smith@examplepub.com": {
      expected_urls: ["https://examplepub.com/p/a-work"],
      exhaustive: true, source: "test", baseline_query: "test", crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
    "Jo Smith@x.com": {
      expected_urls: ["https://x.com/josmith/status/1"],
      exhaustive: true, source: "test", baseline_query: "test", crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
    "Roe Smith@examplepub.com": {
      expected_urls: ["https://examplepub.com/p/roe-work"],
      exhaustive: true, source: "test", baseline_query: "test", crawl_cutoff: "2026-01-01T00:00:00.000Z",
    },
    "Matt Stoller@www.thebignewsletter.com": {
      expected_urls: ["https://thebignewsletter.com/p/matt-work"],
      exhaustive: true, source: "test", baseline_query: "test", crawl_cutoff: "2026-01-01T00:00:00.000Z",
      platform_person: { platform: "substack", user_id: "759128", handle: "mattstoller" },
    },
  }));

  // Single seed per row — collision count is 1 for both. Sam has NO handle: the
  // name-derived composite must not verify. Jo has a handle: positive control must verify.
  fs.writeFileSync(overlayPath, JSON.stringify({
    // Root remains publication-level evidence only and must not verify a person.
    "examplepub.com::sam-smith": { profileUrl: "https://examplepub.com/" },
    "examplepub.com::roe-smith": { profileUrl: "https://examplepub.com/authors/roe-smith" },
  }));
  const seeds = [
    "person:sam-smith-b | Sam Smith@examplepub.com",
    "person:jo-smith | Jo Smith (@josmith)@x.com",
    "person:roe-smith | Roe Smith@examplepub.com",
    "person:matt-stoller | Matt Stoller@www.thebignewsletter.com",
  ].join("\n");
  execFileSync(process.execPath, [path.join(infraRoot, "scripts/matrix-baseline.mjs")], {
    cwd: infraRoot,
    env: {
      ...process.env,
      BASELINE_SEEDS: seeds,
      BASELINE_EXTERNAL_PATH: baselinePath,
      BASELINE_R2_STORE_PATH: storePath,
      BASELINE_OUTPUT_PATH: outputPath,
      BASELINE_OVERLAY_MANIFEST: overlayPath,
    },
    stdio: "pipe",
  });
  const artifact = JSON.parse(fs.readFileSync(outputPath, "utf8"));
  const sam = artifact.rows.find((row) => row.author === "Sam Smith");
  const jo = artifact.rows.find((row) => row.author === "Jo Smith");
  const roe = artifact.rows.find((row) => row.author === "Roe Smith");
  assert.equal(sam.match_verified, false, "name-derived key/root URL alone must never verify (single-seed namesake)");
  assert.equal(jo.match_verified, true, "handle-corroborated positive control still verifies");
  assert.equal(roe.match_verified, true, "exact author-archive/profile corroboration verifies");
  const matt = artifact.rows.find((row) => row.author === "Matt Stoller");
  assert.equal(matt.match_verified, true, "independent substack uid/handle oracle verifies correct person");
  assert.equal(matt.persisted_author_id, "dddddddd-4444-4444-8444-444444444444", "wrong-uid same-name record must not win");
  assert.equal(matt.pipeline_closure, "positive_exhausted", "record-level positive closure is reported separately");
  assert.equal(artifact.summary.persons_all_platform_baselines_exhaustive, 4, "baseline exhaustiveness is explicit");
  assert.equal(artifact.summary.persons_all_platforms_pipeline_exhausted, 1, "only the positively closed record counts as pipeline-exhausted");
  assert.equal(artifact.summary.persons_all_platforms_exhaustive, undefined, "misleading legacy field removed");
});
