import assert from "node:assert/strict";
import test from "node:test";
import { handleFeedFetch } from "../feed-fetch.ts";

const feed = "https://publisher.example/feed.atom";
const article = "https://publisher.example/posts/original";
const href = "https://destination.example/2002/11/11/the-law-of-abstractions/?ref=atom";
const label = "destination.example/2002/11/11/the-law-of-…";
const escaped = (value) => value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");

async function fetchAtom(t, summary, { type = "html", content = null } = {}) {
  const xml = `<?xml version="1.0"?>
  <feed xmlns="http://www.w3.org/2005/Atom">
    <title>Independent synthetic feed</title><id>${feed}</id>
    <updated>2026-12-15T12:00:00Z</updated>
    <entry>
      <id>${article}</id><title>Synthetic preview</title><link rel="alternate" href="${article}" />
      <updated>2026-12-15T12:00:00Z</updated>
      <summary type="${type}">${escaped(summary)}</summary>
      ${content ? `<content type="html">${escaped(content)}</content>` : ""}
    </entry>
  </feed>`;
  t.mock.method(globalThis, "fetch", (request) => {
    assert.equal(request instanceof Request ? request.url : String(request), feed);
    return Promise.resolve(new Response(xml, { headers: { "Content-Type": "application/atom+xml" } }));
  });
  const response = await handleFeedFetch(new Request("https://worker.example/v1/feeds/fetch", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ url: feed }),
  }));
  assert.equal(response.status, 200);
  const payload = await response.json();
  assert.equal(payload.entries.length, 1);
  return payload.entries[0];
}

test("typed Atom HTML retains an exact UTF-16 link on the summary-only preview", async (t) => {
  const before = "🙂 Read ";
  const after = " for context.";
  const entry = await fetchAtom(t, `<p>${before}<a href="${href}"><em>${label}</em></a>${after}</p>`);
  assert.equal(entry.canonical_url, article);
  assert.equal(entry.summary_text, before + label + after);
  assert.deepEqual(entry.summary_rich_spans, [{ kind: "link", start: before.length, end: before.length + label.length, href }]);
  assert.equal(entry.summary_text.slice(entry.summary_rich_spans[0].start, entry.summary_rich_spans[0].end), label);
  assert.equal(entry.has_full_content, false);
  assert.equal(entry.body_completeness, "summary_only");
  assert.equal(entry.content_html, null);
  assert.equal("summary_html" in entry, false);
});

test("duplicate labels and relative paths follow actual anchors; unsafe, fragment, SSRF, or credentialed targets remain text", async (t) => {
  const second = "https://publisher.example/second";
  const entry = await fetchAtom(
    t,
    `<p><a href="${href}">same</a> / <a href="${second}">same</a> / ` +
      `<a href="mailto:editor@destination.example">mail</a> ` +
      `<a href="javascript:alert(1)">xss</a> ` +
      `<a href="https://x:y@destination.example">account</a> ` +
      `<a href="http://127.0.0.1/internal">ssrf</a> ` +
      `<a href="#footnote-1">anchor</a> ` +
      `<a href="/2026/follow-up">relative</a></p>`
  );
  assert.equal(entry.summary_text, "same / same / mail xss account ssrf anchor relative");
  assert.deepEqual(entry.summary_rich_spans, [
    { kind: "link", start: 0, end: 4, href },
    { kind: "link", start: 7, end: 11, href: second },
    { kind: "link", start: 43, end: 51, href: "https://publisher.example/2026/follow-up" },
  ]);
});

test("Atom XHTML summaries retain clickable links without truncating past 16 links", async (t) => {
  const linksHtml = Array.from({ length: 20 }, (_, i) => `<a href="https://destination.example/item-${i}">Item ${i}</a>`).join(", ");
  const xml = `<?xml version="1.0"?>
  <feed xmlns="http://www.w3.org/2005/Atom">
    <title>XHTML feed</title><id>${feed}</id>
    <updated>2026-12-15T12:00:00Z</updated>
    <entry>
      <id>${article}</id><title>XHTML preview</title><link rel="alternate" href="${article}" />
      <updated>2026-12-15T12:00:00Z</updated>
      <summary type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p><a href="https://destination.example/empty">   </a>${linksHtml}</p></div></summary>
    </entry>
  </feed>`;
  t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(new Response(xml, { headers: { "Content-Type": "application/atom+xml" } }))
  );
  const response = await handleFeedFetch(new Request("https://worker.example/v1/feeds/fetch", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ url: feed }),
  }));
  assert.equal(response.status, 200);
  const entry = (await response.json()).entries[0];
  assert.equal(entry.summary_rich_spans.length, 20);
  assert.equal(entry.summary_rich_spans[19].href, "https://destination.example/item-19");
  assert.equal(
    entry.summary_text.slice(entry.summary_rich_spans[19].start, entry.summary_rich_spans[19].end),
    "Item 19"
  );
});

test("RSS 2.0 summary-only HTML descriptions retain exact UTF-16 clickable links", async (t) => {
  const rssFeed = "https://publisher.example/rss.xml";
  const rssXml = `<?xml version="1.0" encoding="UTF-8"?>
  <rss version="2.0"><channel>
    <title>Synthetic RSS</title><link>https://publisher.example/</link>
    <item>
      <title>RSS Link Post</title>
      <link>${article}</link>
      <description><![CDATA[<p>🚀 Read <a href="${href}">the paper</a> and <a href="/notes/1">local note</a> (<a href="javascript:void(0)">ignored</a>).</p>]]></description>
    </item>
  </channel></rss>`;
  t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(new Response(rssXml, { headers: { "Content-Type": "application/rss+xml" } }))
  );
  const response = await handleFeedFetch(new Request("https://worker.example/v1/feeds/fetch", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ url: rssFeed }),
  }));
  assert.equal(response.status, 200);
  const entry = (await response.json()).entries[0];
  assert.equal(entry.body_completeness, "summary_only");
  assert.equal(entry.summary_text, "🚀 Read the paper and local note (ignored).");
  assert.deepEqual(entry.summary_rich_spans, [
    { kind: "link", start: 8, end: 17, href },
    { kind: "link", start: 22, end: 32, href: "https://publisher.example/notes/1" },
  ]);
  for (const span of entry.summary_rich_spans) {
    assert.ok(entry.summary_text.slice(span.start, span.end).length > 0);
  }
});

test("plain typed summary with an ellipsized label never invents a destination", async (t) => {
  const entry = await fetchAtom(t, `See ${label}.`, { type: "text" });
  assert.equal(entry.summary_text, `See ${label}.`);
  assert.equal("summary_rich_spans" in entry, false);
  assert.equal(entry.body_completeness, "summary_only");
});

test("verified content track and original article URL are not replaced by the summary", async (t) => {
  const content = `<p>${"This separately supplied body is original. ".repeat(60)}</p>`;
  const entry = await fetchAtom(t, `<p><a href="${href}">${label}</a></p>`, { content });
  assert.equal(entry.canonical_url, article);
  assert.equal(entry.content_html, content);
  assert.equal("summary_rich_spans" in entry, false);
});
