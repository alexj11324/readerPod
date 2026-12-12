// Regression: deadline interruption with a live cursor must ledger exactly one unconsumed
// continuation token; consumption resumes at that cursor — never restarts at page 1.
import assert from "node:assert/strict";
import { describe, it, mock } from "node:test";
import { discoverSubstackArchiveApiArticles, fetchIncrementalArchivePage } from "../authors.ts";

const post = (n) => ({
  id: n, title: `P${n}`, slug: `p-${n}`, post_date: "2026-01-01T00:00:00.000Z", type: "newsletter",
  canonical_url: `https://pub.example/p/p-${n}`,
  publishedBylines: [{ id: 7, handle: "writer", name: "Writer Name", is_primary: true }],
});

function installMock(pages) {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = mock.fn(async (input) => {
    const url = String(input);
    calls.push(url);
    if (!url.includes("/api/v1/archive")) return new Response("nf", { status: 404 });
    const cursor = new URL(url).searchParams.get("cursor") || "";
    const page = pages[cursor];
    if (!page) return new Response(JSON.stringify({ posts: [], nextCursor: null }), { status: 200, headers: { 'content-type': 'application/json' } });
    return new Response(JSON.stringify(page), { status: 200, headers: { 'content-type': 'application/json' } });
  });
  return { calls, restore: () => { globalThis.fetch = original; } };
}

describe("substack deadline cursor ledgering + exact resume", () => {
  it("deadline_exceeded with live cursor yields exactly one continuation token", async () => {
    const pages = {
      "": { posts: [post(1), post(2)], nextCursor: "c2" },
      c2: { posts: [post(3)], nextCursor: "c3" },
      c3: { posts: [], nextCursor: null },
    };
    const { restore } = installMock(pages);
    try {
      // Past deadline: the loop must break before consuming c2 and ledger exactly it.
      const r = await discoverSubstackArchiveApiArticles(
        "https://pub.example", "pub.example", "Pub",
        { authorName: "Writer Name", deadlineMs: Date.now() - 1 },
        "<html>substackcdn.com</html>"
      );
      assert.equal(r.walkTelemetry?.stop_reason, "deadline_exceeded");
      assert.equal(r.incompleteArchiveUrls.length, 1, `exactly one continuation, got ${r.incompleteArchiveUrls.length}`);
      assert.ok(r.incompleteArchiveUrls[0].includes(`cursor=${encodeURIComponent("c2")}`), `unconsumed cursor ledgered: ${r.incompleteArchiveUrls[0]}`);
    } finally {
      restore();
    }
  });

  it("continuation consumption resumes at cursor without refetching page 1", async () => {
    const pages = {
      "": { posts: [post(1)], nextCursor: "c2" },  // page-1 shape — must never be requested
      c2: { posts: [post(3), post(4)], nextCursor: null },
    };
    const { calls, restore } = installMock(pages);
    try {
      const ledgerUrl = `https://pub.example/api/v1/archive?sort=new&limit=20&cursor=${encodeURIComponent("c2")}`;
      const r = await fetchIncrementalArchivePage(ledgerUrl, {
        authorId: "a", authorName: "Writer Name", domain: "pub.example", isPersonalSite: true,
      });
      assert.equal(r.method, "substack_archive_api");
      const archiveCalls = calls.filter((u) => u.includes("/api/v1/archive"));
      assert.ok(archiveCalls.every((u) => u.includes("cursor=c2") || u.includes(`cursor=${encodeURIComponent("c2")}`)), `no restart at page 1: ${JSON.stringify(archiveCalls)}`);
      assert.equal(r.articles.length, 2, "resumed rows present");
    } finally {
      restore();
    }
  });
});
