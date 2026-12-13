import assert from "node:assert/strict";
import { test } from "node:test";
import { PUBLICATION_INDEXES, readPublicationLinks } from "../publication-index.ts";
import { CURATED_DISCOVER_SOURCES, mergeDiscoverSourceDirectories, refreshDiscoverCatalog } from "../discover.ts";

const reuters = PUBLICATION_INDEXES.find(s => s.domain === "reuters.com");
const caixin = PUBLICATION_INDEXES.find(s => s.domain === "caixinglobal.com");
const title = "How international trade changed the global economy";
const now = new Date().toISOString();
function card(uri, handle = "reuters.com", createdAt = now) {
  return { post: { author: { handle }, record: { createdAt }, embed: { external: { uri, title } } } };
}

test("index sources keep fixed routing when mirrored by PostgreSQL and respect withdrawal", () => {
  assert.equal(PUBLICATION_INDEXES.length, 11);
  for (const source of PUBLICATION_INDEXES) {
    assert.ok(CURATED_DISCOVER_SOURCES.includes(source));
    const [merged] = mergeDiscoverSourceDirectories([source], [{
      feed_url: source.feedUrl, domain: "incorrect.example", adapter: "rss", is_withdrawn: true,
    }]);
    assert.equal(merged.adapter, "publication_index");
    assert.equal(merged.domain, source.domain);
    assert.equal(merged.isActive, false);
  }
});

test("one allowlisted HEAD resolves a real publisher URL without requesting the article or fabricating metadata", async t => {
  const calls = [], jobs = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    calls.push([url, init.method, init.redirect]);
    if (url === reuters.feedUrl) return Response.json({ feed: [
      card("https://reut.rs/ignore", "outsider.example"),
      card("https://reut.rs/old", "reuters.com", "2001-01-01"),
      card("https://reut.rs:8080/invalid"), card("https://reuters.com.example/a/invalid-page"),
      card("https://reut.rs/wrong"), card("https://reut.rs/correct"),
      card("https://www.reuters.com/world/article-example?taid=2"),
    ] });
    return new Response(null, { status: 301, headers: { location: url.endsWith("wrong")
      ? "https://bit.ly/another" : "https://www.reuters.com/world/article-example?link_source=ta_bluesky_link&taid=1" } });
  });
  const result = await refreshDiscoverCatalog({
    IMPORT_QUEUE: { async send(msg) { jobs.push(msg.kind); } },
    FIRECRAWL_API_KEY: "unused", PUBLISHER_BRAND_FIRECRAWL_ENABLED: "true",
  }, undefined, [reuters], { enrichCovers: true });
  assert.deepEqual(calls, [[reuters.feedUrl, undefined, "error"],
    ["https://reut.rs/wrong", "HEAD", "manual"], ["https://reut.rs/correct", "HEAD", "manual"]]);
  assert.equal(result.items.length, 1);
  const [item] = result.items;
  assert.equal(item.canonical_url, "https://www.reuters.com/world/article-example");
  assert.equal(item.author_name, "");
  assert.equal(item.published_at, null);
  assert.ok(item.curation_at);
  assert.equal(item.rights_state, "metadata_only");
  assert.equal(item.summary, "");
  assert.deepEqual(jobs, []);
});

test("Bing wrapper is parsed as data and only recent HTTPS publisher links survive", async t => {
  const urls = ["https://www.caixinglobal.com/2026/market-brief.html", "https://other.example/2026/another-article",
    "http://caixinglobal.com/news/old-address", "https://caixinglobal.com@evil.example/2026/foreign"];
  t.mock.method(globalThis, "fetch", async url => {
    assert.equal(url, caixin.feedUrl);
    return new Response("<rss><channel>" + urls.map(target => `<item><title>${title}</title>
      <pubDate>${new Date(now).toUTCString()}</pubDate>
      <link>http://www.bing.com/news/apiclick.aspx?url=${encodeURIComponent(target)}</link></item>`).join("") + "</channel></rss>");
  });
  const result = await readPublicationLinks(caixin, now, 10, "test");
  assert.deepEqual(result.links.map(link => link.url), [urls[0]]);
});

test("index fallback filters off-domain HN results and rejects arbitrary feed input", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async url => {
    calls.push(url);
    if (!url.startsWith("https://hn.algolia.com/")) return new Response("", { status: 503 });
    return Response.json({ hits: ["www.reuters.com", "reuters.com.fake"].map(host => ({
      title, url: "https://" + host + "/economy/article-example", created_at: now,
    })) });
  });
  const result = await readPublicationLinks(reuters, now, 2, "test");
  assert.equal(result.links.length, 1);
  assert.equal(result.provider, "hn.algolia.com");
  await readPublicationLinks({ ...reuters, feedUrl: "https://other.example/rss" }, now, 2, "test");
  assert.equal(calls.length, 3);
});
