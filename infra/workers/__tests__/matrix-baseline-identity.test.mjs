import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const comparator = fileURLToPath(new URL("../../scripts/matrix-baseline.mjs", import.meta.url));

function compare(t, records, handles, options = {}) {
  const dir = mkdtempSync(join(tmpdir(), "matrix-identity-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const store = join(dir, "store.json");
  const baseline = join(dir, "baseline.json");
  const output = join(dir, "result.json");
  const objects = Object.fromEntries(Object.entries(records).map(([key, record]) => [
    "authors/" + key + ".json", { value: Buffer.from(JSON.stringify(record)).toString("base64") },
  ]));
  writeFileSync(store, JSON.stringify({ objects }));
  writeFileSync(baseline, JSON.stringify(options.inventory ?? Object.fromEntries(handles.map((handle) => [
    handle + "@x.com", { expected_urls: [], exhaustive: true },
  ]))));
  const costs = join(dir, "summary.json");
  if (options.costs) writeFileSync(costs, JSON.stringify({ cost_instrumentation: options.costs }));
  execFileSync(process.execPath, [comparator], {
    stdio: "pipe",
    env: {
      ...process.env,
      BASELINE_R2_STORE_PATH: store,
      BASELINE_EXTERNAL_PATH: baseline,
      BASELINE_OUTPUT_PATH: output,
      COLD_START_SUMMARY_PATH: costs,
      BASELINE_SEEDS: options.seeds ?? handles.map((handle) => "person:" + handle + " | " + handle + " (@" + handle + ")@x.com").join("\n"),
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

test("inventory coverage follows each source, cutoff and partial state independently", t => {
  const origin = "https://www.writer.example";
  const seen = origin + "/seen";
  const cutoff = "2025-06-01T00:00:00Z";
  const old = "2024-01-01T00:00:00Z";
  const later = "2026-01-01T00:00:00Z";
  const works = [
    { url: "https://writer.example/seen/", content_kind: "article" },
    { url: origin + "/old", content_kind: "discussion", published_at: old },
    { url: origin + "/new", content_kind: "qanda", published_at: later },
    { url: origin + "/undated", content_kind: "newsletter" },
    { url: "https://other.example/outside", content_kind: "article" },
    ...["video", "podcast", "book", "excluded_non_article"].map(content_kind => ({ url: origin + "/" + content_kind, content_kind })),
  ];
  for (const exhaustive of [true, false]) {
    for (const date of [cutoff, null]) {
      const key = "Writer@writer.substack.com";
      const result = compare(t, {
        "by-key/writer.substack.com::writer": { author_id: "canonical", articles: exhaustive ? works : works.toReversed() },
      }, [], {
        seeds: "person:writer-42 | " + key,
        inventory: { [key]: {
          expected_urls: [seen, origin + "/missing"], exhaustive,
          crawl_cutoff: date, crawl_cutoff_provenance: date ? "frozen" : undefined,
        } },
      });
      const [row] = result.rows;
      assert.equal(row.person_id, "writer-42");
      assert.equal(row.baseline.crawl_cutoff, date);
      assert.equal(row.baseline.provenance_incomplete, !date);
      assert.equal(row.baseline.crawl_cutoff_provenance, date ? "frozen" : null);
      assert.equal(row.observed_count_in_scope, 4);
      assert.equal(row.observed_count_cross_source, 1);
      assert.equal(row.expected_count, exhaustive ? 2 : null);
      assert.equal(row.baseline.collected_count, 2);
      assert.equal(row.recall_vs_baseline, exhaustive ? 0.5 : null);
      assert.deepEqual(row.missing_urls, [origin + "/missing"]);
      assert.equal(row.extra_temporal_split.post_cutoff_unscored_count, date ? 1 : 0);
      assert.equal(row.extra_temporal_split.temporal_unknown_count, date ? 1 : 3);
      assert.equal(row.extra_temporal_split.proven_false_positive_count, exhaustive ? Number(Boolean(date)) : null);
      assert.equal(row.observed_not_in_partial_baseline.length, exhaustive ? 0 : 3);
    }
  }
});

test("only distinct platforms with verified bindings can consolidate a person", t => {
  for (const [second, status] of [
    [null, "partial_insufficient_evidence"], ["one", "merged"], ["two", "duplicate_live"],
  ]) {
    for (const reverse of [false, true]) {
      const seeds = ["person:reed | Taylor Reed@first.example", "person:reed | Taylor Reed@second.example",
        "person:unknown | Taylor Reed@third.example"];
      const record = id => ({ author_id: id, display_name: "Taylor Reed", articles: [] });
      const records = { "by-key/first.example::taylor-reed": record("one") };
      if (second) records["by-key/second.example::taylor-reed"] = record(second);
      const result = compare(t, records, [], {
        seeds: (reverse ? seeds.toReversed() : seeds).join("\n"),
        inventory: Object.fromEntries(seeds.map(key => [key.split(" | ")[1], { exhaustive: true, expected_urls: [] }])),
      });
      assert.equal(result.rows.length, 3);
      assert.equal(result.persons.length, 2);
      const person = result.persons.find(p => p.canonical_person_key === "reed");
      assert.equal(person.canonical_consolidation_status, status);
      assert.equal(person.matched_platform_count, second ? 2 : 1);
      assert.deepEqual(person.canonical_author_ids.sort(), second === "two" ? ["one", "two"] : ["one"]);
      for (const row of person.platform_rows) assert.equal(row.match_verified, Boolean(row.persisted_author_id));
      const unknown = result.persons.find(p => p.canonical_person_key === "unknown");
      assert.equal(unknown.canonical_consolidation_status, "single_platform_unverified");
      assert.deepEqual(unknown.canonical_author_ids, []);
    }
  }
});

test("same-name seed collisions never let a measurement id borrow a live catalog", t => {
  for (const n of [2, 3, 9]) {
    const name = "Taylor Reed@journal.example";
    const result = compare(t, {
      "by-key/journal.example::taylor-reed": { author_id: "person-1", display_name: "Taylor Reed", articles: [{ url: "https://journal.example/work" }] },
    }, [], {
      seeds: Array.from({ length: n }, (_, i) => "person:person-" + i + " | " + name).join("\n"),
      inventory: { [name]: { expected_urls: [], exhaustive: true } },
    });
    assert.equal(result.distinct_person_count, n);
    for (const row of result.rows) {
      assert.equal(row.match_verified, false);
      assert.equal(row.observed_count_in_scope, 0);
      assert.equal(row.precision_positive_zero, null);
      assert.deepEqual(row.diagnostic_candidate_ids, ["person-1"]);
    }
  }
});

test("absent measurements, empty searches and skipped decodes have distinct totals", t => {
  const key = "google-news-candidates/v1/" + createHash("sha256").update("writer").digest("hex");
  for (const prefix of ["", "google_news_decode_"]) {
    for (const n of [0, 1, 4]) {
      const candidates = Array.from({ length: n }, () => [
        { decode_reason: prefix + "budget_exhausted" }, { decode_reason: prefix + "circuit_open" },
        { decode_reason: prefix + "not_requested" }, { decode_reason: "decode_error" },
        { decode_reason: "decode_failed", target_url: "https://journal.example/work" },
      ]).flat();
      const result = compare(t, { [key]: { candidates } }, ["writer", "unmeasured"], {
        costs: { active: true, jev_configured: false, firecrawl_configured: true, http_requests_by_host: {}, per_seed_enrich_ms: { "x.com::writer": 31 } },
      });
      const [writer, other] = result.rows;
      assert.equal(writer.google_news_invoked, true);
      assert.equal(writer.google_news_candidate_count, 5 * n);
      assert.equal(writer.google_news_decode_not_attempted, 3 * n);
      assert.equal(writer.google_news_decode_failures, n);
      assert.equal(writer.jev_configured, false);
      assert.equal(writer.firecrawl_configured, true);
      assert.equal(writer.enrich_elapsed_ms, 31);
      assert.equal(other.google_news_invoked, false);
      assert.equal(other.google_news_candidate_count, null);
      assert.equal(other.enrich_elapsed_ms, null);
    }
  }
});
