import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  buildAuthorSlug,
  buildStandardCmsAuthorFeedCandidates,
  deriveProfileUrlFromAuthorFeedUrl,
  discoverAuthorViaLayer1,
  extractFeedItemCoverImage,
  feedChannelMetadataBelongsToAuthor,
  fetchAndParseFeedWithPagination,
  filterParsedFeedArticlesForTargetByline,
  isFeedAuthoredByTarget,
  parseFeedDocument,
} from "../author-rsshub.ts";
import {
  backfillMissingArticleCovers,
  extractArticlesFromHtml,
  extractAuthorPortraitImgFromHtml,
  extractProfileBioFromHtml,
  handleAuthorResolve,
  isUsableArticleCoverUrl,
  layer1RecoveredWorksForProfile,
} from "../authors.ts";

function buildRssPageXml({ channelTitle, channelImageUrl, channelImageSize, items }) {
  const imageXml = channelImageUrl
    ? `<image>
        <url>${channelImageUrl}</url>
        <title>${channelTitle}</title>
        <link>https://www.science-journal.example/</link>
        ${channelImageSize ? `<width>${channelImageSize}</width><height>${channelImageSize}</height>` : ""}
      </image>`
    : "";
  const itemsXml = items
    .map(
      (item) => `<item>
        <title><![CDATA[${item.title}]]></title>
        <link>${item.url}</link>
        <pubDate>${item.pubDate || "Tue, 08 Dec 2026 10:00:00 GMT"}</pubDate>
        ${(Array.isArray(item.author) ? item.author : [item.author || "Erica Klarreich"])
          .map((author) => `<dc:creator><![CDATA[${author}]]></dc:creator>`)
          .join("\n        ")}
        <description><![CDATA[<p>${item.summary || "Long-form science reporting."}</p>]]></description>
        ${
          item.coverUrl
            ? `<media:content url="${item.coverUrl}" medium="image" width="1200" height="675"><media:description type="plain">Hero artwork</media:description></media:content>`
            : ""
        }
      </item>`
    )
    .join("\n");

  return `<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/">
      <channel>
        <title>${channelTitle}</title>
        <description>Illuminating science and mathematics.</description>
        ${imageXml}
        ${itemsXml}
      </channel>
    </rss>`;
}

function createCatalogBucket(items) {
  const store = new Map();
  store.set("discover/catalog_v1.json", JSON.stringify({ items }));
  return {
    store,
    async get(key) {
      const val = store.get(key);
      if (val === undefined) return null;
      return {
        key,
        async json() {
          return JSON.parse(typeof val === "string" ? val : new TextDecoder().decode(val));
        },
        async text() {
          return typeof val === "string" ? val : new TextDecoder().decode(val);
        },
        async arrayBuffer() {
          if (val instanceof Uint8Array) {
            return val.buffer.slice(val.byteOffset, val.byteOffset + val.byteLength);
          }
          const enc = new TextEncoder().encode(String(val));
          return enc.buffer;
        },
      };
    },
    async put(key, value) {
      store.set(key, value);
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

describe("Author Registry V2 — Native CMS Author RSS Discovery & Pagination", () => {
  it("extracts editorial headlines from complex article cards without concatenating metadata, summaries, or bylines", () => {
    const html = `<!doctype html><html><body><main>
      <a href="/essays/we-need-to-rethink-global-capitalism-to-see-asias-role">
        <div class="card">
          <div><img alt="Medieval painting of traders" src="cover.jpg" /></div>
          <button><span>Save</span></button>
          <p><span>essay</span><span>Global history</span></p>
          <p class="font-serif">The whole of capitalism</p>
          <p>The economic order that made the modern world is as much Asian as European. Only its full history can explain the present</p>
          <p>Sven Beckert</p>
        </div>
      </a>
      <a href="/essays/the-capitalist-transformations-of-the-countryside">
        <div class="card">
          <p><span>essay</span><span>Global history</span></p>
          <p class="font-serif">Ever more land and labour</p>
          <p>Centuries of capitalism saw the global countryside ruthlessly converted into cheap commodities. But at what cost?</p>
          <p>Sven Beckert &amp; Ulbe Bosma</p>
        </div>
      </a>
    </main></body></html>`;

    const articles = extractArticlesFromHtml(
      html,
      "https://aeon.example/users/sven-beckert",
      "aeon.example",
      "aeon.example",
      { isPersonalSite: false }
    );

    assert.deepEqual(
      articles.map((a) => ({ title: a.title, url: a.url })),
      [
        {
          title: "The whole of capitalism",
          url: "https://aeon.example/essays/we-need-to-rethink-global-capitalism-to-see-asias-role",
        },
        {
          title: "Ever more land and labour",
          url: "https://aeon.example/essays/the-capitalist-transformations-of-the-countryside",
        },
      ]
    );
  });

  it("builds accent-safe slugs, CMS feed candidates, and parent profile URLs generically", () => {
    assert.equal(buildAuthorSlug("Erica Klarreich"), "erica-klarreich");
    assert.equal(buildAuthorSlug("José Álvarez"), "jose-alvarez");
    assert.equal(buildAuthorSlug("Sarah O'Connor"), "sarah-oconnor");

    const candidates = buildStandardCmsAuthorFeedCandidates(
      "science-journal.example",
      "Erica Klarreich"
    );
    const candidateSet = new Set(candidates);
    assert.ok(candidateSet.has("https://science-journal.example/authors/erica-klarreich/feed/"));
    assert.ok(candidateSet.has("https://science-journal.example/author/erica-klarreich/feed/"));
    assert.ok(candidateSet.has("https://www.science-journal.example/authors/erica-klarreich/feed/"));
    assert.ok(candidateSet.has("https://science-journal.example/author/erica-klarreich/rss/"));

    assert.equal(
      deriveProfileUrlFromAuthorFeedUrl("https://www.science-journal.example/authors/erica-klarreich/feed/"),
      "https://www.science-journal.example/authors/erica-klarreich/"
    );
    assert.equal(
      deriveProfileUrlFromAuthorFeedUrl("https://www.science-journal.example/profile/jane-doe/rss"),
      "https://www.science-journal.example/profile/jane-doe/"
    );
    assert.equal(
      deriveProfileUrlFromAuthorFeedUrl("https://www.science-journal.example/feed/"),
      null,
      "Root site feed must never derive a fake profile URL"
    );
  });

  it("discovers standard CMS author slug RSS (/authors/erica-klarreich/feed/) + ?paged=2..3 pagination, stops cleanly on 404, fetches profile portrait, and skips Firecrawl completely", async () => {
    const originalFetch = globalThis.fetch;
    const requestedUrls = [];
    let firecrawlCalls = 0;

    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        requestedUrls.push(url);

        if (url.includes("api.firecrawl.dev")) {
          firecrawlCalls += 1;
          throw new Error("Firecrawl MUST be skipped when Layer 1 native RSS + profile HTML already succeed");
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich – Science Journal",
              // WordPress 32x32 site favicon in channel <image> must NOT hijack the author's real portrait!
              channelImageUrl: "https://cdn.science-journal.example/uploads/cropped-site-icon-32x32.png",
              channelImageSize: 32,
              items: Array.from({ length: 6 }, (_, i) => ({
                title: `Mathematics Story ${i + 1}`,
                url: `https://www.science-journal.example/2026/math-story-${i + 1}/`,
                pubDate: `Tue, 0${6 - i} Dec 2026 10:00:00 GMT`,
                coverUrl: `https://cdn.science-journal.example/covers/math-${i + 1}.jpg`,
              })),
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/feed/?paged=2") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich – Science Journal",
              items: Array.from({ length: 6 }, (_, i) => ({
                title: `Mathematics Story ${i + 7}`,
                url: `https://www.science-journal.example/2026/math-story-${i + 7}/`,
                pubDate: `Tue, 0${6 - i} Nov 2026 10:00:00 GMT`,
                coverUrl: `https://cdn.science-journal.example/covers/math-${i + 7}.jpg`,
              })),
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/feed/?paged=3") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich – Science Journal",
              items: Array.from({ length: 6 }, (_, i) => ({
                title: `Mathematics Story ${i + 13}`,
                url: `https://www.science-journal.example/2026/math-story-${i + 13}/`,
                pubDate: `Tue, 0${6 - i} Oct 2026 10:00:00 GMT`,
                coverUrl: `https://cdn.science-journal.example/covers/math-${i + 13}.jpg`,
              })),
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/feed/?paged=4") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich – Science Journal",
              items: Array.from({ length: 6 }, (_, i) => ({
                title: `Mathematics Story ${i + 19}`,
                url: `https://www.science-journal.example/2026/math-story-${i + 19}/`,
                pubDate: `Tue, 0${6 - i} Sep 2026 10:00:00 GMT`,
                coverUrl: `https://cdn.science-journal.example/covers/math-${i + 19}.jpg`,
              })),
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/feed/?paged=5") {
          return new Response("Not Found", { status: 404 });
        }

        if (url === "https://www.science-journal.example/authors/erica-klarreich/") {
          // Profile HTML has NO og:image, only a square name-token portrait <img> + bio paragraph
          return new Response(
            `<!doctype html><html><head>
              <title>Erica Klarreich | Science Journal</title>
              <meta name="description" content="Articles by Erica Klarreich" />
            </head><body>
              <header><img class="site-logo" src="https://cdn.science-journal.example/assets/journal-logo.png" alt="Science Journal Logo" /></header>
              <main>
                <div class="css-hashed-wrapper">
                  <img src="https://cdn.science-journal.example/uploads/2017/05/Klarreich_Erica1-520x520.jpg" alt="" />
                  <p class="css-hashed-bio">Erica Klarreich is a journalist and mathematician who writes about mathematics, computer science, and physics.</p>
                </div>
              </main>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        return new Response("Not Found", { status: 404 });
      };

      const bucket = createCatalogBucket([
        {
          canonical_url: "https://www.science-journal.example/2026/math-story-1/",
          title: "Mathematics Story 1",
          author_name: "Erica Klarreich",
          source_domain: "science-journal.example",
          source_name: "Science Journal",
        },
        {
          canonical_url: "https://www.science-journal.example/2026/other-writer-piece/",
          title: "Other Writer Piece",
          author_name: "Charlie Wood",
          source_domain: "science-journal.example",
          source_name: "Science Journal",
        },
      ]);

      // Cold miss WITHOUT url= parameter!
      const req = new Request(
        "https://api.readerpod.app/v1/authors/resolve?domain=science-journal.example&author=Erica%20Klarreich&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        CONTENT_BUCKET: bucket,
        FIRECRAWL_API_KEY: "fc-must-not-be-called",
      });

      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(firecrawlCalls, 0, "Firecrawl must be skipped when Layer 1 + profile HTML succeed");
      assert.equal(data.enrichment_layer, "native_rss");
      assert.equal(data.enrichment_status, "partial", "strict invariant: paginated-feed exhaustion evidence is not yet tracked in the fetched-url ledger");
      assert.equal(
        data.feed_url,
        "https://www.science-journal.example/authors/erica-klarreich/feed/"
      );
      assert.equal(
        data.avatar_url,
        "https://cdn.science-journal.example/uploads/2017/05/Klarreich_Erica1-520x520.jpg"
      );
      assert.equal(data.avatar_source, "html_avatar_img");
      assert.ok(
        data.bio && data.bio.includes("journalist and mathematician"),
        `Expected real profile bio (not boilerplate), got: ${data.bio}`
      );
      assert.equal(data.articles.length, 20, "Resolve payload should return the first 20-item page");
      assert.equal(data.article_count, 24, "Registry should persist all 4 pages x 6 items = 24 articles");
      assert.equal(
        data.articles.every((a) => Boolean(a.cover_image_url && a.published_at)),
        true,
        "Every paginated RSS article must have cover_image_url and published_at"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("stops RSS pagination immediately on 404 or duplicate page-2 items without issuing page 3+", async () => {
    const originalFetch = globalThis.fetch;
    const requested404 = [];
    const requestedDup = [];

    try {
      // Case A: ?paged=2 returns 404 -> ?paged=3 MUST NOT be fetched
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        requested404.push(url);
        if (url === "https://blog.example/authors/ada-lovelace/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Ada Lovelace",
              items: [
                { title: "Note A", url: "https://blog.example/note-a", author: "Ada Lovelace" },
                { title: "Note B", url: "https://blog.example/note-b", author: "Ada Lovelace" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const res404 = await fetchAndParseFeedWithPagination(
        "https://blog.example/authors/ada-lovelace/feed/"
      );
      assert.equal(res404?.articles.length, 2);
      assert.ok(requested404.includes("https://blog.example/authors/ada-lovelace/feed/?paged=2"));
      assert.equal(
        requested404.some((u) => u.includes("paged=3")),
        false,
        "Must stop immediately on ?paged=2 404"
      );

      // Case B: Server ignores ?paged=2 and returns duplicate page-1 items -> ?paged=3 MUST NOT be fetched
      const page1Xml = buildRssPageXml({
        channelTitle: "Ada Lovelace",
        items: [
          { title: "Note A", url: "https://blog.example/note-a", author: "Ada Lovelace" },
          { title: "Note B", url: "https://blog.example/note-b", author: "Ada Lovelace" },
        ],
      });
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        requestedDup.push(url);
        if (url.startsWith("https://blog.example/authors/ada-lovelace/feed/")) {
          return new Response(page1Xml, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resDup = await fetchAndParseFeedWithPagination(
        "https://blog.example/authors/ada-lovelace/feed/"
      );
      assert.equal(resDup?.articles.length, 2, "Must deduplicate repeated page items");
      assert.equal(
        requestedDup.some((u) => u.includes("paged=3")),
        false,
        "Must stop immediately when ?paged=2 yields zero new articles"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("continues pagination when a feed page contains only filtered non-media notices", async () => {
    const originalFetch = globalThis.fetch;
    const requested = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        requested.push(url);
        if (url === "https://blog.example/authors/ada-lovelace/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Ada Lovelace",
              items: [
                { title: "Book Talk: Event One", url: "https://blog.example/events/book-talk-1", author: "Ada Lovelace" },
                { title: "Book Talk: Event Two", url: "https://blog.example/events/book-talk-2", author: "Ada Lovelace" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://blog.example/authors/ada-lovelace/feed/?paged=2") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Ada Lovelace",
              items: [
                { title: "A Real Essay About Computing", url: "https://blog.example/2026/01/08/real-essay-computing", author: "Ada Lovelace" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const direct = await fetchAndParseFeedWithPagination("https://blog.example/authors/ada-lovelace/feed/");
      assert.equal(direct?.articles.length, 1, "notice-only first page must not terminate pagination");
      assert.equal(direct?.articles[0].title, "A Real Essay About Computing");
      assert.ok(requested.includes("https://blog.example/authors/ada-lovelace/feed/?paged=2"));

      const discovered = await discoverAuthorViaLayer1({
        domain: "blog.example",
        authorName: "Ada Lovelace",
        isPersonalSite: false,
      });
      assert.equal(discovered.layer, "native_rss", "feed ownership validation must not reject a notice-only first page");
      assert.deepEqual(
        discovered.articles.map((a) => a.title),
        ["A Real Essay About Computing"]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses unfiltered byline evidence for wrong-author feeds and drops explicit conflicting rows", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://misconfigured.example/authors/alice-chen/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Site Wide Feed",
              items: [
                { title: "Book Talk: Noise One", url: "https://misconfigured.example/events/noise-1", author: "Bob Smith" },
                { title: "Book Talk: Noise Two", url: "https://misconfigured.example/events/noise-2", author: "Bob Smith" },
                { title: "Bob's Real Essay", url: "https://misconfigured.example/2026/01/08/bob-real-essay", author: "Bob Smith" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://mixed.example/authors/alice-chen/feed/") {
          const bobEssays = Array.from({ length: 30 }, (_, index) => ({
            title: `Bob's Real Essay ${index + 1}`,
            url: `https://mixed.example/2026/01/${String((index % 28) + 1).padStart(2, "0")}/bob-real-essay-${index + 1}`,
            author: "Bob Smith",
          }));
          return new Response(
            buildRssPageXml({
              channelTitle: "Mixed Author Feed",
              items: [
                ...bobEssays,
                { title: "Book Talk: Noise One", url: "https://mixed.example/events/noise-1", author: "Bob Smith" },
                { title: "Alice's Real Essay", url: "https://mixed.example/2026/01/08/alice-real-essay", author: "Alice Chen" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const wrongOnly = await discoverAuthorViaLayer1({
        domain: "misconfigured.example",
        authorName: "Alice Chen",
        isPersonalSite: false,
      });
      assert.equal(wrongOnly.layer, "none", "noise filtering must not erase wrong-author feed evidence");
      assert.equal(wrongOnly.articles.length, 0);

      const mixed = await discoverAuthorViaLayer1({
        domain: "mixed.example",
        authorName: "Alice Chen",
        isPersonalSite: false,
      });
      assert.equal(mixed.layer, "native_rss");
      assert.deepEqual(
        mixed.articles.map((a) => a.title),
        ["Alice's Real Essay"],
        "explicit conflicting bylines must not be appended or consume target work slots"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("filters explicit coauthors even when the primary identity is a personal site", async () => {
    const parsed = parseFeedDocument(
      buildRssPageXml({
        channelTitle: "Shared External Feed",
        items: [
          { title: "Bob's external essay", url: "https://shared.example/p/bob-essay", author: "Bob Smith" },
          { title: "Alice's external essay", url: "https://shared.example/p/alice-essay", author: "Alice Chen" },
        ],
      }),
      "https://shared.example/feed",
      "application/rss+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: true }
    );
    assert.deepEqual(
      parsed?.articles.map((article) => article.url),
      ["https://shared.example/p/alice-essay"],
      "a personal-site identity must not turn a shared external feed into unfiltered bibliography ownership"
    );
  });

  it("validates feed ownership by target-bearing entries, not raw collaborator mention counts", async () => {
    const rss = buildRssPageXml({
      channelTitle: "Collaborative Essays",
      items: [1, 2, 3].map((index) => ({
        title: `Collaborative Essay ${index}`,
        url: `https://mixed.example/essays/collaborative-${index}`,
        author: ["Alice Chen", "Bob Smith", "Carol Jones"],
      })),
    });
    const parsed = parseFeedDocument(
      rss,
      "https://mixed.example/authors/alice-chen/feed/",
      "application/rss+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(parsed?.articles.length, 3);
    assert.equal(
      isFeedAuthoredByTarget(parsed, "Alice Chen"),
      true,
      "target appearing on every coauthored entry must not lose to collaborator mention count"
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://mixed.example/authors/alice-chen/feed/") {
          return new Response(rss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1({
        domain: "mixed.example",
        authorName: "Alice Chen",
        isPersonalSite: false,
      });
      assert.equal(discovered.layer, "native_rss");
      assert.equal(discovered.articles.length, 3);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accepts exact minority bylines in a mixed publisher feed without admitting guest rows", () => {
    const rss = buildRssPageXml({
      channelTitle: "Roots-like Publisher",
      items: [
        ...Array.from({ length: 7 }, (_, index) => ({
          title: `Guest essay ${index}`,
          url: `https://publisher.example/guest-${index}`,
          author: index % 2 ? "Guest Writer" : "Other Writer",
        })),
        { title: "Target essay", url: "https://publisher.example/target-essay", author: "Target Author" },
      ],
    });
    const parsed = parseFeedDocument(
      rss,
      "https://publisher.example/feed.xml",
      "application/rss+xml",
      30,
      { authorName: "Target Author", isPersonalSite: false }
    );
    assert.deepEqual(parsed?.articles.map((article) => article.title), ["Target essay"]);
    assert.equal(isFeedAuthoredByTarget(parsed, "Target Author"), true);
  });

  it("does not treat mixed publisher channel metadata as the minority writer's profile metadata", () => {
    const mixedRss = buildRssPageXml({
      channelTitle: "Roots-like Publisher",
      items: [
        { title: "Guest essay", url: "https://publisher.example/guest", author: "Guest Writer" },
        { title: "Target essay", url: "https://publisher.example/target-essay", author: "Target Author" },
      ],
    });
    const mixedParsed = parseFeedDocument(
      mixedRss,
      "https://publisher.example/feed.xml",
      "application/rss+xml",
      30,
      { authorName: "Target Author", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(mixedParsed, "Target Author"), true);
    assert.equal(feedChannelMetadataBelongsToAuthor(mixedParsed, "Target Author"), false);

    const ownedRss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Stories by Target Author - Medium</title>
      <item><title>Owned essay</title><link>https://medium.com/@targetauthor/owned-essay</link><dc:creator>Target Author</dc:creator></item>
    </channel></rss>`;
    const ownedParsed = parseFeedDocument(
      ownedRss,
      "https://medium.com/feed/@targetauthor",
      "application/rss+xml",
      30,
      { authorName: "Target Author", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(ownedParsed, "Target Author"), true);
    assert.equal(feedChannelMetadataBelongsToAuthor(ownedParsed, "Target Author"), true);
  });

  it("does not let exact channel copyright override conflicting signed writers or attribute unsigned rows", () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Owner Newsletter</title><copyright>Target Author</copyright>
      <item><title>Guest signed essay</title><link>https://newsletter.example/p/guest</link><dc:creator>Guest Writer</dc:creator></item>
      <item><title>Unsigned essay</title><link>https://newsletter.example/p/unsigned</link></item>
    </channel></rss>`;
    const parsed = parseFeedDocument(
      rss,
      "https://newsletter.example/feed",
      "application/rss+xml",
      30,
      { authorName: "Target Author", isPersonalSite: true }
    );
    assert.equal(parsed?.articles.length, 0, "unsigned rows in a mixed signed feed must not be attributed to the copyright holder");
    assert.equal(isFeedAuthoredByTarget(parsed, "Target Author"), false);
  });

  it("keeps exact-channel first-name newsletter items through parsed-feed refiltering", () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Newsletter</title><copyright>Gwern Branwen</copyright>
      <item><title>Newsletter issue</title><link>https://newsletter.example/p/issue</link><dc:creator>gwern</dc:creator></item>
    </channel></rss>`;
    const parsed = parseFeedDocument(
      rss,
      "https://newsletter.example/feed",
      "application/rss+xml",
      30,
      { authorName: "Gwern Branwen", isPersonalSite: true }
    );
    assert.equal(parsed?.articles.length, 1);
    assert.equal(
      filterParsedFeedArticlesForTargetByline(parsed, parsed?.articles || [], {
        authorName: "Gwern Branwen",
        isPersonalSite: true,
      }).length,
      1,
      "the second discovery filter must retain the same channel identity context"
    );
  });

  it("does not treat an RSS channel managing editor as per-entry authorship evidence", () => {
    const rss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Mixed Essays</title>
          <managingEditor>editor@mixed.example (Morgan Editor)</managingEditor>
          <item>
            <title>First Essay</title>
            <link>https://mixed.example/alice/first-essay</link>
            <pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate>
          </item>
          <item>
            <title>Second Essay</title>
            <link>https://mixed.example/alice/second-essay</link>
            <pubDate>Tue, 08 Dec 2026 11:00:00 GMT</pubDate>
          </item>
        </channel>
      </rss>`;
    const parsed = parseFeedDocument(
      rss,
      "https://mixed.example/authors/alice-chen/feed/",
      "application/rss+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(parsed?.articles.length, 2);
    assert.equal(parsed?.articles[0].author_name, null, "managingEditor must not be credited as the item writer");
    assert.equal(
      isFeedAuthoredByTarget(parsed, "Alice Chen"),
      false,
      "missing item bylines are not positive ownership proof; otherwise unknown author slugs can serve site-wide feeds"
    );
  });

  it("rejects a site-wide feed served on an unknown author slug when no entry names the target", () => {
    const rss = buildRssPageXml({
      channelTitle: "Reason Magazine",
      items: [
        {
          title: "This 1,300-Page Anticapitalist History Gets a Few Things Wrong",
          url: "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/",
        },
        {
          title: "Peter Pan Tariffs for Companies That Never Grow Up",
          url: "https://reason.com/2026/10/22/peter-pan-tariffs-for-companies-that-never-grow-up/",
        },
      ],
    });
    const parsed = parseFeedDocument(
      rss,
      "https://reason.com/author/sven-beckert/feed/",
      "application/rss+xml",
      30,
      { authorName: "Sven Beckert", isPersonalSite: false }
    );
    assert.equal(
      isFeedAuthoredByTarget(parsed, "Sven Beckert"),
      false,
      "an author-looking URL is not enough when the CMS returns entries with no target-bearing byline evidence"
    );
  });


  it("does not accept a surname-only channel title as custom-profile feed ownership", () => {
    for (const [channelTitle, expected] of [
      ["Beckert", false],
      ["Sven Beckert", true],
    ]) {
      const rss = `<?xml version="1.0"?><rss version="2.0"><channel>
        <title>${channelTitle}</title>
        <item>
          <title>Archive Essay</title>
          <link>https://mixed.example/essays/archive-essay</link>
          <pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate>
        </item>
      </channel></rss>`;
      const parsed = parseFeedDocument(
        rss,
        "https://mixed.example/team/sven-beckert/rss",
        "application/rss+xml",
        30,
        { authorName: "Sven Beckert", isPersonalSite: false }
      );
      assert.equal(
        isFeedAuthoredByTarget(parsed, "Sven Beckert", { profileScopedFeedUrl: true }),
        expected,
        `${channelTitle} must ${expected ? "pass" : "fail"} complete-name channel ownership`
      );
    }
  });

  it("accepts exact non-Latin channel titles for author-scoped feeds", () => {
    for (const authorName of ["Анна Смирнова", "ليلى حسن"]) {
      const rss = `<?xml version="1.0"?><rss version="2.0"><channel>
        <title>${authorName}</title>
        <item>
          <title>Archive Essay</title>
          <link>https://mixed.example/essays/archive-essay</link>
          <pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate>
        </item>
      </channel></rss>`;
      const parsed = parseFeedDocument(
        rss,
        "https://mixed.example/authors/profile/rss",
        "application/rss+xml",
        30,
        { authorName, isPersonalSite: false }
      );
      assert.equal(
        isFeedAuthoredByTarget(parsed, authorName, { profileScopedFeedUrl: true }),
        true,
        `${authorName} must survive Unicode channel-title normalization`
      );
    }
  });

  it("does not treat shared surnames or partial Unicode names as author evidence", () => {
    const wrongBylineRss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Mixed Essays</title>
      <item>
        <title>Wrong Writer Essay</title>
        <link>https://mixed.example/essays/wrong-writer</link>
        <dc:creator>Мария Смирнова</dc:creator>
      </item>
    </channel></rss>`;
    const wrongBylineParsed = parseFeedDocument(
      wrongBylineRss,
      "https://mixed.example/authors/anna-smirnova/rss",
      "application/rss+xml",
      30,
      { authorName: "Анна Смирнова", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(wrongBylineParsed, "Анна Смирнова"), false);

    for (const channelTitle of ["अमित सरकार", "अमित कुमार"]) {
      const rss = `<?xml version="1.0"?><rss version="2.0"><channel>
        <title>${channelTitle}</title>
        <item>
          <title>Archive Essay</title>
          <link>https://mixed.example/essays/archive-essay</link>
        </item>
      </channel></rss>`;
      const parsed = parseFeedDocument(
        rss,
        "https://mixed.example/authors/profile/rss",
        "application/rss+xml",
        30,
        { authorName: "अमित कुमार", isPersonalSite: false }
      );
      assert.equal(
        isFeedAuthoredByTarget(parsed, "अमित कुमार", { profileScopedFeedUrl: true }),
        channelTitle === "अमित कुमार",
        `${channelTitle} must not collide through partial Unicode normalization`
      );
    }
  });

  it("preserves accent-distinct names while matching exact coauthors in combined bylines", () => {
    const accentedRss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Mixed Essays</title>
      <item>
        <title>Wrong Accent Essay</title>
        <link>https://mixed.example/essays/wrong-accent</link>
        <dc:creator>Lê Ân</dc:creator>
      </item>
    </channel></rss>`;
    const accentedParsed = parseFeedDocument(
      accentedRss,
      "https://mixed.example/authors/le-an/rss",
      "application/rss+xml",
      30,
      { authorName: "Lê An", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(accentedParsed, "Lê An"), false);

    const combinedRss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Mixed Essays</title>
      <item>
        <title>Coauthored Essay</title>
        <link>https://mixed.example/essays/coauthored</link>
        <dc:creator>Alice Chen and Bob Smith</dc:creator>
      </item>
    </channel></rss>`;
    const combinedParsed = parseFeedDocument(
      combinedRss,
      "https://mixed.example/authors/alice-chen/rss",
      "application/rss+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(combinedParsed, "Alice Chen"), true);
    assert.equal(isFeedAuthoredByTarget(combinedParsed, "Bob Smith"), true);
    assert.equal(isFeedAuthoredByTarget(combinedParsed, "Alicia Chen"), false);
  });

  it("matches Turkish uppercase dotted I bylines case-insensitively without stripping accents", () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <title>Mixed Essays</title>
      <item>
        <title>Turkish Essay</title>
        <link>https://mixed.example/essays/turkish-essay</link>
        <dc:creator>ELİF ŞAFAK</dc:creator>
      </item>
    </channel></rss>`;
    const parsed = parseFeedDocument(
      rss,
      "https://mixed.example/authors/elif-safak/rss",
      "application/rss+xml",
      30,
      { authorName: "Elif Şafak", isPersonalSite: false }
    );
    assert.equal(isFeedAuthoredByTarget(parsed, "Elif Şafak"), true);
    assert.equal(isFeedAuthoredByTarget(parsed, "Elif Safak"), false);
  });

  it("does not let an empty metadata-only RSSHub route starve a valid native author feed", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>Alice Chen</title><description>Essays by Alice Chen.</description><image><url>https://cdn.example/alice.jpg</url></image></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://editorial.example/author/alice-chen/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item>
                <title>Native Essay</title>
                <link>https://editorial.example/essays/native-essay</link>
                <dc:creator>Alice Chen</dc:creator>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "native_rss");
      assert.equal(discovered.feedUrl, "https://editorial.example/author/alice-chen/feed/");
      assert.deepEqual(discovered.articles.map((article) => article.title), ["Native Essay"]);
      assert.equal(discovered.avatarUrl, "https://cdn.example/alice.jpg");
      assert.equal(discovered.bio, "Essays by Alice Chen.");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("aggregates multiple verified RSSHub platform routes instead of stopping at the first match", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        const itemFeed = (title, link) => `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
          <title>Alice Chen</title>
          <item><title>${title}</title><link>${link}</link><dc:creator>Alice Chen</dc:creator></item>
        </channel></rss>`;
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(itemFeed("X Longform", "https://x.com/alicechen/article/1"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === "https://rsshub.test/medium/user/alicechen") {
          return new Response(itemFeed("Medium Essay", "https://medium.com/@alicechen/medium-essay"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen", "https://medium.com/@alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "rsshub");
      assert.deepEqual(discovered.articles.map((article) => article.title), ["Medium Essay", "X Longform"]);
      assert.deepEqual(
        discovered.articles.map((article) => article.evidence_url),
        ["https://rsshub.test/medium/user/alicechen", "https://rsshub.test/twitter/user/alicechen"]
      );
      assert.equal(discovered.feedUrl, "https://rsshub.test/medium/user/alicechen");
      assert.equal(discovered.rsshubRoute, "/medium/user/alicechen");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses an X timeline only as discovery evidence and never as the canonical author feed", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item><title>X Longform</title><link>https://x.com/alicechen/article/1</link><dc:creator>Alice Chen</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "rsshub");
      assert.deepEqual(discovered.articles.map((article) => article.title), ["X Longform"]);
      assert.equal(discovered.articles[0]?.evidence_url, "https://rsshub.test/twitter/user/alicechen");
      assert.equal(discovered.feedUrl, null);
      assert.equal(discovered.rsshubRoute, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("follows a custom profile alternate feed even when a social RSSHub route already succeeded", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://editorial.example/essays/seed-article";
    const profileUrl = "https://editorial.example/contributors/alice-chen";
    const customFeedUrl = "https://editorial.example/contributors/alice-chen/articles.xml";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item><title>X Longform</title><link>https://x.com/alicechen/status/1900000000000000201</link><dc:creator>Alice Chen</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://api.fxtwitter.com/2/status/1900000000000000201") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000201",
              created_at: "Tue Dec 08 10:00:00 +0000 2026",
              author: { name: "Alice Chen", screen_name: "alicechen" },
              article: {
                id: "1900000000000000299",
                title: "X Longform",
                preview_text: "A verified long-form X article.",
              },
            },
          });
        }
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Article",
              headline: "Seed Article",
              author: {
                "@type": "Person",
                name: "Alice Chen",
                url: profileUrl,
                sameAs: ["https://x.com/alicechen"],
              },
            })}</script></head><body>seed</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === profileUrl) {
          return new Response(
            `<!doctype html><html><head>
              <title>Alice Chen | Editorial</title>
              <link rel="alternate" type="application/rss+xml" href="/contributors/alice-chen/articles.xml">
            </head><body>Alice Chen writes essays.</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === customFeedUrl) {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item>
                <title>Native Custom Essay</title>
                <link>https://editorial.example/essays/native-custom-essay</link>
                <dc:creator>Alice Chen</dc:creator>
                <pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate>
                <description>A documented custom-feed essay.</description>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const bucket = createCatalogBucket([
        {
          canonical_url: articleUrl,
          title: "Seed Article",
          author_name: "Alice Chen",
          source_domain: "editorial.example",
          source_name: "Editorial",
        },
        {
          canonical_url: "https://editorial.example/essays/other-writer",
          title: "Other Writer Story",
          author_name: "Bob Smith",
          source_domain: "editorial.example",
          source_name: "Editorial",
        },
      ]);
      const response = await handleAuthorResolve(
        new Request(
          `https://api.readerpod.app/v1/authors/resolve?domain=editorial.example&author=Alice%20Chen&url=${encodeURIComponent(articleUrl)}&refresh=1`
        ),
        undefined,
        { CONTENT_BUCKET: bucket, RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.feed_url, customFeedUrl);
      assert.ok(
        data.articles.some((article) => article.title === "Native Custom Essay"),
        "publisher-declared custom profile feed works must be included"
      );
      assert.ok(
        data.articles.some((article) => article.title === "X Longform"),
        "publisher native feed must be primary while verified supplemental RSSHub works remain merged"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not credit merged cross-platform RSSHub works as publisher archive recovery", () => {
    assert.equal(
      layer1RecoveredWorksForProfile(
        {
          layer: "native_rss",
          articles: [
            {
              url: "https://x.com/alicechen/article/1",
              evidence_source_url: "https://x.com/alicechen",
            },
          ],
        },
        ["https://editorial.example/author/alice-chen"]
      ),
      false
    );
    assert.equal(
      layer1RecoveredWorksForProfile(
        {
          layer: "native_rss",
          articles: [
            {
              url: "https://editorial.example/articles/native-work",
              evidence_source_url: "https://editorial.example/author/alice-chen",
            },
            {
              url: "https://x.com/alicechen/article/1",
              evidence_source_url: "https://x.com/alicechen",
            },
          ],
        },
        ["https://editorial.example/author/alice-chen"]
      ),
      true,
      "merged RSSHub works sourced from the exact publisher archive count as publisher recovery"
    );
    assert.equal(
      layer1RecoveredWorksForProfile(
        {
          layer: "native_rss",
          articles: [
            { url: "https://editorial.example/articles/native-work" },
            {
              url: "https://x.com/alicechen/article/1",
              evidence_source_url: "https://x.com/alicechen",
            },
          ],
        },
        ["https://editorial.example/author/alice-chen"]
      ),
      true
    );
    assert.equal(
      layer1RecoveredWorksForProfile(
        {
          layer: "rsshub",
          articles: [
            {
              url: "https://www.nytimes.com/essays/work",
              evidence_source_url: "https://www.nytimes.com/by/alice-chen",
            },
          ],
        },
        ["https://www.nytimes.com/by/alice-chen"]
      ),
      true
    );
  });

  it("does not collapse distinct query-addressed works when merging multiple sources", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        const itemFeed = (title, link) => `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
          <title>Alice Chen</title>
          <item><title>${title}</title><link>${link}</link><dc:creator>Alice Chen</dc:creator></item>
        </channel></rss>`;
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(itemFeed("Query Work One", "https://editorial.example/article?pg=1"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === "https://rsshub.test/medium/user/alicechen") {
          return new Response(itemFeed("Query Work Two", "https://editorial.example/article?pg=2"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen", "https://medium.com/@alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.deepEqual(
        discovered.articles.map((article) => article.url),
        ["https://editorial.example/article?pg=2", "https://editorial.example/article?pg=1"]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("aggregates RSSHub Radar matches across every verified author archive identity", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [{ title: "New York Times author", source: ["/by/:byline"], target: "/nytimes/author/:byline" }],
            },
            "theatlantic.com": {
              www: [{ title: "Atlantic author", source: ["/author/:byline/"], target: "/theatlantic/author/:byline" }],
            },
          });
        }
        const itemFeed = (title, link) => `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
          <title>Alice Chen</title>
          <item><title>${title}</title><link>${link}</link><dc:creator>Alice Chen</dc:creator></item>
        </channel></rss>`;
        if (url === "https://rsshub.test/nytimes/author/alice-chen") {
          return new Response(itemFeed("NYT Essay", "https://www.nytimes.com/essays/nyt-essay"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === "https://rsshub.test/theatlantic/author/alice-chen") {
          return new Response(itemFeed("Atlantic Essay", "https://www.theatlantic.com/essays/atlantic-essay"), {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "aeon.co",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: [
            "https://www.nytimes.com/by/alice-chen",
            "https://www.theatlantic.com/author/alice-chen/",
          ],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "rsshub");
      assert.deepEqual(discovered.articles.map((article) => article.title), ["NYT Essay", "Atlantic Essay"]);
      assert.equal(discovered.rsshubRoute, "/nytimes/author/alice-chen");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prefers a valid publisher native feed over a non-empty social RSSHub route", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item><title>Social Essay</title><link>https://x.com/alicechen/article/1</link><dc:creator>Alice Chen</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://editorial.example/author/alice-chen/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Alice Chen</title>
              <item><title>Publisher Essay</title><link>https://editorial.example/essays/publisher-essay</link><dc:creator>Alice Chen</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "native_rss");
      assert.deepEqual(discovered.articles.map((article) => article.title), ["Publisher Essay", "Social Essay"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("treats an empty RSSHub feed without profile metadata as no match", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/alicechen") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>Alice Chen</title></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const discovered = await discoverAuthorViaLayer1(
        {
          domain: "editorial.example",
          authorName: "Alice Chen",
          isPersonalSite: false,
          sameAs: ["https://x.com/alicechen"],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(discovered.layer, "none");
      assert.equal(discovered.avatarUrl, null);
      assert.equal(discovered.bio, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses inherited Atom and JSON Feed default authors as ownership evidence", () => {
    const atom = `<?xml version="1.0" encoding="utf-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom">
        <title>Bob Smith Essays</title>
        <author><name>Bob Smith</name></author>
        <entry><title>Bob Essay One</title><link href="https://mixed.example/bob/essay-one"/><updated>2026-01-01T00:00:00Z</updated></entry>
        <entry><title>Bob Essay Two</title><link href="https://mixed.example/bob/essay-two"/><updated>2026-01-02T00:00:00Z</updated></entry>
      </feed>`;
    const atomParsed = parseFeedDocument(
      atom,
      "https://mixed.example/authors/alice-chen/feed.atom",
      "application/atom+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(atomParsed?.articles.length, 0, "inherited conflicting Atom default authors must be filtered");
    assert.equal(isFeedAuthoredByTarget(atomParsed, "Alice Chen"), false);

    const jsonFeed = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "Bob Smith Essays",
      authors: [{ name: "Bob Smith" }],
      items: [1, 2].map((index) => ({
        id: `https://mixed.example/bob/json-essay-${index}`,
        url: `https://mixed.example/bob/json-essay-${index}`,
        title: `Bob JSON Essay ${index}`,
        date_published: "2026-01-01T00:00:00Z",
      })),
    });
    const jsonParsed = parseFeedDocument(
      jsonFeed,
      "https://mixed.example/authors/alice-chen/feed.json",
      "application/feed+json",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(jsonParsed?.articles.length, 0, "inherited conflicting JSON Feed default authors must be filtered");
    assert.equal(isFeedAuthoredByTarget(jsonParsed, "Alice Chen"), false);

    const overrideJsonFeed = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "Mixed Essays",
      authors: [{ name: "Bob Smith" }],
      items: [{
        id: "https://mixed.example/alice/override-essay",
        url: "https://mixed.example/alice/override-essay",
        title: "Alice Override Essay",
        date_published: "2026-01-01T00:00:00Z",
        authors: [{ name: "Alice Chen" }],
      }],
    });
    const overrideParsed = parseFeedDocument(
      overrideJsonFeed,
      "https://mixed.example/authors/alice-chen/feed.json",
      "application/feed+json",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(overrideParsed?.articles.length, 1, "explicit item authors must override the feed default");
    assert.equal(isFeedAuthoredByTarget(overrideParsed, "Alice Chen"), true);
  });

  it("uses Atom source bylines before enclosing feed defaults for syndicated entries", () => {
    const atom = `<?xml version="1.0" encoding="utf-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom">
        <title>Aggregate Feed</title>
        <author><name>Bob Smith</name></author>
        <entry>
          <title>Syndicated Alice Essay</title>
          <link href="https://aggregate.example/syndicated-alice-essay"/>
          <updated>2026-01-01T00:00:00Z</updated>
          <source>
            <title>Alice Chen Essays</title>
            <author><name>Alice Chen</name></author>
          </source>
        </entry>
      </feed>`;
    const parsed = parseFeedDocument(
      atom,
      "https://aggregate.example/feed.atom",
      "application/atom+xml",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(parsed?.articles.length, 1, "source byline must not be replaced by the enclosing feed default");
    assert.equal(parsed?.articles[0].author_name, "Alice Chen");
    assert.equal(parsed?.articles[0].evidence_url, "https://aggregate.example/feed.atom");
    assert.deepEqual(parsed?.articles[0].byline_authors, ["Alice Chen"]);
  });

  it("does not replace URL-only JSON item authorship with feed default names", () => {
    const jsonFeed = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "Mixed Essays",
      authors: [{ name: "Bob Smith" }],
      items: [{
        id: "https://mixed.example/alice/url-only-author",
        url: "https://mixed.example/alice/url-only-author",
        title: "URL-only Author Essay",
        date_published: "2026-01-01T00:00:00Z",
        authors: [{ url: "https://alice.example/about" }],
      }],
    });
    const parsed = parseFeedDocument(
      jsonFeed,
      "https://mixed.example/feed.json",
      "application/feed+json",
      30,
      { authorName: "Alice Chen", isPersonalSite: false }
    );
    assert.equal(parsed?.articles.length, 1, "unreadable explicit authorship must remain neutral rather than become Bob Smith");
    assert.equal(parsed?.articles[0].author_name, null, "feed default must not be displayed as the item writer");
    assert.equal(parsed?.articles[0].byline_authors, undefined);
  });

  it("preserves Media RSS audio playback links without an enclosure", () => {
    const rss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
        <channel><title>Writer Feed</title>
          <item>
            <title>Book Talk: Capitalism. A Global History</title>
            <link>https://writer.example/events/book-talk-capitalism</link>
            <pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate>
            <media:content url="https://cdn.writer.example/audio/book-talk-capitalism.mp3" medium="audio" type="audio/mpeg" />
          </item>
        </channel>
      </rss>`;
    const parsed = parseFeedDocument(rss, "https://writer.example/feed.xml", "application/rss+xml");
    assert.equal(parsed?.articles.length, 1);
    assert.equal(parsed?.articles[0].content_kind, "podcast");
    assert.equal(parsed?.articles[0].audio_url, "https://cdn.writer.example/audio/book-talk-capitalism.mp3");
  });


  it("preserves extensionless Media RSS recordings marked only by medium", () => {
    const rss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
        <channel><title>Writer Feed</title>
          <item>
            <title>Book Talk: Extensionless Recording</title>
            <link>https://writer.example/events/extensionless-recording</link>
            <pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate>
            <media:content url="https://cdn.writer.example/audio/book-talk-capitalism" medium="audio" />
          </item>
        </channel>
      </rss>`;
    const parsed = parseFeedDocument(rss, "https://writer.example/feed.xml", "application/rss+xml");
    assert.equal(parsed?.articles.length, 1);
    assert.equal(parsed?.articles[0].content_kind, "podcast");
    assert.equal(parsed?.articles[0].audio_url, "https://cdn.writer.example/audio/book-talk-capitalism");
  });

  it("rejects misconfigured CMS feeds that serve unrelated site-wide authors on an author slug URL", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://misconfigured.example/authors/alice-chen/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Site Wide Feed",
              items: [
                { title: "Story 1", url: "https://misconfigured.example/1", author: "Bob Smith" },
                { title: "Story 2", url: "https://misconfigured.example/2", author: "Carol Jones" },
                { title: "Story 3", url: "https://misconfigured.example/3", author: "Dave Brown" },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await discoverAuthorViaLayer1({
        domain: "misconfigured.example",
        authorName: "Alice Chen",
        isPersonalSite: false,
      });
      assert.equal(res.layer, "none", "Must reject site-wide feed masquerading on author slug");
      assert.equal(res.articles.length, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Author Registry V2 — Feed Item Media Thumbnail Extraction", () => {
  it("extracts thumbnails from paired <media:content>, <media:group> (choosing highest resolution), video+<media:thumbnail>, image <enclosure>, and HTML body fallback", () => {
    // 1. Paired <media:content> tag with nested <media:description>
    const pairedMediaBlock = `
      <title>Paired Media</title>
      <media:content url="https://cdn.example/paired-hero.jpg" medium="image" width="1200" height="675">
        <media:description type="plain">Caption text</media:description>
      </media:content>
    `;
    assert.equal(
      extractFeedItemCoverImage(pairedMediaBlock, "https://example.org/p1"),
      "https://cdn.example/paired-hero.jpg"
    );

    // 2. <media:group> with multiple sizes -> picks widest editorial image (1200 over 140)
    const mediaGroupBlock = `
      <media:group>
        <media:content url="https://cdn.example/thumb-140.jpg" medium="image" width="140" height="84" />
        <media:content url="https://cdn.example/hero-1200.jpg" medium="image" width="1200" height="720"></media:content>
        <media:thumbnail url="https://cdn.example/small-thumb.jpg" width="120" />
      </media:group>
    `;
    assert.equal(
      extractFeedItemCoverImage(mediaGroupBlock, "https://example.org/p2"),
      "https://cdn.example/hero-1200.jpg"
    );

    // 3. <media:group> with video <media:content> + poster <media:thumbnail> -> skips video, picks thumbnail
    const videoWithThumbBlock = `
      <media:group>
        <media:content url="https://cdn.example/clip.mp4" medium="video" type="video/mp4" />
        <media:thumbnail url="https://cdn.example/video-poster.jpg" width="640" height="360" />
      </media:group>
    `;
    assert.equal(
      extractFeedItemCoverImage(videoWithThumbBlock, "https://example.org/p3"),
      "https://cdn.example/video-poster.jpg"
    );

    // 4. Audio enclosure rejected while image enclosure is accepted
    const audioAndImageEnclosure = `
      <enclosure url="https://cdn.example/episode.mp3" type="audio/mpeg" length="123456" />
      <enclosure url="https://cdn.example/episode-art.webp" type="image/webp" length="54321" />
    `;
    assert.equal(
      extractFeedItemCoverImage(audioAndImageEnclosure, "https://example.org/p4"),
      "https://cdn.example/episode-art.webp"
    );

    // 5. <content:encoded> has no <img>, falls through to <description> with lazy data-src <img> (skipping 1x1 pixel)
    const htmlFallbackBlock = `
      <content:encoded><![CDATA[<p>Plain text body without images.</p>]]></content:encoded>
      <description><![CDATA[
        <img src="https://track.example/pixel.gif?1x1" width="1" height="1" />
        <img src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" data-src="https://cdn.example/desc-hero.png" width="900" height="500" />
      ]]></description>
    `;
    assert.equal(
      extractFeedItemCoverImage(htmlFallbackBlock, "https://example.org/p5"),
      "https://cdn.example/desc-hero.png"
    );

    // 6. Verify WordPress 32x32 channel <image> favicon is rejected by parseFeedDocument
    const wpRss = buildRssPageXml({
      channelTitle: "Writer Feed",
      channelImageUrl: "https://cdn.example/cropped-favicon-32x32.png",
      channelImageSize: 32,
      items: [{ title: "Post 1", url: "https://example.org/1", coverUrl: "https://cdn.example/c1.jpg" }],
    });
    const parsed = parseFeedDocument(wpRss, "https://example.org/authors/writer/feed/", "application/rss+xml");
    assert.equal(parsed?.avatarUrl, null, "WordPress 32x32 channel site icon must not be treated as author avatar");
    assert.equal(parsed?.articles[0].cover_image_url, "https://cdn.example/c1.jpg");
  });
});

describe("Author Registry V2 — Profile HTML Portrait & Bio Extraction", () => {
  it("extracts square author portrait matching name tokens while rejecting publisher logos and article card thumbnails", () => {
    const profileHtml = `<!doctype html><html><head>
      <title>Erica Klarreich | Example Science</title>
    </head><body>
      <header>
        <img src="https://cdn.example/brand/publisher-logo.svg" alt="Example Science" class="site-logo" />
        <img src="https://cdn.example/brand/site-logo-dark.png" alt="Example Science Logo" />
      </header>
      <section class="css-19abc">
        <img src="https://d2r55xnwy6nx47.cloudfront.net/uploads/2017/05/Klarreich_Erica1-520x520.jpg" alt="" />
        <p class="css-77xyz">Erica Klarreich is a journalist and mathematician whose writing has appeared in numerous science publications.</p>
      </section>
      <section class="articles">
        <article>
          <img class="article-card-image" src="https://cdn.example/uploads/2026/05/PrimeGaps-1200x630.jpg" alt="Prime Gaps Illustration" width="1200" height="630" />
        </article>
      </section>
    </body></html>`;

    const portrait = extractAuthorPortraitImgFromHtml(
      profileHtml,
      "https://www.example.org/authors/erica-klarreich/",
      "Erica Klarreich",
      ["https://cdn.example/brand/site-logo-dark.png"]
    );
    assert.equal(
      portrait?.url,
      "https://d2r55xnwy6nx47.cloudfront.net/uploads/2017/05/Klarreich_Erica1-520x520.jpg"
    );

    const bio = extractProfileBioFromHtml(profileHtml, "Erica Klarreich");
    assert.ok(bio && bio.startsWith("Erica Klarreich is a journalist and mathematician"));
  });

  it("extracts lazy-loaded Next.js /_next/image and srcset author portraits and rejects publisher logo fallback", () => {
    const nextHtml = `<!doctype html><html><body>
      <img src="https://example.org/images/logos/masthead.png" alt="Masthead" />
      <img
        src="data:image/svg+xml;base64,PHN2Zz48L3N2Zz4="
        srcset="/_next/image?url=https%3A%2F%2Fcdn.example.org%2FKlarreich_Erica-300x300.jpg&w=384 384w, /_next/image?url=https%3A%2F%2Fcdn.example.org%2FKlarreich_Erica-520x520.jpg&w=640 640w"
        alt="Erica Klarreich"
      />
    </body></html>`;

    const portrait = extractAuthorPortraitImgFromHtml(
      nextHtml,
      "https://example.org/authors/erica-klarreich/",
      "Erica Klarreich"
    );
    assert.equal(
      portrait?.url,
      "https://example.org/_next/image?url=https%3A%2F%2Fcdn.example.org%2FKlarreich_Erica-520x520.jpg&w=640"
    );

    const logoOnlyHtml = `<!doctype html><html><body>
      <img class="avatar" src="https://example.org/assets/site-logo.png" alt="Example Logo" />
      <img src="https://example.org/favicon.ico" alt="Erica Klarreich" />
    </body></html>`;
    assert.equal(
      extractAuthorPortraitImgFromHtml(
        logoOnlyHtml,
        "https://example.org/authors/erica-klarreich/",
        "Erica Klarreich"
      ),
      null,
      "Must reject logo and favicon URLs even when class/alt mention avatar or author"
    );
  });
});

describe("Author Registry V2 — Post-Firecrawl Profile Feedback Loop", () => {
  it("feeds Firecrawl-discovered non-standard profileUrl back into Layer 1 native RSS (+ pagination) and HTML portrait extraction to upgrade bare search snippets", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;

        // Layer 2 Firecrawl Search discovers non-standard `/contributors/e-klarreich/` + bare search snippets
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: [
              {
                title: "Erica Klarreich | Custom Journal",
                url: "https://custom-journal.example/contributors/e-klarreich/",
              },
              {
                title: "Bare Snippet Story 1",
                url: "https://custom-journal.example/2026/story-1/",
                description: "Bare search snippet with no cover or date.",
              },
              {
                title: "Bare Snippet Story 2",
                url: "https://custom-journal.example/2026/story-2/",
              },
            ],
          });
        }

        // Firecrawl Scrape returns sparse data (missing avatar, only 2 articles without covers/dates)
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              json: {
                display_name: "Erica Klarreich",
                articles: [
                  {
                    title: "Bare Snippet Story 1",
                    url: "https://custom-journal.example/2026/story-1/",
                  },
                  {
                    title: "Bare Snippet Story 2",
                    url: "https://custom-journal.example/2026/story-2/",
                  },
                ],
              },
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }

        // Post-Firecrawl feedback loop fetches `<profileUrl>` HTML -> real portrait + bio!
        if (url === "https://custom-journal.example/contributors/e-klarreich/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Erica Klarreich – Custom Journal</title>
            </head><body>
              <img src="https://cdn.custom-journal.example/portraits/Klarreich_Erica1-520x520.jpg" alt="Erica Klarreich" />
              <div class="author-bio">Erica Klarreich is a mathematician and veteran science writer.</div>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        // Post-Firecrawl feedback loop probes `<profileUrl>/feed/` + `?paged=2`!
        if (url === "https://custom-journal.example/contributors/e-klarreich/feed/") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich",
              items: [
                {
                  title: "Bare Snippet Story 1",
                  url: "https://custom-journal.example/2026/story-1/",
                  pubDate: "Tue, 08 Dec 2026 10:00:00 GMT",
                  coverUrl: "https://cdn.custom-journal.example/covers/story-1.jpg",
                  summary: "Full RSS summary for Story 1.",
                },
                {
                  title: "Bare Snippet Story 2",
                  url: "https://custom-journal.example/2026/story-2/",
                  pubDate: "Mon, 07 Dec 2026 10:00:00 GMT",
                  coverUrl: "https://cdn.custom-journal.example/covers/story-2.jpg",
                  summary: "Full RSS summary for Story 2.",
                },
                {
                  title: "Story 3 From Native RSS",
                  url: "https://custom-journal.example/2026/story-3/",
                  pubDate: "Sun, 06 Dec 2026 10:00:00 GMT",
                  coverUrl: "https://cdn.custom-journal.example/covers/story-3.jpg",
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        if (url === "https://custom-journal.example/contributors/e-klarreich/feed/?paged=2") {
          return new Response(
            buildRssPageXml({
              channelTitle: "Erica Klarreich",
              items: [
                {
                  title: "Story 4 From Page 2",
                  url: "https://custom-journal.example/2026/story-4/",
                  pubDate: "Sat, 05 Dec 2026 10:00:00 GMT",
                  coverUrl: "https://cdn.custom-journal.example/covers/story-4.jpg",
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }

        return new Response("Not Found", { status: 404 });
      };

      const bucket = createCatalogBucket([
        {
          canonical_url: "https://custom-journal.example/2026/story-1/",
          title: "Bare Snippet Story 1",
          author_name: "Erica Klarreich",
          source_domain: "custom-journal.example",
          source_name: "Custom Journal",
        },
        {
          canonical_url: "https://custom-journal.example/2026/other-author/",
          title: "Other Author Story",
          author_name: "Alex Rivera",
          source_domain: "custom-journal.example",
          source_name: "Custom Journal",
        },
      ]);

      const req = new Request(
        "https://api.readerpod.app/v1/authors/resolve?domain=custom-journal.example&author=Erica%20Klarreich&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        CONTENT_BUCKET: bucket,
        FIRECRAWL_API_KEY: "fc-feedback-test",
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.enrichment_layer, "rsshub_and_firecrawl");
      assert.equal(
        data.feed_url,
        "https://custom-journal.example/contributors/e-klarreich/feed/"
      );
      assert.equal(
        data.avatar_url,
        "https://cdn.custom-journal.example/portraits/Klarreich_Erica1-520x520.jpg"
      );
      assert.equal(data.avatar_source, "html_avatar_img");
      assert.ok(data.bio && data.bio.includes("mathematician and veteran science writer"));
      assert.equal(data.articles.length, 4);
      // Verify Story 1 (originally bare in catalog!) was upgraded with cover_image_url + published_at!
      const story1 = data.articles.find((a) => a.url.endsWith("/story-1/"));
      assert.equal(story1?.cover_image_url, "https://cdn.custom-journal.example/covers/story-1.jpg");
      assert.equal(story1?.published_at, "2026-12-08T10:00:00.000Z");
      assert.equal(
        data.articles.every((a) => Boolean(a.cover_image_url && a.published_at)),
        true,
        "All upgraded articles must carry covers and publication timestamps"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Author Registry V2 — Bounded <head> og:image Cover Backfill", () => {
  it("backfills missing cover_image_url & published_at from bounded <=32KB <head> stream, rejects favicons/logos/tracking pixels, and enforces maxProbes", async () => {
    assert.equal(isUsableArticleCoverUrl("https://cdn.example/uploads/2026/prime-hero.jpg"), true);
    assert.equal(isUsableArticleCoverUrl("https://example.org/favicon.ico"), false);
    assert.equal(isUsableArticleCoverUrl("https://example.org/apple-touch-icon.png"), false);
    assert.equal(isUsableArticleCoverUrl("https://example.org/assets/site-logo-dark.png"), false);
    assert.equal(isUsableArticleCoverUrl("https://track.example/1x1-pixel.gif"), false);
    assert.equal(isUsableArticleCoverUrl("https://example.org/brand/mark.svg"), false);

    const originalFetch = globalThis.fetch;
    const probedUrls = [];
    let streamCancelled = false;
    let chunksPulledFromHugeStream = 0;

    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        probedUrls.push(url);

        if (url === "https://pub.example/art-1") {
          // Huge multi-chunk stream: verify reader stops right after </head> and cancels cleanly!
          const encoder = new TextEncoder();
          const stream = new ReadableStream(
            {
              pull(controller) {
                chunksPulledFromHugeStream += 1;
                if (chunksPulledFromHugeStream === 1) {
                  controller.enqueue(
                    encoder.encode(
                      `<!doctype html><html><head>
                        <meta property="og:image" content="https://cdn.pub.example/hero-1.jpg" />
                        <meta property="article:published_time" content="2026-11-12T08:00:00Z" />
                      </head><body>`
                    )
                  );
                } else {
                  // Would produce megabytes if not aborted!
                  controller.enqueue(encoder.encode("x".repeat(65_536)));
                }
              },
              cancel() {
                streamCancelled = true;
              },
            },
            { highWaterMark: 0 }
          );
          return new Response(stream, {
            status: 200,
            headers: { "Content-Type": "text/html; charset=utf-8" },
          });
        }

        if (url === "https://pub.example/art-2") {
          // og:image is a favicon/logo (must be rejected!), falls back to twitter:image hero!
          return new Response(
            `<!doctype html><html><head>
              <meta property="og:image" content="https://pub.example/assets/site-logo.png" />
              <meta name="twitter:image" content="https://cdn.pub.example/twitter-hero-2.webp" />
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        if (url === "https://pub.example/art-3") {
          // Only has a tracking pixel -> must remain null!
          return new Response(
            `<!doctype html><html><head>
              <meta property="og:image" content="https://beacon.example/1x1-pixel.png" />
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        if (url === "https://pub.example/art-4") {
          return new Response("Internal Server Error", { status: 500 });
        }

        return new Response(
          `<!doctype html><html><head><meta property="og:image" content="https://cdn.pub.example/hero-extra.jpg" /></head><body></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html" } }
        );
      };

      const articles = [
        {
          title: "Already Has Cover",
          url: "https://pub.example/already-covered",
          cover_image_url: "https://cdn.pub.example/existing.jpg",
          published_at: "2026-12-01T00:00:00Z",
        },
        { title: "Article 1", url: "https://pub.example/art-1", cover_image_url: null, published_at: null },
        { title: "Article 2", url: "https://pub.example/art-2", cover_image_url: null, published_at: null },
        { title: "Article 3", url: "https://pub.example/art-3", cover_image_url: null, published_at: null },
        { title: "Article 4", url: "https://pub.example/art-4", cover_image_url: null, published_at: null },
        { title: "Article 5 (Over maxProbes)", url: "https://pub.example/art-5", cover_image_url: null, published_at: null },
      ];

      const enriched = await backfillMissingArticleCovers(articles, {
        maxProbes: 4,
        timeoutMs: 2_500,
      });

      const probedSet = new Set(probedUrls);
      assert.equal(probedUrls.length, 4, "Must strictly cap probes at maxProbes=4");
      assert.equal(
        probedSet.has("https://pub.example/already-covered"),
        false,
        "Must NOT probe articles that already have a cover"
      );
      assert.equal(
        probedSet.has("https://pub.example/art-5"),
        false,
        "Must NOT probe articles beyond maxProbes"
      );
      assert.equal(streamCancelled, true, "Must cancel HTML response stream after reading </head>");
      assert.equal(chunksPulledFromHugeStream, 1, "Must stop immediately upon seeing </head>");

      assert.equal(enriched[0].cover_image_url, "https://cdn.pub.example/existing.jpg");
      assert.equal(enriched[1].cover_image_url, "https://cdn.pub.example/hero-1.jpg");
      assert.equal(enriched[1].published_at, "2026-11-12T08:00:00.000Z");
      assert.equal(enriched[2].cover_image_url, "https://cdn.pub.example/twitter-hero-2.webp");
      assert.equal(enriched[3].cover_image_url, null, "Tracking pixel og:image must be rejected");
      assert.equal(enriched[4].cover_image_url, null, "500 error must fail safely to null");
      assert.equal(enriched[5].cover_image_url, null, "Item beyond maxProbes stays null");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
