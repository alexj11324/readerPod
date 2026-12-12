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
