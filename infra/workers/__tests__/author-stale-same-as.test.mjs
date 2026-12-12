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
    if (phase === "post-write") {
      bucket.data.delete(key);
      const put = bucket.put;
      bucket.put = async (k, body) => {
        await put(k, body);
        if (k === key) bucket.data.set(k, { author_id: first });
      };
    }
    await saveAuthorRegistryRecord(env, record(second, oldLink));
    for (const id of [first, second]) {
      const saved = bucket.data.get(authorRegistryByIdKey(id));
      assert.equal(saved.author_id, id);
      assert.deepEqual(saved.articles.map((a) => a.url), record(id, oldLink).articles.map((a) => a.url));
    }
    if (phase === "pre-write") assert.equal(bucket.data.get(key).author_id, second);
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
