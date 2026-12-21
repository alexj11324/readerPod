import assert from "node:assert/strict";
import { it } from "node:test";
import { enrichAuthorAndPersist, handleAuthorArticlesPage } from "../authors.ts";
import { lookupAuthorRegistry } from "../author-registry.ts";

const writer = "Example Writer";
const guest = "Guest Other";

function registry() {
  const store = new Map();
  return {
    CONTENT_BUCKET: {
      async put(key, value) { store.set(key, value); },
      async get(key) {
        const value = store.get(key);
        return value ? { async json() { return JSON.parse(value); }, async text() { return value; } } : null;
      },
    },
  };
}

function feed(origin, rows) {
  const items = rows.map(([slug, name]) => `<item>
    <title>Independent analysis of ${slug}</title>
    <link>${origin}/p/${slug}</link>
    <guid>${origin}/p/${slug}</guid>
    <pubDate>Thu, 16 Jan 2025 12:00:00 GMT</pubDate>
    ${name ? `<dc:creator><![CDATA[${name}]]></dc:creator>` : ""}
  </item>`).join("");
  return new Response(`<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <channel><title>${writer}</title><link>${origin}/</link>${items}</channel>
  </rss>`, { headers: { "Content-Type": "application/rss+xml" } });
}

function stubPublication(t, origin, shared, rows) {
  const requests = [];
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input);
    requests.push(url);
    if (url.origin === origin) {
      if (url.pathname === "/") return new Response(`<html><head>
        <title>${writer}</title>
        <meta property="og:site_name" content="${writer}">
        <script src="https://substackcdn.com/main.js"></script>
        ${shared ? '<script type="application/ld+json">[{"@type":"Person","name":"Example Writer"},{"@type":"Person","name":"Guest Other"}]</script>' : ""}
        <link rel="alternate" type="application/rss+xml" href="${origin}/feed">
      </head></html>`, { headers: { "Content-Type": "text/html" } });
      if (url.pathname === "/feed") return feed(origin, rows);
    }
    return new Response(null, { status: 404 });
  });
  return requests;
}

function assertRssOnly(requests, origin) {
  assert.ok(requests.some((url) => url.href === origin + "/feed"));
  assert.deepEqual(requests.filter((url) => url.pathname === "/api/v1/archive"), []);
}

it("requires exact item creators on a shared custom Substack even when the channel names the writer", async (t) => {
  const origin = "https://www.shared.example";
  const requests = stubPublication(t, origin, true, [
    ["target-essay", writer], ["guest-essay", guest], ["unsigned", null], ["near-match", "Example Writer Jr"],
  ]);
  const env = registry();
  const job = { domain: "shared.example", authorName: writer, homepageUrl: origin + "/" };
  const result = await enrichAuthorAndPersist(job, env);
  const { record } = await lookupAuthorRegistry(env, { authorId: result.author_id });
  assertRssOnly(requests, origin);
  assert.equal(record.is_personal_site, false);
  assert.equal(record.articles.length, 1);
  const article = record.articles[0];
  assert.ok(article.url.endsWith("/p/target-essay"));
  assert.equal(article.evidence_url, origin + "/feed");
  assert.deepEqual(article.byline_authors, [writer]);
  assert.equal(record.substack_rss_only, true);
  assert.equal(record.bibliography_exhausted, false);
  requests.length = 0;
  await enrichAuthorAndPersist({ ...job, existingAuthorId: result.author_id }, env);
  assert.deepEqual(requests.map((url) => url.href), [origin + "/feed"]);
  assert.ok(!record.next_archive_urls.some((url) => url.includes("/api/v1/archive")));
});

it("merges overlapping RSS windows without losing prior works or replaying the archive", async (t) => {
  const origin = "https://examplewriter.substack.com";
  const rows = [["older-post", writer], ["overlapping-post", writer]];
  const requests = stubPublication(t, origin, false, rows);
  const env = registry();
  const job = { domain: "examplewriter.substack.com", authorName: writer, homepageUrl: origin + "/" };
  const result = await enrichAuthorAndPersist({ ...job, deadlineMs: Date.now() + 60_000 }, env);
  const read = async () => (await lookupAuthorRegistry(env, { authorId: result.author_id })).record;
  assert.equal((await read()).article_count, 2);
  assert.deepEqual(requests.map((url) => url.href), [origin + "/feed"]);
  assertRssOnly(requests, origin);
  rows[0] = ["newer-post", writer];
  requests.length = 0;
  await enrichAuthorAndPersist({ ...job, existingAuthorId: result.author_id }, env);
  assertRssOnly(requests, origin);
  const record = await read();
  const queued = [];
  env.IMPORT_QUEUE = { async send(message) { queued.push(message); } };
  const request = new Request("https://api.readerpod.app/v1/authors/" + result.author_id + "/articles?cursor=3");
  requests.length = 0;
  const response = await handleAuthorArticlesPage(request, result.author_id, undefined, env, {
    pageFetcher: async () => assert.fail("RSS-only bottom scroll must not trigger an archive walk"),
  });
  assert.equal(response.status, 200);
  assert.equal((await response.json()).next_cursor, null);
  assert.deepEqual(queued, []);
  assert.deepEqual(requests, []);
  assert.deepEqual(record.articles.map((a) => new URL(a.url).pathname).sort(), [
    "/p/newer-post", "/p/older-post", "/p/overlapping-post",
  ]);
  assert.ok(!record.next_archive_urls.some((url) => url.includes("/api/v1/archive")));
});

it("imports a corroborated secondary Substack feed during the first enrichment", async (t) => {
  const env = registry();
  const origin = "https://writer.substack.com";
  const requests = [];
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input);
    requests.push(url);
    if (url.pathname.endsWith("app.bsky.actor.getProfile")) {
      return Response.json({ handle: "examplewriter.bsky.social", displayName: writer });
    }
    if (url.pathname.endsWith("app.bsky.feed.getAuthorFeed")) {
      return Response.json({ feed: [{ post: { record: { text: origin + "/p/linked-essay" } } }] });
    }
    if (url.href === origin + "/feed") {
      return feed(origin, [["linked-essay", writer], ["unrelated-essay", guest]]);
    }
    return new Response(null, { status: 404 });
  });
  const result = await enrichAuthorAndPersist({ domain: "examplewriter.org", authorName: writer }, env);
  const { record } = await lookupAuthorRegistry(env, { authorId: result.author_id });
  assertRssOnly(requests, origin);
  assert.ok(record.source_feeds.some((source) => source.feedUrl === origin + "/feed"));
  assert.deepEqual(record.articles.map((a) => a.url), [origin + "/p/linked-essay"]);
});

for (const [status, count] of [[429, 1], [503, 4], [404, 7]]) {
  it("keeps prior RSS works on a feed outage without falling back to archive discovery: " + status, async (t) => {
    const env = registry();
    const origin = "https://outage-" + status + ".substack.com";
    t.mock.timers.enable({ apis: ["Date"], now: Date.UTC(2026, 11, 21) });
    const requests = [];
    const saved = Array.from({ length: count }, (_, i) => ["previous-essay-" + i, writer]);
    let rows = saved;
    t.mock.method(globalThis, "fetch", async (input) => {
      const url = new URL(input);
      requests.push(url.href);
      if (rows && url.href === origin + "/feed") return feed(origin, rows);
      return new Response(null, { status, headers: { "Retry-After": "60" } });
    });
    const job = { domain: new URL(origin).hostname, authorName: writer };
    const first = await enrichAuthorAndPersist(job, env);
    const read = async () => (await lookupAuthorRegistry(env, { authorId: first.author_id })).record;
    const savedAt = (await read()).cached_at;
    const recovered = [["new-essay", writer], saved.at(-1)];
    for (const window of [null, recovered, recovered.toReversed()]) {
      t.mock.timers.tick(60 * 60_000);
      rows = window;
      requests.length = 0;
      await enrichAuthorAndPersist({ ...job, existingAuthorId: first.author_id }, env);
      const record = await read();
      if (!rows) assert.equal(record.cached_at, savedAt);
      assert.deepEqual(requests, [origin + "/feed"]);
      const expected = rows ? [...saved, recovered[0]] : saved;
      assert.deepEqual(record.articles.map(a => a.url).sort(), expected.map(([slug]) => origin + "/p/" + slug).sort());
      assert.equal(record.article_count, expected.length);
      assert.equal(record.bibliography_exhausted, false);
      assert.deepEqual(record.next_archive_urls, []);
    }
  });
}

it("keeps Subscriber Writing while rejecting a Subscribe prompt in a signed RSS entry", async t => {
  const origin = "https://freddiedeboer.substack.com";
  const essays = ["Subscriber Writing, ~September 2026", "Subscribers and their stories",
    "Subscribed for a Decade", "SUBSCRIBER Letters"];
  const prompts = ["Subscribe now", "Subscribe", "SUBSCRIBE TODAY", "Subscribe to the newsletter"];
  const rows = essays.flatMap((title, i) => [
    ["subscriber-writing-september-" + (2026 - i), title],
    ["newsletter-prompt-" + i, prompts[i]],
  ]);
  t.mock.method(globalThis, "fetch", async () => new Response(
    '<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Example</title>' +
    rows.map(([slug, title]) => '<item><title>' + title + '</title><link>' + origin + '/p/' + slug +
      '</link><pubDate>Fri, 02 Oct 2026 12:01:10 GMT</pubDate><dc:creator>Example Writer</dc:creator></item>').join("") +
    '</channel></rss>', { headers: { "Content-Type": "application/rss+xml" } }
  ));
  const result = await enrichAuthorAndPersist({ domain: new URL(origin).hostname, authorName: writer }, registry());
  assert.deepEqual(result.articles.map(a => a.title).sort(), [...essays].sort());
});

for (const [handle, placement] of [["WriTer", "text"], ["field-notes", "embed"], ["report7", "facet"]]) {
  for (const signed of [true, false]) {
    it("resolves an apex share to the writer feed and checks item credits for " + [handle, placement, signed].join("/"), async t => {
      const origin = "https://" + handle.toLowerCase() + ".substack.com";
      const link = "https://substack.com/@" + handle + "/p/linked-essay/?utm_source=share";
      const post = { record: { text: "My latest essay" } };
      if (placement === "text") post.record.text += " " + link;
      if (placement === "embed") post.embed = { external: { uri: link } };
      if (placement === "facet") post.record.facets = [{ features: [{ uri: link }] }];
      const requests = [];
      t.mock.method(globalThis, "fetch", async input => {
        const url = new URL(input);
        requests.push(url);
        if (url.pathname.endsWith("app.bsky.actor.getProfile")) {
          return Response.json({ handle: "examplewriter.bsky.social", displayName: writer });
        }
        if (url.pathname.endsWith("app.bsky.feed.getAuthorFeed")) return Response.json({ feed: [{ post }] });
        if (url.href === origin + "/feed") return feed(origin, [
          ["guest-essay", guest], ["linked-essay", signed ? writer : writer + "son"],
        ]);
        return new Response(null, { status: 404 });
      });
      const env = registry();
      const result = await enrichAuthorAndPersist({ domain: "examplewriter.example", authorName: writer }, env);
      const { record } = await lookupAuthorRegistry(env, { authorId: result.author_id });
      assertRssOnly(requests, origin);
      assert.ok(!requests.some(url => url.hostname === "substack.com"));
      assert.deepEqual(record.cross_platform_evidence.map(e => [e.publisher_domain, e.corroborated]),
        [[new URL(origin).hostname, signed]]);
      assert.deepEqual(record.source_feeds.map(f => f.feedUrl), signed ? [origin + "/feed"] : []);
      assert.deepEqual(record.articles.map(a => a.url), signed ? [origin + "/p/linked-essay"] : []);
    });
  }
}
