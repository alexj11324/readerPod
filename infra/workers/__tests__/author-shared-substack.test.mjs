import assert from "node:assert/strict";
import { it } from "node:test";
import { enrichAuthorAndPersist, substackWalkTelemetryByDomain } from "../authors.ts";
import { lookupAuthorRegistry, normalizeArchivePageUrl } from "../author-registry.ts";

it("retains shared publication bylines and resumes their archive despite conflicting feed ownership", async (t) => {
  const store = new Map();
  const env = {
    CONTENT_BUCKET: {
      async put(key, value) { store.set(key, value); },
      async get(key) {
        const value = store.get(key);
        return value ? { async json() { return JSON.parse(value); }, async text() { return value; } } : null;
      },
    },
  };
  const origin = "https://www.shared.example";
  const job = { domain: "shared.example", authorName: "Example Writer", homepageUrl: origin + "/" };
  const guest = { name: "Guest Other" };
  const writer = { name: job.authorName, id: 271, handle: "examplewriter" };
  const post = (slug, publishedBylines) => ({
    title: "Independent analysis of " + slug, post_date: "2025-01-01T00:00:00Z", canonical_url: origin + "/p/" + slug, type: "post", publishedBylines,
  });
  const cursors = [];
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input);
    if (url.origin === origin) {
      if (url.pathname === "/") return new Response(`<html><head>
        <title>Example Writer | Shared Journal</title>
        <meta property="og:site_name" content="Example Writer">
        <script src="https://substackcdn.com/main.js"></script>
        <script type="application/ld+json">[{"@type":"Person","name":"Example Writer"},{"@type":"Person","name":"Guest Other"}]</script>
        <link rel="alternate" type="application/rss+xml" href="${origin}/feed">
      </head></html>`, { headers: { "Content-Type": "text/html" } });
      if (url.pathname === "/feed") return new Response(`<rss><channel><title>Shared Journal</title>
        <item><title>Guest essay</title><link>${origin}/p/guest-essay</link><dc:creator>Guest Other</dc:creator></item>
      </channel></rss>`);
      if (url.pathname === "/api/v1/archive") {
        cursors.push(url.searchParams.get("cursor"));
        if (cursors.length === 1) return Response.json({
          posts: [post("joint-essay", [guest, writer]), post("guest-essay", [guest]), post("unsigned", [])],
          nextCursor: "tail/7",
        });
        if (cursors.length === 2) return Response.json({ posts: [], nextCursor: "invalid" });
        return Response.json({ posts: [post("older-essay", [writer])], nextCursor: null });
      }
    }
    return new Response(null, { status: 404 });
  });
  const first = await enrichAuthorAndPersist(job, env);
  const read = async () => (await lookupAuthorRegistry(env, { authorId: first.author_id })).record;
  const record = await read();
  assert.equal(record.is_personal_site, false);
  assert.deepEqual(cursors, [null, "tail/7"]);
  assert.equal(record.articles.length, 1);
  assert.ok(record.articles[0].url.endsWith("/p/joint-essay"));
  assert.equal(record.articles[0].substack_user_id, "271");
  assert.deepEqual(record.articles[0].byline_authors.sort(), [writer.name, guest.name]);
  assert.equal(substackWalkTelemetryByDomain.get(job.domain)?.articles_returned, 1);
  const checkpoint = normalizeArchivePageUrl(origin + "/api/v1/archive?sort=new&limit=20&cursor=tail%2F7");
  assert.ok(record.next_archive_urls.includes(checkpoint));
  await enrichAuthorAndPersist({ ...job, existingAuthorId: first.author_id }, env);
  assert.deepEqual(cursors, [null, "tail/7", "tail/7"]);
  const resumed = await read();
  assert.equal(resumed.articles.length, 2);
  assert.ok(resumed.articles.some((a) => a.url.endsWith("/p/older-essay")));
  assert.ok(!resumed.next_archive_urls.includes(checkpoint));
  assert.ok(resumed.fetched_page_urls.includes(checkpoint));
});

it("walks a queued Substack tenant before auxiliary probes can exhaust its origin budget", async (t) => {
  const store = new Map();
  const env = { CONTENT_BUCKET: {
    async put(key, value) { store.set(key, value); },
    async get(key) {
      const value = store.get(key);
      return value ? { async json() { return JSON.parse(value); }, async text() { return value; } } : null;
    },
  } };
  const domain = "archivefirst.substack.com";
  const origin = "https://" + domain;
  const job = { domain, authorName: "Alice Writer", homepageUrl: origin + "/", deadlineMs: Date.now() + 60000 };
  const requests = [];
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = new URL(input);
    if (url.origin !== origin) return new Response(null, { status: 404 });
    if (init?.method === "HEAD") return new Response(null);
    requests.push(url.pathname);
    if (url.pathname !== "/api/v1/archive") return new Response(null, { status: 429 });
    return Response.json({ posts: ["Alice Writer", "Other Writer"].map((name, i) => ({
      title: "The economics of publishing " + i, post_date: "2025-01-01T00:00:00Z",
      canonical_url: origin + "/p/essay-" + i, type: "post", publishedBylines: [{ name, id: i + 123 }],
    })), nextCursor: null });
  });
  const result = await enrichAuthorAndPersist(job, env);
  const { record } = await lookupAuthorRegistry(env, { authorId: result.author_id });
  assert.equal(requests[0], "/api/v1/archive");
  assert.equal(requests.filter(path => path === "/api/v1/archive").length, 1);
  assert.deepEqual(record.articles.map(article => article.url), [origin + "/p/essay-0"]);
  assert.equal(record.articles[0].substack_user_id, "123");
  assert.ok(!record.next_archive_urls.some(url => url.includes("/wp-json/")));
});
