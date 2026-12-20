import assert from "node:assert/strict";
import { test } from "node:test";
import { replayDjangoAuthorSync, scheduleDjangoAuthorSync } from "../author-registry.ts";

test("sync failures queue only the id and retry uses the latest complete record", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = { author_id:id, domain:"example.com", display_name:"A Writer", normalized_name:"a writer",
    articles:[], article_count:0, same_as:[], is_personal_site:false, schema_version:2,
    updated_at:new Date().toISOString(), enrichment_status:"partial" };
  const posts=[], jobs=[], receipts=[];
  const env = {
    CONTENT_BUCKET: { get: async () => ({json:async()=>record}), put:async k=>receipts.push(k) },
    IMPORT_QUEUE: { send: async j=>jobs.push(j) },
    DJANGO_BACKEND: { async __fetch(req) {
      posts.push(await req.json());
      return new Response("{}", {status:posts.length === 1 ? 500 : 200});
    } },
  };
  let task;
  scheduleDjangoAuthorSync(env,record,{ctx:{waitUntil(t){task=t;}}});
  await task;
  assert.deepEqual(jobs,[{kind:"author_registry_sync",authorId:id}]);
  record.article_count=1;
  await assert.rejects(replayDjangoAuthorSync(env,id), /snapshot_unavailable/);
  record.articles.push({title:"Why the oceans are getting warmer",url:"https://example.com/oceans"});
  await replayDjangoAuthorSync(env,id);
  assert.equal(posts.length,2);
  assert.equal(posts[1].articles.length,1);
  assert.equal(receipts.length,1);
});

function syncFixture() {
  const record = {
    author_id: "abcc84c3-2938-403e-8e2f-3a305c28c736",
    schema_version: 2, display_name: "A Writer", normalized_name: "a writer",
    domain: "periodical.example", is_personal_site: false,
    profile_url: "https://periodical.example/", feed_url: "https://periodical.example/feed",
    same_as: [], articles: [], article_count: 0, enrichment_status: "partial",
    updated_at: "2026-12-13T04:15:00.000Z", cached_at: "2026-12-13T04:15:00.000Z",
  };
  const receipts = new Map();
  const jobs = [];
  const posts = [];
  const env = {
    CONTENT_BUCKET: {
      get: async key => {
        if (key.startsWith("authors/by-id/")) return { json: async () => record };
        const data = receipts.get(key);
        return data ? { json: async () => data } : null;
      },
      put: async (key, text, options) => {
        if (options?.onlyIf?.etagDoesNotMatch === "*" && receipts.has(key)) return null;
        receipts.set(key, JSON.parse(text));
        return {};
      },
    },
    IMPORT_QUEUE: { send: async job => jobs.push(job) },
    DJANGO_BACKEND: { async __fetch(req) {
      posts.push(await req.json());
      return Response.json({code:"author_identity_unverified", message:"untrusted upstream detail"}, {status:409});
    } },
  };
  async function deliver() {
    let task;
    scheduleDjangoAuthorSync(env, record, {ctx:{waitUntil(t){task=t;}}});
    await task;
  }
  return {env, record, receipts, jobs, posts, deliver};
}

test("ownership refusal is durable, distinct from success and scoped to one snapshot", async () => {
  const {env, record, receipts, jobs, posts, deliver} = syncFixture();
  await deliver();
  assert.deepEqual(jobs, []);
  assert.equal(receipts.size, 1);
  const [[key, marker]] = receipts;
  assert.match(key, /^authors\/sync-quarantine\/v1\/[a-f0-9-]+\/[a-f0-9]{64}\.json$/);
  assert.equal(marker.status, "quarantined");
  assert.equal(marker.reason, "author_identity_unverified");
  assert.equal(marker.submitted, 0);
  assert.equal(marker.generation, record.updated_at);
  assert.doesNotMatch(JSON.stringify(marker), /untrusted upstream detail|Writer|periodical\.example/);
  assert.equal(await replayDjangoAuthorSync(env, record.author_id), "quarantined");
  assert.equal(posts.length, 1);
  assert.equal(receipts.size, 1);
  // A changed snapshot at the same UUID must reach Django.
  record.profile_url = "https://periodical.example/author/a-writer";
  record.articles = [{title:"A long essay on ocean science", url:"https://periodical.example/essay",
    author_name: "A Writer", byline_authors: ["A Writer"]}];
  record.article_count = 1;
  env.DJANGO_BACKEND.__fetch = async req => {
    posts.push(await req.json());
    return Response.json({article_count:1});
  };
  assert.equal(await replayDjangoAuthorSync(env, record.author_id), "synced");
  assert.equal(posts.length, 2);
  assert.deepEqual(posts[1].articles[0].byline_authors, ["A Writer"]);
  assert.equal(posts[1].articles[0].author_name, "A Writer");
  assert.equal(receipts.get("authors/sync-receipts/" + record.author_id + ".json").submitted, 1);
  assert.equal(receipts.size, 2);
});

test("a later generation with identical metadata receives a fresh ownership check", async () => {
  const {env, record, receipts, posts, deliver} = syncFixture();
  await deliver();
  record.updated_at = "2026-12-13T05:15:00.000Z";
  assert.equal(await replayDjangoAuthorSync(env, record.author_id), "quarantined");
  assert.equal(await replayDjangoAuthorSync(env, record.author_id), "quarantined");
  assert.equal(posts.length, 2);
  assert.equal(receipts.size, 2);
});

test("unrecorded refusals and all other HTTP failures remain retryable", async () => {
  for (const [status, error] of [
    [400, "author_identity_unverified"], [401, "unauthorized"], [409, "other_conflict"],
    [409, null], [422, "schema_failure"], [429, "limited"], [500, "author_identity_unverified"],
  ]) {
    const {env, record, receipts, jobs, deliver} = syncFixture();
    env.DJANGO_BACKEND.__fetch = async () => new Response(
      error ? JSON.stringify({code:error}) : "unavailable", {status}
    );
    await deliver();
    assert.deepEqual(jobs, [{kind:"author_registry_sync", authorId:record.author_id}]);
    await assert.rejects(replayDjangoAuthorSync(env, record.author_id), new RegExp("author_sync_http_" + status));
    assert.equal(receipts.size, 0);
  }
  for (const write of [async () => {throw new Error("write_failed");}, async () => null]) {
    const {env, record, receipts, jobs, deliver} = syncFixture();
    env.CONTENT_BUCKET.put = write;
    await deliver();
    assert.deepEqual(jobs, [{kind:"author_registry_sync", authorId:record.author_id}]);
    await assert.rejects(replayDjangoAuthorSync(env, record.author_id), /write_failed|author_refusal_unrecorded/);
    assert.equal(receipts.size, 0);
  }
});

test("Replays mark every unfinished bibliography as non-destructive", async () => {
  for (const status of ["partial", "completed", "pending"]) {
    for (const exhausted of [true, false]) {
      const {record, posts, deliver} = syncFixture();
      record.enrichment_status = status;
      record.bibliography_exhausted = exhausted;
      await deliver();
      assert.equal(posts[0].bibliography_incomplete, status !== "completed" || !exhausted);
    }
  }
});
