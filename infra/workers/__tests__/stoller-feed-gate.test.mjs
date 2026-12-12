// Regression (Matt Stoller shape): latest feed authored by a coauthor must not abort the
// whole source — exact-author filtering still gates row admission, but archive probing
// proceeds and admits only exact target rows.
import assert from "node:assert/strict";
import { describe, it, mock } from "node:test";
import { harvestVerifiedNotableWorkSite } from "../authors.ts";

const HOST = "thebignewsletter.example";
const HOME = `https://${HOST}/`;

const homepageHtml = `<html><head>
<link rel="alternate" type="application/rss+xml" href="${HOME}feed" />
</head><body><a href="${HOME}archive">Archive</a></body></html>`;

const feedXml = `<?xml version="1.0"?><rss version="2.0"><channel>
<title>BIG</title><link>${HOME}</link>
<item><title>Coauthor piece</title><link>${HOME}p/coauthor-piece</link><dc:creator xmlns:dc="http://purl.org/dc/elements/1.1/">Lee Hepner</dc:creator></item>
<item><title>Another coauthor piece</title><link>${HOME}p/coauthor-two</link><dc:creator xmlns:dc="http://purl.org/dc/elements/1.1/">Lee Hepner</dc:creator></item>
</channel></rss>`;

const archiveHtml = `<html><body>
<article class="card"><a href="${HOME}p/monopoly-matters"><h3>Monopoly matters</h3></a><p class="byline">By Matt Stoller</p><p>Standfirst text that is long enough for a real archive card body here.</p></article>
<article class="card"><a href="${HOME}p/coauthor-three"><h3>Guest post</h3></a><p class="byline">By Lee Hepner</p><p>Standfirst text that is long enough for a real archive card body here.</p></article>
</body></html>`;

describe("shallow-feed exact-author false negative must not abort source (Stoller)", () => {
  it("archive probing proceeds; only exact target rows admitted", async () => {
    const original = globalThis.fetch;
    globalThis.fetch = mock.fn(async (input) => {
      const url = String(input);
      const htmlResponse = (body) => new Response(body, { status: 200, headers: { "content-type": "text/html" } });
      if (url === HOME || url === HOME.replace(/\/$/, "")) return htmlResponse(homepageHtml);
      if (url.endsWith("/feed") || url.includes("feed.xml") || url.includes("rss")) {
        return new Response(feedXml, { status: 200, headers: { "content-type": "application/rss+xml" } });
      }
      if (url.includes("/archive")) return htmlResponse(archiveHtml);
      return new Response("nf", { status: 404 });
    });
    try {
      const result = await harvestVerifiedNotableWorkSite(
        { authorName: "Matt Stoller", siteUrl: HOME, currentDomain: "substack.com" },
        undefined
      );
      assert.ok(result, "source must NOT be aborted when shallow feed is coauthor-only");
      const urls = (result?.articles || []).map((a) => a.url);
      assert.ok(urls.some((u) => u.includes("monopoly-matters")), `target archive row admitted, got ${JSON.stringify(urls)}`);
      assert.ok(!urls.some((u) => u.includes("coauthor")), `coauthor rows never admitted, got ${JSON.stringify(urls)}`);
    } finally {
      globalThis.fetch = original;
    }
  });
});
