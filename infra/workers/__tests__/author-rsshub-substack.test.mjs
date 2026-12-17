import assert from "node:assert/strict";
import { it } from "node:test";
import { fetchAndParseFeedWithPagination } from "../author-rsshub.ts";

const native = "https://writer.substack.com/feed";
const custom = "https://journal.example/feed";
const next = "https://journal.example/page/2";

function rss(metadata, page) {
  return `<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel>
    <title>Journal</title>${metadata}
    <item><title>Notes on the history of cities, part ${page}</title>
    <link>https://journal.example/p/history-of-cities-${page}</link></item>
  </channel></rss>`;
}

for (const [name, source, redirect, metadata, paginate] of [
  ["native feed without a next link", native, null, "", false],
  ["native feed with an explicit next link", native, null, `<atom:link rel="next" href="${next}"/>`, false],
  ["custom domain redirected to Substack", custom, native, "", false],
  ["Substack redirected to a custom domain", native, custom, "", false],
  ["custom domain with channel generator", custom, null, "<generator><![CDATA[Substack]]></generator>", false],
  ["unrelated domain mentioning Substack", "https://writer.substack.com.example/feed", null,
    "<description><![CDATA[<generator>Substack</generator>]]></description><generator>NotSubstack</generator>", true],
  ["ordinary feed with explicit next link", custom, null, `<atom:link rel="next" href="${next}"/>`, true],
]) {
  it(name, async (t) => {
    const requests = [];
    t.mock.method(globalThis, "fetch", async (url) => {
      requests.push(String(url));
      if (redirect && requests.length === 1) return Response.redirect(redirect);
      return new Response(rss(metadata, requests.length), { headers: { "Content-Type": "application/rss+xml" } });
    });
    const parsed = await fetchAndParseFeedWithPagination(source, { maxPages: 2 });
    const expected = redirect ? [source, redirect] : [source];
    if (paginate) expected.push(metadata.includes("atom:link") ? next : source + "?paged=2");
    assert.deepEqual(requests, expected);
    assert.equal(parsed?.articles.length, paginate ? 2 : 1);
    assert.equal(parsed?.feedUrl, redirect || source);
    if (!paginate) assert.equal(parsed.nextPageUrl, null);
  });
}

it("uses Atom generator text on a custom domain without exposing it in public feed parsing", async (t) => {
  const xml = `<feed xmlns="http://www.w3.org/2005/Atom">
    <title>Journal</title><generator uri="https://substack.com">Substack</generator>
    <link rel="next" href="${next}"/>
    <entry><title>Notes on the history of cities</title><link href="https://journal.example/p/history"/></entry>
  </feed>`;
  const { parseCanonicalFeed } = await import("../feed-parser.ts");
  assert.equal(Object.hasOwn(parseCanonicalFeed(xml, custom), "generator"), false);
  const mock = t.mock.method(globalThis, "fetch", async () => new Response(xml));
  const parsed = await fetchAndParseFeedWithPagination(custom, { maxPages: 2 });
  assert.equal(parsed?.isSubstackFeed, true);
  assert.equal(parsed.articles.length, 1);
  assert.equal(mock.mock.callCount(), 1);
});
