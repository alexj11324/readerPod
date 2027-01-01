import assert from "node:assert/strict";
import { test } from "node:test";
import {
  handleAuthorRegistrySyncQueueMessage,
  MAX_PERSISTED_AUTHOR_ARTICLES,
  replayDjangoAuthorSync,
  scheduleDjangoAuthorSync,
} from "../author-registry.ts";
import { fetchIncrementalArchivePage } from "../authors.ts";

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

function syncFixture({ accept = false } = {}) {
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
      if (accept) return Response.json({ article_count: record.article_count });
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

test("completed replays flag a partial bibliography at the storage limit or with unconsumed pages", async () => {
  const read = "https://periodical.example/archive?page=2";
  const next = "https://periodical.example/archive?page=3";
  for (const [count, queued, remaining, incomplete] of [
    [1, [read], [], false],
    [1, [read, next], [next], true],
    [MAX_PERSISTED_AUTHOR_ARTICLES - 1, [], [], false],
    [MAX_PERSISTED_AUTHOR_ARTICLES, [], [], true],
  ]) {
    const { env, record, posts } = syncFixture({ accept: true });
    record.enrichment_status = "completed";
    record.bibliography_exhausted = true;
    record.fetched_page_urls = [read];
    record.next_archive_urls = queued;
    record.article_count = count;
    record.articles = Array.from({ length: count }, (_, i) => ({
      title: "Notes on the coastline, part " + i, url: "https://periodical.example/essays/coast-" + i,
    }));
    assert.equal(await replayDjangoAuthorSync(env, record.author_id), "synced");
    assert.equal(posts[0].articles.length, count);
    assert.deepEqual(posts[0].next_archive_urls, remaining);
    assert.equal(posts[0].bibliography_incomplete, incomplete, JSON.stringify({ count, queued }));
  }
});

test("mixed archive replays send the original first author and every explicit coauthor", async t => {
  const page = "https://periodical.example/by/a-writer/feed?page=2";
  let items;
  t.mock.method(globalThis, "fetch", async () => Response.json({
    version: "https://jsonfeed.org/version/1.1", title: "Periodical", authors: [{ name: "A Writer" }], items,
  }));
  const item = (id, names) => ({
    id, title: "A survey of the northern coast " + id, url: "https://periodical.example/essays/" + id,
    authors: names.map(name => ({ name })),
  });
  for (const [rank, position] of [[0, 0], [1, 2], [10, 1], [12, 0]]) {
    const { env, record, posts } = syncFixture({ accept: true });
    const credits = Array.from({ length: 12 }, (_, i) => "Contributor " + i);
    credits.splice(rank, 0, record.display_name);
    const joint = item("joint", credits);
    const unsigned = item("unsigned", []);
    items = [item("guest", ["Guest Writer"]), unsigned];
    items.splice(position, 0, joint);
    const result = await fetchIncrementalArchivePage(page, {
      authorName: record.display_name, authorId: record.author_id, domain: record.domain, isPersonalSite: false,
    });
    record.articles = result.articles;
    record.article_count = result.articles.length;
    assert.equal(await replayDjangoAuthorSync(env, record.author_id), "synced");
    const sent = posts[0].articles;
    assert.deepEqual(sent.map(row => row.url).sort(), [joint.url, unsigned.url]);
    const credited = sent.find(row => row.url === joint.url);
    assert.equal(credited.author_name, credits[0]);
    assert.deepEqual(credited.byline_authors, credits);
    assert.equal(credited.evidence_url, page);
    const uncredited = sent.find(row => row.url === unsigned.url);
    assert.equal(uncredited.evidence_url, page);
    assert.equal(uncredited.author_name, undefined);
    assert.equal(uncredited.byline_authors, undefined);
  }
});

test("replay sanitizes control chars, lone surrogates, and schema length bounds before posting", async () => {
  const { env, record, posts } = syncFixture({ accept: true });
  record.display_name = "Ada\uD800\x1cLovelace";
  record.source_feeds = [
    {
      sourceUrl: "https://periodical.example/feed/" + "x".repeat(2100),
      feedUrl: "https://periodical.example/rss/" + "y".repeat(2100),
      rsshubRoute: "/substack/user/" + "z".repeat(600),
      rsshubRouteSourceUrl: "https://rsshub.example/" + "w".repeat(2100),
    },
    { sourceUrl: "   " },
  ];
  record.articles = [
    {
      title: "  \x1c\x1d  ",
      url: "https://periodical.example/empty-title",
    },
    {
      title: "Bounded\uD800\x1fEssay " + "t".repeat(600),
      url: "https://periodical.example/essays/" + "u".repeat(2100),
      evidence_url: "https://periodical.example/ev/" + "e".repeat(2100),
      reading_time_minutes: 999,
      summary: "Line1\nLine2\x00Clean",
    },
  ];
  record.article_count = 2;

  assert.equal(await replayDjangoAuthorSync(env, record.author_id), "synced");
  assert.equal(posts.length, 1);
  const sent = posts[0];
  assert.equal(sent.display_name, "Ada Lovelace");
  assert.equal(sent.source_feeds.length, 1);
  assert.equal(sent.source_feeds[0].source_url.length, 2000);
  assert.equal(sent.source_feeds[0].feed_url.length, 2000);
  assert.equal(sent.source_feeds[0].rsshub_route.length, 512);
  assert.equal(sent.source_feeds[0].rsshub_route_source_url.length, 2000);
  assert.equal(sent.articles.length, 1);
  assert.equal(sent.article_count, 1);
  assert.equal(sent.articles[0].title.length, 500);
  assert.ok(!sent.articles[0].title.includes("\x1f"));
  assert.equal(sent.articles[0].url.length, 2000);
  assert.equal(sent.articles[0].evidence_url.length, 2000);
  assert.equal(sent.articles[0].reading_time_minutes, 240);
  assert.equal(sent.articles[0].summary, "Line1\nLine2 Clean");
});

test("author_registry_sync queue handler drops permanent failures cleanly and retries transient errors", async (t) => {
  const authorId = "abcc84c3-2938-403e-8e2f-3a305c28c736";
  const warnMock = t.mock.method(console, "warn", () => {});

  const makeMsg = (body, attempts = 1) => {
    const calls = { acked: 0, retried: [] };
    return {
      calls,
      msg: {
        body,
        attempts,
        ack: () => { calls.acked += 1; },
        retry: (opts) => { calls.retried.push(opts); },
      },
    };
  };

  // Invalid authorId is dropped immediately without calling replay
  const badId = makeMsg({ kind: "author_registry_sync", authorId: "not-a-uuid" }, 1);
  assert.equal(await handleAuthorRegistrySyncQueueMessage({}, badId.msg, async () => { throw new Error("should_not_run"); }), "dropped");
  assert.equal(badId.calls.acked, 1);
  assert.equal(badId.calls.retried.length, 0);

  // Permanent snapshot/payload errors drop immediately
  for (const code of ["invalid_author_sync", "author_snapshot_unavailable"]) {
    const m = makeMsg({ kind: "author_registry_sync", authorId }, 1);
    assert.equal(await handleAuthorRegistrySyncQueueMessage({}, m.msg, async () => { throw new Error(code); }), "dropped");
    assert.equal(m.calls.acked, 1);
    assert.equal(m.calls.retried.length, 0);
  }

  // 400 / 422 retry once across deploy skew, then drop on attempt >= 2
  for (const code of ["author_sync_http_400", "author_sync_http_422"]) {
    const first = makeMsg({ kind: "author_registry_sync", authorId }, 1);
    assert.equal(await handleAuthorRegistrySyncQueueMessage({}, first.msg, async () => { throw new Error(code); }), "retried");
    assert.equal(first.calls.retried.length, 1);
    assert.equal(first.calls.acked, 0);

    const second = makeMsg({ kind: "author_registry_sync", authorId }, 2);
    assert.equal(await handleAuthorRegistrySyncQueueMessage({}, second.msg, async () => { throw new Error(code); }), "dropped");
    assert.equal(second.calls.acked, 1);
    assert.equal(second.calls.retried.length, 0);
  }

  // 500 stays retryable even on later attempts
  const transient = makeMsg({ kind: "author_registry_sync", authorId }, 5);
  assert.equal(await handleAuthorRegistrySyncQueueMessage({}, transient.msg, async () => { throw new Error("author_sync_http_500"); }), "retried");
  assert.equal(transient.calls.acked, 0);
  assert.deepEqual(transient.calls.retried, [{ delaySeconds: 300 }]);

  // Sanitized logs never expose authorId or upstream secrets
  for (const call of warnMock.mock.calls) {
    assert.ok(!call.arguments.join(" ").includes(authorId));
  }
});
