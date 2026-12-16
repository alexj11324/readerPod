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

test("duplicate labels follow actual anchors only; unsafe or credentialed targets remain text", async (t) => {
  const second = "https://publisher.example/second";
  const entry = await fetchAtom(t, `<p><a href="${href}">same</a> / <a href="${second}">same</a> /
      <a href="mailto:editor@destination.example">mail</a> <a href="https://x:y@destination.example">account</a> <a href="/unknown-base">relative</a></p>`);
  assert.equal(entry.summary_text, "same / same / mail account relative");
  assert.deepEqual(entry.summary_rich_spans, [
    { kind: "link", start: 0, end: 4, href },
    { kind: "link", start: 7, end: 11, href: second },
  ]);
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
