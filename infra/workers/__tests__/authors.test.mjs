import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { handleAuthorResolve, isArticleStrictlyForXAuthor, isXHost } from "../authors.ts";

describe("X Author Resolution & Shared-Hosting Isolation", () => {
  it("isArticleStrictlyForXAuthor rejects foreign X authors (Thariq, OpenAI Developers) for dominik kundel", () => {
    assert.equal(isXHost("x.com"), true);
    assert.equal(isXHost("twitter.com"), true);
    assert.equal(isXHost("dkundel.com"), false);

    // Foreign X users MUST be rejected
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/trq212/status/1900000000000000001",
        "Making Playgrounds using Claude Code",
        "Thariq",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      false
    );

    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/OpenAIDevs/status/1900000000000000002",
        "November for OpenAI developers",
        "OpenAI Developers",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      false
    );

    // Dominik Kundel's own X post and personal blog post MUST be accepted
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/dkundel/status/1900000000000000003",
        "Building Developer Experience at OpenAI",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      true
    );

    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://dkundel.com/blog/codex-app-server",
        "The Codex App Server",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      true
    );
  });

  it("handleAuthorResolve resolves X author via fxtwitter + personal site + strictly scoped Exa search", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;

        if (url === "https://api.fxtwitter.com/dkundel") {
          return Response.json({
            code: 200,
            message: "OK",
            user: {
              screen_name: "dkundel",
              name: "Dominik Kundel",
              description: "Developer Experience & SDKs at OpenAI",
              avatar_url: "https://pbs.twimg.com/profile_images/12345/dkundel_normal.jpg",
              website: { url: "https://dkundel.com", display_url: "dkundel.com" },
            },
          });
        }

        if (url === "https://dkundel.com/" || url === "https://dkundel.com") {
          return new Response(
            `<!doctype html><html><head>
              <title>Dominik Kundel</title>
              <link rel="alternate" type="application/rss+xml" href="https://dkundel.com/rss.xml" />
            </head><body>
              <a href="/blog/agent-sdks">Designing Agent SDKs</a>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        if (url === "https://api.exa.ai/search") {
          return Response.json({
            results: [
              {
                title: "Making Playgrounds using Claude Code",
                url: "https://x.com/trq212/status/1900000000000000001",
                author: "Thariq",
              },
              {
                title: "November for OpenAI developers",
                url: "https://x.com/OpenAIDevs/status/1900000000000000002",
                author: "OpenAI Developers",
              },
              {
                title: "Codex SDK Deep Dive",
                url: "https://x.com/dkundel/status/1900000000000000009",
                author: "Dominik Kundel",
                publishedDate: "2026-11-15T12:00:00.000Z",
              },
            ],
          });
        }

        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=dominik%20kundel&handle=dkundel&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { EXA_API_KEY: "test-key" });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.display_name, "Dominik Kundel");
      assert.equal(data.domain, "dkundel.com");
      assert.equal(data.bio, "Developer Experience & SDKs at OpenAI");
      assert.equal(data.avatar_url, "https://pbs.twimg.com/profile_images/12345/dkundel_400x400.jpg");
      assert.equal(data.feed_url, "https://dkundel.com/rss.xml");

      const urls = data.articles.map((a) => a.url);
      assert.ok(urls.includes("https://x.com/dkundel/status/1900000000000000009"));
      assert.ok(!urls.includes("https://x.com/trq212/status/1900000000000000001"));
      assert.ok(!urls.includes("https://x.com/OpenAIDevs/status/1900000000000000002"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
