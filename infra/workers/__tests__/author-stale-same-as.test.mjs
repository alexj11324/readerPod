import assert from "node:assert/strict";
import { test } from "node:test";
import { authorRegistryByIdKey, lookupAuthorRegistry, saveAuthorRegistryRecord } from "../author-registry.ts";

const oldLink = "https://x.com/old_writer";
const newLink = "https://x.com/current_writer";
const first = "aaaaaaaa-1111-2222-3333-000000000000";
const second = "bbbbbbbb-1111-2222-3333-000000000000";

function record(id, link) {
  const domain = id === first ? "legacy.example" : "writer.example";
  return {
    schema_version: 2, author_id: id, display_name: "Casey Lee", normalized_name: "casey lee",
    domain, same_as: [link], is_personal_site: false, updated_at: new Date().toISOString(),
    cached_at: new Date().toISOString(), source: "native_rss_feed", enrichment_status: "completed",
    articles: [{ url: "https://" + domain + "/essays/unique-post-" + (id === first ? 1 : 2), title: "An essay about software number " + (id === first ? 1 : 2),
      evidence_url: "https://" + domain + "/authors/casey-lee/rss", content_kind: "article", source_domain: domain, byline_authors: ["Casey Lee"] }], article_count: 1,
  };
}

function memory() {
  const data = new Map();
  return {
    data,
    async get(key) { return data.has(key) ? { json: async () => structuredClone(data.get(key)) } : null; },
    async put(key, body) { data.set(key, JSON.parse(body)); },
    async list() { return { objects: [], truncated: false }; },
  };
}

async function refreshed() {
  const env = { CONTENT_BUCKET: memory() };
  await saveAuthorRegistryRecord(env, record(first, oldLink));
  const key = [...env.CONTENT_BUCKET.data.keys()].find((k) => k.startsWith("authors/by-same-as/"));
  assert.ok(key);
  await saveAuthorRegistryRecord(env, record(first, newLink));
  // Legacy pointer with no timestamp may still exist after a correction.
  env.CONTENT_BUCKET.data.set(key, { author_id: first });
  return { env, key };
}

function revealOwnerAfterWrite(bucket, key) {
  const owner = bucket.data.get(key);
  assert.equal(owner.author_id, first);
  bucket.data.delete(key);
  const put = bucket.put;
  bucket.put = async (k, body) => {
    await put(k, body);
    if (k === key) bucket.data.set(k, owner);
  };
}

test("same_as lookup skips a retired link and still follows a retained normalized link", async () => {
  const { env } = await refreshed();
  assert.equal((await lookupAuthorRegistry(env, { sameAs: [oldLink] })).hit, false);
  const match = await lookupAuthorRegistry(env, { sameAs: [oldLink, newLink + "/"] });
  assert.equal(match.record.author_id, first);
  assert.equal(match.matchedBy, "same_as");
});

for (const phase of ["pre-write", "post-write"]) {
  test(phase + " stale pointer cannot transfer works or alias the legitimate owner", async () => {
    const { env, key } = await refreshed();
    const bucket = env.CONTENT_BUCKET;
    if (phase === "post-write") revealOwnerAfterWrite(bucket, key);
    await saveAuthorRegistryRecord(env, record(second, oldLink));
    for (const id of [first, second]) {
      const saved = bucket.data.get(authorRegistryByIdKey(id));
      assert.equal(saved.author_id, id);
      assert.deepEqual(saved.articles.map((a) => a.url), record(id, oldLink).articles.map((a) => a.url));
    }
    if (phase === "pre-write") assert.equal(bucket.data.get(key).author_id, second);
  });

  test(phase + " same_as merge compares the final catalog with the original owner's works", async () => {
    for (const corrected of [false, true]) {
      const bucket = memory();
      const env = { CONTENT_BUCKET: bucket };
      const owner = record(first, newLink);
      const incoming = record(second, newLink);
      const shared = { ...owner.articles[0], url: "https://legacy.example/essays/unique-post-3", title: "An essay about software number 3" };
      const latest = corrected ? { ...shared, content_kind: "newsletter", kind_authoritative: true } : shared;
      const expected = [...owner.articles, ...incoming.articles, latest];
      const direct = await saveAuthorRegistryRecord({ CONTENT_BUCKET: memory() }, {
        ...owner, articles: expected, article_count: 3,
      });
      await saveAuthorRegistryRecord(env, {
        ...owner, articles: [shared, ...owner.articles], article_count: 2, works_reconcile_revision: 7,
      });
      if (phase === "post-write") {
        const key = [...bucket.data.keys()].find(k => k.startsWith("authors/by-same-as/"));
        revealOwnerAfterWrite(bucket, key);
      }
      await saveAuthorRegistryRecord(env, {
        ...incoming, articles: [latest, ...incoming.articles], article_count: 2, works_reconcile_revision: 2,
      });
      assert.equal(bucket.data.get(authorRegistryByIdKey(second)).alias_of, first);
      const saved = bucket.data.get(authorRegistryByIdKey(first));
      const works = articles => articles.map(a => [a.url, a.content_kind]).sort();
      assert.deepEqual(works(saved.articles), works(expected));
      assert.ok(direct.works_snapshot_hash);
      assert.equal(saved.works_snapshot_hash, direct.works_snapshot_hash);
      assert.equal(saved.works_reconcile_revision, corrected ? 8 : 7);
    }
  });
}

test("legacy pointer still merges when the live owner retains the normalized identity", async () => {
  const env = { CONTENT_BUCKET: memory() };
  await saveAuthorRegistryRecord(env, record(first, oldLink));
  const data = env.CONTENT_BUCKET.data;
  const key = [...data.keys()].find((k) => k.startsWith("authors/by-same-as/"));
  data.set(key, { author_id: first });
  await saveAuthorRegistryRecord(env, record(second, oldLink + "/"));
  assert.equal(data.get(authorRegistryByIdKey(second)).alias_of, first);
  assert.equal(data.get(authorRegistryByIdKey(first)).articles.length, 2);
});

test("legacy aliases are validated against the live owner's retained links", async () => {
  const { env, key } = await refreshed();
  const data = env.CONTENT_BUCKET.data;
  const alias = "cccccccc-1111-2222-3333-000000000000";
  data.set(key, { author_id: alias });
  data.set(authorRegistryByIdKey(alias), { alias_of: first });
  assert.equal((await lookupAuthorRegistry(env, { sameAs: [oldLink] })).hit, false);
  data.set(authorRegistryByIdKey(first), record(first, oldLink));
  assert.equal((await lookupAuthorRegistry(env, { sameAs: [oldLink] })).record.author_id, first);
  await saveAuthorRegistryRecord(env, record(second, oldLink));
  assert.equal(data.get(authorRegistryByIdKey(second)).alias_of, first);
});
