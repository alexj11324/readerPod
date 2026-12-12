// Regression: custom-domain Substack publications must not be silently skipped when the
// homepage fetch lacks the substackcdn marker — a live 200 JSON archive endpoint is itself
// structural proof. Probe fallback fires; hard negatives stay closed.
import assert from "node:assert/strict";
import { describe, it, mock } from "node:test";
import { discoverSubstackArchiveApiArticles } from "../authors.ts";

const substackPost = (n) => ({
  id: n,
  title: `Post ${n}`,
  slug: `post-${n}`,
  post_date: "2026-01-01T00:00:00.000Z",
  type: "newsletter",
  canonical_url: `https://examplepub.com/p/post-${n}`,
  publishedBylines: [{ id: 42, handle: "writer", name: "Target Writer", is_primary: true }],
});

describe("substack custom-domain detection probe fallback", () => {
  it("probes the archive endpoint when homepage lacks substackcdn markers", async () => {
    const posts = [substackPost(1), substackPost(2)];
    const calls = [];
    const original = globalThis.fetch;
    globalThis.fetch = mock.fn(async (url) => {
      calls.push(String(url));
      if (String(url).includes("/api/v1/archive")) {
        return new Response(JSON.stringify({ posts }), { status: 200, headers: { "content-type": "application/json" } });
      }
      return new Response("not found", { status: 404 });
    });
    try {
      const r = await discoverSubstackArchiveApiArticles(
        "https://examplepub.com", "examplepub.com", "Example", { authorName: "Target Writer" },
        "<html><head></head><body>no markers here</body></html>"
      );
      assert.ok(r.articles.length >= 2, `probe-detected walk must yield rows, got ${r.articles.length}`);
      assert.equal(r.articles[0].substack_user_id, "42");
      assert.ok(calls.some((u) => u.includes("/api/v1/archive")), "endpoint probed");
    } finally {
      globalThis.fetch = original;
    }
  });

  it("fails closed when the endpoint probe is not substack-shaped", async () => {
    const original = globalThis.fetch;
    globalThis.fetch = mock.fn(async () => new Response("<html>wordpress</html>", { status: 200, headers: { "content-type": "text/html" } }));
    try {
      const r = await discoverSubstackArchiveApiArticles(
        "https://plainblog.com", "plainblog.com", "Plain", { authorName: "Target Writer" }, null
      );
      assert.equal(r.articles.length, 0, "non-substack host yields nothing");
    } finally {
      globalThis.fetch = original;
    }
  });
});
