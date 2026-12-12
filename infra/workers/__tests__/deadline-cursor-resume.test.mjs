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

describe("wordpress/ghost ledger exact continuation", () => {
  it("wordpress ledger page resumes exact page without page-1 restart and discovers only next page", async () => {
    const original = globalThis.fetch;
    const calls = [];
    globalThis.fetch = mock.fn(async (input) => {
      const url = String(input);
      calls.push(url);
      const parsed = new URL(url);
      if (parsed.pathname === "/wp-json/wp/v2/posts") {
        const page = parsed.searchParams.get("page");
        assert.equal(page, "3", `must request exact ledger page, got ${url}`);
        return new Response(JSON.stringify([
          {
            id: 33,
            date_gmt: "2026-01-01T00:00:00",
            link: "https://wp.example/post-33",
            title: { rendered: "WP post 33" },
            excerpt: { rendered: "summary" },
            author: 7,
          },
        ]), {
          status: 200,
          headers: { "content-type": "application/json", "x-wp-totalpages": "4" },
        });
      }
      if (parsed.pathname === "/wp-json/wp/v2/users") {
        return new Response(JSON.stringify([{ id: 7, name: "Writer Name", slug: "writer" }]), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response("nf", { status: 404 });
    });
    try {
      const ledgerUrl = "https://wp.example/wp-json/wp/v2/posts?per_page=100&page=3&_fields=id%2Cdate_gmt%2Clink%2Ctitle%2Cexcerpt%2Cauthor";
      const r = await fetchIncrementalArchivePage(ledgerUrl, {
        authorId: "a", authorName: "Writer Name", domain: "wp.example", isPersonalSite: true,
      });
      assert.equal(r.method, "wordpress_api");
      assert.equal(r.articles.length, 1);
      assert.equal(r.articles[0].url, "https://wp.example/post-33");
      assert.equal(r.discoveredNextUrls.length, 1);
      assert.ok(r.discoveredNextUrls[0].includes("page=4"), `next page exactly one ahead: ${r.discoveredNextUrls[0]}`);
      const postCalls = calls.filter((u) => u.includes("/wp-json/wp/v2/posts"));
      assert.equal(postCalls.length, 1, `exactly one archive fetch, got ${JSON.stringify(postCalls)}`);
      assert.ok(postCalls[0].includes("page=3"));
    } finally {
      globalThis.fetch = original;
    }
  });

  it("ghost ledger page resumes exact page without page-1 restart and discovers only next page", async () => {
    const original = globalThis.fetch;
    const calls = [];
    globalThis.fetch = mock.fn(async (input) => {
      const url = String(input);
      calls.push(url);
      const parsed = new URL(url);
      if (parsed.pathname === "/ghost/api/content/posts/") {
        const page = parsed.searchParams.get("page");
        assert.equal(page, "2", `must request exact ledger page, got ${url}`);
        return new Response(JSON.stringify({
          posts: [
            {
              url: "https://ghost.example/post-2",
              slug: "post-2",
              title: "Ghost post 2",
              published_at: "2026-01-01T00:00:00.000Z",
              custom_excerpt: "summary",
              authors: [{ name: "Writer Name" }],
            },
          ],
          meta: { pagination: { page: 2, pages: 3, limit: 100, total: 201 } },
        }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return new Response("nf", { status: 404 });
    });
    try {
      const key = "0123456789abcdef01234567";
      const ledgerUrl = `https://ghost.example/ghost/api/content/posts/?key=${key}&include=authors&limit=100&page=2&fields=title%2Curl%2Cslug%2Cpublished_at%2Ccustom_excerpt%2Cfeature_image`;
      const r = await fetchIncrementalArchivePage(ledgerUrl, {
        authorId: "a", authorName: "Writer Name", domain: "ghost.example", isPersonalSite: true,
      });
      assert.equal(r.method, "ghost_api");
      assert.equal(r.articles.length, 1);
      assert.equal(r.articles[0].url, "https://ghost.example/post-2");
      assert.equal(r.discoveredNextUrls.length, 1);
      assert.ok(r.discoveredNextUrls[0].includes("page=3"), `next page exactly one ahead: ${r.discoveredNextUrls[0]}`);
      assert.equal(calls.length, 1, `exactly one archive fetch, got ${JSON.stringify(calls)}`);
      assert.ok(calls[0].includes("page=2"));
    } finally {
      globalThis.fetch = original;
    }
  });
});
