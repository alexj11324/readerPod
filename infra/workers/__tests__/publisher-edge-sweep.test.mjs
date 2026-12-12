// Regression: Aaron Rupar duplicate_live shape — two live canonical records for one
// natural person (publisher record + personal substack record), keyed platform-person
// bindings written for corroborated publisher edges. The reconciliation sweep must
// converge them deterministically: lowest id wins, loser tombstoned, works unioned.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { reconcilePublisherEdgeDuplicateIdentities } from "../author-registry.ts";

function makeMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const text = store.get(key);
      return { key, etag: `e-${key}`, async json() { return JSON.parse(text); }, async text() { return text; } };
    },
    async put(key, value) { store.set(key, typeof value === "string" ? value : String(value)); return { key }; },
    async delete(keys) { for (const k of Array.isArray(keys) ? keys : [keys]) store.delete(k); },
    async list(options = {}) {
      const objects = Array.from(store.keys()).filter((k) => k.startsWith(options.prefix || "")).sort()
        .slice(0, options.limit || 1000).map((key) => ({ key }));
      return { objects, truncated: false };
    },
  };
}

const winnerId = "b7ad2ae7-0000-4000-8000-000000000001";
const loserId = "ecddb1e4-0000-4000-8000-000000000002";

function aaronRecord(authorId, domain, titles) {
  return {
    schema_version: 2,
    author_id: authorId,
    domain,
    display_name: "Aaron Rupar",
    normalized_name: "aaron rupar",
    is_personal_site: domain.includes("substack"),
    catalog_state: "admitted",
    articles: titles.map((t, i) => ({
      url: `https://${domain}/p/${i}`,
      title: t,
      author_name: "Aaron Rupar",
      content_kind: "newsletter",
      substack_user_id: "696120",
      substack_byline_handle: "aaronrupar",
    })),
    cross_platform_evidence: [
      { publisher_domain: "vox.com", corroborated: true, claim_source: "https://x.com/atrupar" },
    ],
    same_as: ["https://x.com/atrupar"],
    continuation_ledger: [],
    next_archive_urls: [],
    fetched_page_urls: [],
    updated_at: "2026-12-11T00:00:00.000Z",
    revision: 1,
  };
}

describe("publisher-edge reconciliation sweep — Aaron Rupar shape", () => {
  it("merges two live records sharing one platform-person key deterministically", async () => {
    const bucket = makeMemoryR2Bucket();
    // Winner sorts first by author id (b7ad… < ecdd…).
    await bucket.put(`authors/by-id/${winnerId}.json`, JSON.stringify(aaronRecord(winnerId, "publicnotice.co", ["w1", "shared"])));
    await bucket.put(`authors/by-id/${loserId}.json`, JSON.stringify(aaronRecord(loserId, "aaronrupar.substack.com", ["l1", "shared"])));
    // Keyed bindings as written by saveAuthorRegistryRecord for corroborated edges:
    // same platform person key, different per-author key suffixes — the exact shape the
    // overlay pilot was missing.
    const enc = (s) => s.replace(/[^a-z0-9:-]/gi, "_").slice(0, 80);
    const encAid = (s) => s.toLowerCase().replace(/[^a-z0-9-]/gi, "_").slice(0, 64);
    const pk = enc("substack:uid:696120");
    await bucket.put(`authors/by-publisher-edge/vox.com/aaron-rupar__pk_${pk}__aid_${encAid(winnerId)}.json`, JSON.stringify({ author_id: winnerId }));
    await bucket.put(`authors/by-publisher-edge/vox.com/aaron-rupar__pk_${pk}__aid_${encAid(loserId)}.json`, JSON.stringify({ author_id: loserId }));

    const metrics = await reconcilePublisherEdgeDuplicateIdentities({ CONTENT_BUCKET: bucket });
    assert.equal(metrics.duplicate_groups, 1, "exactly one duplicate group");
    assert.equal(metrics.merged_groups, 1, "group must merge");
    assert.equal(metrics.failed_groups, 0);

    // Winner survives with unioned works; loser is an alias tombstone.
    const winnerObj = await bucket.get(`authors/by-id/${winnerId}.json`);
    assert.ok(winnerObj, "winner record live");
    const winner = await winnerObj.json();
    assert.equal(typeof winner.alias_of, "undefined", "winner is not tombstoned");
    const urls = new Set((winner.articles || []).map((a) => a.url));
    assert.ok([...urls].some((u) => u.includes("publicnotice.co")), "winner keeps own works");
    assert.ok([...urls].some((u) => u.includes("aaronrupar.substack.com")), "loser works unioned in");
    const loserObj = await bucket.get(`authors/by-id/${loserId}.json`);
    const loser = loserObj ? await loserObj.json() : null;
    assert.ok(!loser || loser.alias_of === winnerId, "loser tombstoned to winner or removed");

    // Idempotent: second sweep sees no live divergence.
    const second = await reconcilePublisherEdgeDuplicateIdentities({ CONTENT_BUCKET: bucket });
    assert.equal(second.failed_groups, 0);
  });
});

// Regression: both merge layers must union first-party platform identity onto the surviving
// row — a shallow feed copy arriving before/after the archive-walk copy must never erase
// substack uid/handle, or keyed bindings are unwriteable in real runs.
import { deduplicateAndMergeArticles } from "../author-registry.ts";

describe("platform identity union across merge layers", () => {
  it("deduplicateAndMergeArticles preserves substack uid/handle from either copy", async () => {
    const shallow = {
      url: "https://publicnotice.co/p/example", title: "Example", author_name: "Aaron Rupar",
      content_kind: "newsletter", source_domain: "publicnotice.co",
    };
    const deep = { ...shallow, substack_user_id: "696120", substack_byline_handle: "aaronrupar" };
    const fwd = await deduplicateAndMergeArticles([shallow], [deep]);
    const rev = await deduplicateAndMergeArticles([deep], [shallow]);
    assert.equal(fwd.merged[0]?.substack_user_id, "696120", "uid survives shallow-first merge");
    assert.equal(fwd.merged[0]?.substack_byline_handle, "aaronrupar");
    assert.equal(rev.merged[0]?.substack_user_id, "696120", "uid survives deep-first merge");
  });
});
