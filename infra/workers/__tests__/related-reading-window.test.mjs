import assert from "node:assert/strict";
import test from "node:test";
import { prepareReadingFilter, READING_TTL, readingKey } from "../public-reading.ts";

async function article(index, now) {
  const source = "journal-" + index + ".example.org";
  const title = "An independently verified synthetic technical article " + index;
  const evidence = { content_kind: "article", domain: source, evidence_level: "metadata_only", source, title };
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(evidence)));
  return { canonical_url: "https://" + source + "/articles/synthetic", content_kind: "article",
    source_domain: source, source_name: source, title, summary: "", reading_time_minutes: 8,
    published_at: now.toISOString(), discovered_at: now.toISOString(), topics: ["ai"], word_count: 1000,
    quality_weight: 0.9, jev_assessed: true, jev_assessed_at: now.toISOString(), jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report", jev_evidence_level: "metadata_only",
    jev_evidence_hash: Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("") };
}

test("Related scopes publication membership before reviewing the body proof window", async () => {
  const now = new Date();
  const offered = await article(1, now);
  const episode = { canonical_url: "https://podcasts.apple.com/us/podcast/synthetic/id123?i=456",
    content_kind: "podcast_episode", rights_state: "metadata_only", source_domain: "podcasts.apple.com",
    source_slug: "apple-test", title: "Synthetic chart episode", external_guid: "apple-episode:456" };
  let outsideReads = 0;
  const outside = Array.from({ length: 4999 }, (_, i) => ({
    canonical_url: "https://elsewhere.example.org/reading/" + i,
    get content_kind() { outsideReads++; return "article"; },
  }));
  const snapshot = { automated: true, podcast_sources_checked: true, run_completed_at: now.toISOString(),
    items: [...outside, episode, offered] };
  const heads = [];
  const env = { DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true",
    CONTENT_BUCKET: { async head(key) { heads.push(key); return { key, uploaded: now }; },
      async list() { assert.fail("Related must not LIST"); } } };
  const input = new Set([offered.canonical_url, episode.canonical_url, "https://missing.example.org/article"]);
  const proof = await prepareReadingFilter(env, snapshot, undefined, input);
  assert.equal(proof.ready, true);
  assert.equal(outsideReads, 0);
  assert.deepEqual(heads, [readingKey(offered.canonical_url)]);
  assert.equal(proof.eligible(offered), true);
  assert.equal(proof.eligible(episode), true);
  assert.equal(proof.eligible({ ...offered, url: "https://not-matched.example.org/" }), false);
  assert.equal(proof.freshAt(offered, now.getTime() + READING_TTL), false);
  assert.equal(proof.freshAt(episode, now.getTime()), true);
  const removed = await prepareReadingFilter(env, { ...snapshot, items: [episode] }, undefined, input);
  assert.equal(removed.eligible(offered), false);
  assert.equal(removed.eligible(episode), true);
});

test("Related windows allow at most six concurrent R2 HEADs", async () => {
  const now = new Date();
  const items = await Promise.all(Array.from({ length: 20 }, (_, index) => article(index, now)));
  const snapshot = { automated: true, run_completed_at: now.toISOString(), items };
  for (let size = 1; size <= items.length; size++) {
    const offered = new Set(items.slice(0, size).map(item => item.canonical_url));
    let active = 0;
    let peak = 0;
    const env = { DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true", CONTENT_BUCKET: {
      async head(key) {
        active++;
        peak = Math.max(peak, active);
        await new Promise(resolve => setImmediate(resolve));
        active--;
        return { key, uploaded: now };
      },
    } };
    const proof = await prepareReadingFilter(env, snapshot, undefined, offered);
    assert.equal(proof.ready, true);
    assert.ok(peak > 0 && peak <= 6, `window of ${size} reached ${peak} concurrent HEADs`);
    assert.equal(active, 0);
    assert.deepEqual(items.filter(proof.eligible).map(item => item.canonical_url), [...offered]);
  }
});

test("Related rejects an oversized offered window before catalog or R2 work", async () => {
  let reads = 0;
  const snapshot = { automated: true, get items() { reads++; return []; } };
  const env = { DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true",
    CONTENT_BUCKET: { async head() { reads++; }, async list() { reads++; } } };
  const keys = new Set(Array.from({ length: 21 }, (_, i) => "https://offered.example.org/" + i));
  const result = await prepareReadingFilter(env, snapshot, undefined, keys);
  assert.equal(result.ready, false);
  assert.equal(reads, 0);
});

test("Related revalidates a chart edition's lifetime at final response time", async () => {
  const now = new Date();
  const episode = { canonical_url: "https://podcasts.apple.com/us/podcast/synthetic/id123?i=456",
    content_kind: "podcast_episode", rights_state: "metadata_only", source_domain: "podcasts.apple.com",
    source_slug: "apple-test", title: "Synthetic chart episode", external_guid: "apple-episode:456" };
  const env = { DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true",
    CONTENT_BUCKET: { async head() { assert.fail("Chart metadata is not an article body"); },
      async list() { assert.fail("Related must not LIST"); } } };
  const proof = await prepareReadingFilter(env, { automated: true, podcast_sources_checked: true,
    run_completed_at: now.toISOString(), items: [episode] }, undefined, new Set([episode.canonical_url]));
  assert.equal(proof.ready, true);
  assert.equal(proof.eligible(episode), true);
  assert.equal(proof.freshAt(episode, now.getTime() + READING_TTL - 1), true);
  assert.equal(proof.freshAt(episode, now.getTime() + READING_TTL), false);
});

test("every offered window proves only its published members and rechecks expiry at response time", async () => {
  const now = new Date();
  const items = await Promise.all(Array.from({ length: 25 }, (_, index) => article(index, now)));
  for (const size of [1, 2, 5, 10, 19, 20, 21, 25]) {
    const offered = new Set(items.slice(0, size).map(row => row.canonical_url));
    const published = items.filter((_, index) => index % 3 !== 1).reverse();
    const expected = new Set(published.map(row => row.canonical_url).filter(url => offered.has(url)));
    const heads = [];
    const env = { DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true", CONTENT_BUCKET: {
      async head(key) { heads.push(key); return { key, uploaded: now }; },
      async list() { assert.fail("Related must not scan all objects"); },
    } };
    const proof = await prepareReadingFilter(env, {
      automated: true, run_completed_at: now.toISOString(), items: published,
    }, undefined, offered);
    assert.equal(proof.ready, size <= 20);
    if (!proof.ready) {
      assert.equal(heads.length, 0);
      continue;
    }
    assert.deepEqual(heads.sort(), Array.from(expected, url => readingKey(url)).sort());
    for (const item of items) {
      const member = expected.has(item.canonical_url);
      assert.equal(proof.eligible(item), member);
      if (member) {
        for (const delta of [-1000, -1, 0, 1, 1000]) {
          assert.equal(proof.freshAt(item, now.getTime() + READING_TTL + delta), delta < 0);
        }
      }
    }
  }
});
