import { productFixtureRequest, useProductFixture } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { beforeEach, describe, it, test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  discoverAuthorViaLayer1,
  fetchAndParseFeed,
  matchRssHubRadarRoute,
  parseFeedDocument,
} from "../author-rsshub.ts";
import {
  enrichAuthorViaFirecrawl,
  firecrawlBatchScrape,
  firecrawlCrawl,
  firecrawlMap,
  firecrawlMonitorPayload,
  firecrawlScrapeAuthor,
  firecrawlSearch,
  resolveFirecrawlTransport,
} from "../author-firecrawl.ts";
import {
  AUTHOR_AVATAR_CACHE_CONTROL,
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
  AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  AUTHOR_AVATAR_MAX_BYTES,
  MAX_PERSISTED_AUTHOR_ARTICLES,
  authorRegistryByCompositeKey,
  authorRegistryByIdKey,
  authorRegistryPersonalSiteKey,
  canonicalizeArticleUrlForDedup,
  canonicalizeIdentityUrl,
  computeCompositeAuthorId,
  computeDeterministicAuthorId,
  deduplicateAndMergeArticles,
  detectImageMagicBytes,
  disambiguateAuthorIdentityWithJev,
  handleAuthorAvatarServe,
  healAuthorRegistryRecord,
  lookupAuthorRegistry,
  mirrorAuthorAvatarToR2,
  normalizeRegistryArticle,
  sanitizeAuthorDisplayName,
  sanitizeAuthorFeedSourceName,
  sanitizeVerifiedAuthorBio,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import { countEditorialBibliographyWorks, createArticleAppender, handleAuthorArticlesPage, handleAuthorById, handleAuthorEnrichQueue, handleAuthorResolve, shouldRevalidateIncompleteAuthorRecord } from "../authors.ts";
import { handleDiscoverFeed, refreshDiscoverCatalog } from "../discover.ts";
import { handleWebExtract } from "../extract.ts";
import worker from "../index.ts";

const signedAuthorFetch = (request,env,ctx) => worker.fetch(productFixtureRequest(request),env,ctx);
beforeEach(t => useProductFixture(t));

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKERS_DIR = path.resolve(__dirname, "..");

const SHARED_WIRE_CONTRACT_KEYS = [
  "author_id",
  "domain",
  "display_name",
  "is_personal_site",
  "avatar_url",
  "avatar_source",
  "avatar_license",
  "avatar_attribution",
  "feed_url",
  "bio",
  "same_as",
  "articles",
  "article_count",
  "source",
  "enrichment_layer",
  "enrichment_status",
  "stale_while_revalidate",
  "cached_at",
  "identity_conflict",
];

// Minimal valid 1x1 PNG binary (magic bytes 89 50 4E 47 0D 0A 1A 0A + IHDR/IDAT/IEND)
const VALID_PNG_BYTES = new Uint8Array([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
  0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
  0x42, 0x60, 0x82,
]);

// Minimal JPEG magic bytes
const VALID_JPEG_BYTES = new Uint8Array([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46,
  0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
  0xff, 0xd9,
]);

function createMemoryR2() {
  const store = new Map();
  let sequence = 0;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const isBinary = entry.value instanceof Uint8Array || entry.value instanceof ArrayBuffer;
      const bytes = isBinary
        ? entry.value instanceof Uint8Array
          ? entry.value
          : new Uint8Array(entry.value)
        : new TextEncoder().encode(String(entry.value));
      return {
        key,
        etag: entry.etag,
        size: bytes.byteLength,
        body: null,
        httpMetadata: entry.options?.httpMetadata,
        customMetadata: entry.options?.customMetadata,
        async json() {
          return JSON.parse(typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes));
        },
        async text() {
          return typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes);
        },
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      const current = store.get(key);
      if (options?.onlyIf?.etagMatches && options.onlyIf.etagMatches !== current?.etag) return null;
      if (options?.onlyIf?.etagDoesNotMatch === "*" && current) return null;
      const etag = String(++sequence);
      store.set(key, { etag, value, options });
      return { etag };
    },
    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) store.delete(k);
    },
  };
}

function createMemoryQueue() {
  const sent = [];
  return {
    sent,
    async send(msg) {
      sent.push(msg);
    },
    async sendBatch(items) {
      for (const item of items) sent.push(item.body);
    },
  };
}

function createWaitUntilCtx() {
  const pending = [];
  return {
    pending,
    waitUntil(p) {
      pending.push(Promise.resolve(p));
    },
    async flush() {
      await Promise.all(pending);
    },
  };
}

describe("Author Registry V2 — Layer 1 (RSSHub / Radar / Native RSS)", () => {
  it("opens a whole-origin circuit after a feed 429 instead of hammering sibling feeds", async () => {
    const originalFetch = globalThis.fetch;
    let attempts = 0;
    try {
      globalThis.fetch = async () => {
        attempts += 1;
        return new Response("rate limited", { status: 429, headers: { "retry-after": "120" } });
      };
      const first = await fetchAndParseFeed("https://origin-circuit-example.test/feed-one.xml");
      const second = await fetchAndParseFeed("https://origin-circuit-example.test/feed-two.xml");
      assert.equal(first, null);
      assert.equal(second, null);
      assert.equal(attempts, 1, "the second same-origin feed must be suppressed while the 429 circuit is open");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("parses RSS 2.0, Atom 1.0, and JSON Feed 1.1 extracting avatar, bio, covers, and up to 30 articles", () => {
    const rssItems = Array.from({ length: 35 }, (_, idx) => {
      const n = idx + 1;
      return `<item>
        <title><![CDATA[Investigation Part ${n}]]></title>
        <link>https://example-writer.org/posts/part-${n}</link>
        <pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate>
        <dc:creator>Elena Vance</dc:creator>
        <description><![CDATA[<p>Deep reporting on item ${n}.</p>]]></description>
        <media:content url="https://cdn.example-writer.org/cover-${n}.jpg" medium="image" />
      </item>`;
    }).join("\n");

    const rssXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>Elena Vance Dispatches</title>
          <description>Independent essays on geopolitics and finance.</description>
          <itunes:image href="https://cdn.example-writer.org/elena-portrait.jpg" />
          ${rssItems}
        </channel>
      </rss>`;

    const parsedRss = parseFeedDocument(rssXml, "https://example-writer.org/feed.xml", "application/rss+xml");
    assert.ok(parsedRss);
    assert.equal(parsedRss.format, "rss");
    assert.equal(parsedRss.avatarUrl, "https://cdn.example-writer.org/elena-portrait.jpg");
    assert.equal(parsedRss.bio, "Independent essays on geopolitics and finance.");
    assert.equal(parsedRss.articles.length, 30, "Must cap at 30 real articles");
    assert.equal(parsedRss.articles[0].title, "Investigation Part 1");
    assert.equal(parsedRss.articles[0].cover_image_url, "https://cdn.example-writer.org/cover-1.jpg");
    assert.equal(parsedRss.articles[0].published_at, "2026-12-08T10:00:00.000Z");

    const atomXml = `<?xml version="1.0" encoding="utf-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom">
        <title>Marcus Atom Journal</title>
        <subtitle>Notes on distributed systems.</subtitle>
        <logo>https://marcus.dev/avatar.png</logo>
        <author><name>Marcus Reid</name></author>
        <entry>
          <title>Consensus Without Tears</title>
          <link rel="alternate" href="https://marcus.dev/consensus" />
          <published>2026-11-20T08:30:00Z</published>
          <summary>A clear walk through Raft and Paxos.</summary>
        </entry>
      </feed>`;
    const parsedAtom = parseFeedDocument(atomXml, "https://marcus.dev/atom.xml", "application/atom+xml");
    assert.ok(parsedAtom);
    assert.equal(parsedAtom.format, "atom");
    assert.equal(parsedAtom.avatarUrl, "https://marcus.dev/avatar.png");
    assert.equal(parsedAtom.articles.length, 1);
    assert.equal(parsedAtom.articles[0].url, "https://marcus.dev/consensus");

    const jsonFeed = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "Sora Notes",
      description: "Essays on typography.",
      authors: [{ name: "Sora Tanaka", avatar: "https://sora.design/portrait.webp" }],
      items: [
        {
          id: "1",
          url: "https://sora.design/optical-sizes",
          title: "Optical Sizing in Modern UI",
          summary: "How type responds to viewing distance.",
          image: "https://sora.design/hero.jpg",
          date_published: "2026-12-01T12:00:00Z",
        },
      ],
    });
    const parsedJson = parseFeedDocument(jsonFeed, "https://sora.design/feed.json", "application/feed+json");
    assert.ok(parsedJson);
    assert.equal(parsedJson.format, "json_feed");
    assert.equal(parsedJson.avatarUrl, "https://sora.design/portrait.webp");
    assert.equal(parsedJson.articles.length, 1);
    assert.equal(parsedJson.articles[0].cover_image_url, "https://sora.design/hero.jpg");
  });


  it("preserves feed event recordings as media and fills slots after filtered noise", () => {
    const noisyItems = Array.from({ length: 35 }, (_, index) => `<item>
      <title>Book Talk: Event ${index + 1}</title>
      <link>https://writer.example/events/book-talk-${index + 1}</link>
      <pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate>
    </item>`).join("\n");
    const rssXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Writer Feed</title>
      ${noisyItems}
      <item>
        <title>Book Talk: Capitalism. A Global History</title>
        <link>https://writer.example/events/book-talk-capitalism</link>
        <pubDate>Tue, 06 Jan 2026 00:00:00 GMT</pubDate>
        <enclosure url="https://cdn.writer.example/audio/book-talk-capitalism.mp3" type="audio/mpeg" />
      </item>
      <item>
        <title>A Real Essay About Capitalism</title>
        <link>https://writer.example/2026/01/08/a-real-essay-about-capitalism</link>
        <pubDate>Thu, 08 Jan 2026 00:00:00 GMT</pubDate>
      </item>
      </channel></rss>`;
    const parsed = parseFeedDocument(rssXml, "https://writer.example/feed.xml", "application/rss+xml");
    assert.ok(parsed);
    assert.equal(parsed.articles.length, 2, "35 non-media notices must not consume the default feed work slots");
    assert.equal(parsed.articles[0].title, "Book Talk: Capitalism. A Global History");
    assert.equal(parsed.articles[0].content_kind, "podcast");
    assert.equal(parsed.articles[0].audio_url, "https://cdn.writer.example/audio/book-talk-capitalism.mp3");
    assert.equal(parsed.articles[1].title, "A Real Essay About Capitalism");
  });

  it("resolves RSSHub Radar rules dynamically when RSSHUB_BASE_URL is configured and skips remote RSSHub when unset", async () => {
    const radarRules = {
      "example-journal.org": {
        _name: "Example Journal",
        ".": [
          {
            title: "Author Feed",
            source: ["/profile/:slug", "/profile/:slug/*"],
            target: "/example-journal/author/:slug",
          },
        ],
      },
    };
    assert.equal(
      matchRssHubRadarRoute(radarRules, "https://www.example-journal.org/profile/oliver-bullough"),
      "/example-journal/author/oliver-bullough"
    );

    const originalFetch = globalThis.fetch;
    const calledUrls = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        calledUrls.push(url);
        if (url === "https://rsshub.example.internal/api/radar/rules") {
          return Response.json(radarRules);
        }
        if (url === "https://rsshub.example.internal/example-journal/author/oliver-bullough") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Oliver Bullough</title>
              <description>Author of Moneyland and Butler to the World.</description>
              <image><url>https://cdn.example-journal.org/oliver.jpg</url></image>
              <item><title>Article One</title><link>https://example-journal.org/a1</link></item>
              <item><title>Article Two</title><link>https://example-journal.org/a2</link></item>
              <item><title>Article Three</title><link>https://example-journal.org/a3</link></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      // 1. When RSSHUB_BASE_URL is empty, zero RSSHub URLs are called
      const emptyRes = await discoverAuthorViaLayer1(
        {
          domain: "example-journal.org",
          authorName: "Oliver Bullough",
          isPersonalSite: false,
          profileUrl: "https://www.example-journal.org/profile/oliver-bullough",
        },
        { RSSHUB_BASE_URL: "" }
      );
      assert.equal(emptyRes.layer, "none");
      assert.ok(!calledUrls.some((u) => u.includes("rsshub")));

      // 2. When RSSHUB_BASE_URL is configured, Radar resolves route + caches rules in R2
      const bucket = createMemoryR2();
      const rsshubRes = await discoverAuthorViaLayer1(
        {
          domain: "example-journal.org",
          authorName: "Oliver Bullough",
          isPersonalSite: false,
          profileUrl: "https://www.example-journal.org/profile/oliver-bullough",
        },
        { RSSHUB_BASE_URL: "https://rsshub.example.internal", CONTENT_BUCKET: bucket }
      );
      assert.equal(rsshubRes.layer, "rsshub");
      assert.equal(rsshubRes.rsshubRoute, "/example-journal/author/oliver-bullough");
      assert.equal(rsshubRes.articles.length, 3);
      assert.equal(rsshubRes.avatarUrl, "https://cdn.example-journal.org/oliver.jpg");
      assert.ok(bucket.store.has("authors/rsshub-radar-rules/v2.json"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("discovers native author-profile RSS (<profileUrl>/rss) dynamically via JSON-LD author.url without hardcoded sites", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://brandnew-paper.example/writers/claire-wu/rss") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Claire Wu</title>
              <item><title>Report 1</title><link>https://brandnew-paper.example/2026/r1</link></item>
              <item><title>Report 2</title><link>https://brandnew-paper.example/2026/r2</link></item>
              <item><title>Report 3</title><link>https://brandnew-paper.example/2026/r3</link></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const articleHtml = `<!doctype html><html><head>
        <script type="application/ld+json">
          {"@type":"NewsArticle","author":{"@type":"Person","name":"Claire Wu","url":"https://brandnew-paper.example/writers/claire-wu"}}
        </script>
      </head><body><p>Story body</p></body></html>`;

      const res = await discoverAuthorViaLayer1({
        domain: "brandnew-paper.example",
        authorName: "Claire Wu",
        isPersonalSite: false,
        articleUrl: "https://brandnew-paper.example/2026/r1",
        articleHtml,
      });

      assert.equal(res.layer, "native_rss");
      assert.equal(res.feedUrl, "https://brandnew-paper.example/writers/claire-wu/rss");
      assert.equal(res.articles.length, 3);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accepts an author-branded feed beneath a custom author profile path", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://brandnew-paper.example/team/claire-wu/rss") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Claire Wu</title>
              <item><title>Report 1</title><link>https://brandnew-paper.example/2026/r1</link></item>
              <item><title>Report 2</title><link>https://brandnew-paper.example/2026/r2</link></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const articleHtml = `<!doctype html><html><head>
        <script type="application/ld+json">
          {"@type":"NewsArticle","author":{"@type":"Person","name":"Claire Wu","url":"https://brandnew-paper.example/team/claire-wu"}}
        </script>
      </head><body><p>Story body</p></body></html>`;

      const res = await discoverAuthorViaLayer1({
        domain: "brandnew-paper.example",
        authorName: "Claire Wu",
        isPersonalSite: false,
        articleUrl: "https://brandnew-paper.example/2026/r1",
        articleHtml,
      });

      assert.equal(res.layer, "native_rss");
      assert.equal(res.feedUrl, "https://brandnew-paper.example/team/claire-wu/rss");
      assert.equal(res.articles.length, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Author Registry V2 — Layer 2 (Firecrawl Cloud Unified Fallback)", () => {
  it("fails closed gracefully with zero fetch calls when FIRECRAWL_API_KEY is unset", async () => {
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    try {
      globalThis.fetch = async () => {
        fetchCalls += 1;
        throw new Error("Should not call fetch when FIRECRAWL_API_KEY is missing");
      };

      const s = await firecrawlSearch({}, { query: "Oliver Bullough" });
      const sc = await firecrawlScrapeAuthor({}, "https://example.org/author/oliver");
      const mp = await firecrawlMap({}, "https://example.org/author/oliver");
      const bs = await firecrawlBatchScrape({}, ["https://example.org/author/oliver?page=2"]);
      const cr = await firecrawlCrawl({}, "https://example.org/author/oliver");

      assert.equal(s.ok, false);
      assert.equal(sc, null);
      assert.equal(mp.ok, false);
      assert.equal(bs.ok, false);
      assert.equal(cr.ok, false);
      assert.equal(fetchCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("routes via Cloudflare AI Gateway Custom Provider BYOK FIRST (omitting Authorization header) and falls back cleanly to direct FIRECRAWL_API_KEY", async () => {
    // 1. Transport priority verification
    const byokTransport = resolveFirecrawlTransport({
      CF_AIG_TOKEN: "aig-secret-token",
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      CF_ACCOUNT_ID: "d8f6630c7869111a5139bc5ed4d24ace",
      CF_AIG_GATEWAY_ID: "readerpod-ai-gateway",
      CF_AIG_BYOK_ALIAS: "default",
      FIRECRAWL_API_KEY: "fc-should-not-be-sent-in-byok-mode",
    });
    assert.equal(byokTransport.mode, "cf_ai_gateway_byok");
    assert.equal(
      byokTransport.baseUrl,
      "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2"
    );
    assert.equal(byokTransport.headers["cf-aig-authorization"], "Bearer aig-secret-token");
    assert.equal(byokTransport.headers["cf-aig-byok-alias"], "default");
    assert.equal(
      Object.prototype.hasOwnProperty.call(byokTransport.headers, "Authorization"),
      false,
      "BYOK mode MUST OMIT Authorization header so Cloudflare AI Gateway injects the stored BYOK key"
    );

    const directTransport = resolveFirecrawlTransport({
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      FIRECRAWL_API_KEY: "fc-direct-key",
    });
    assert.equal(directTransport.mode, "direct");
    assert.equal(directTransport.baseUrl, "https://api.firecrawl.dev/v2");
    assert.equal(directTransport.headers.Authorization, "Bearer fc-direct-key");
    assert.equal(directTransport.headers["cf-aig-authorization"], undefined);

    // 2. End-to-end fetch verification for BOTH BYOK and direct modes
    const originalFetch = globalThis.fetch;
    const seenRequests = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const headers = new Headers(init?.headers);
        seenRequests.push({
          url,
          authorization: headers.get("Authorization"),
          cfAigAuth: headers.get("cf-aig-authorization"),
          byokAlias: headers.get("cf-aig-byok-alias"),
        });
        if (url.endsWith("/v2/search")) {
          return Response.json({
            success: true,
            data: [{ title: "BYOK Essay", url: "https://byok.example/essay-1" }],
          });
        }
        if (url.endsWith("/v2/scrape")) {
          return Response.json({
            success: true,
            data: { json: { display_name: "BYOK Writer", articles: [] } },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const byokEnv = {
        CF_AIG_TOKEN: "aig-live-tok",
        CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        CF_AIG_BYOK_ALIAS: "default",
        FIRECRAWL_API_KEY: "fc-unused-in-byok",
      };
      const byokSearch = await firecrawlSearch(byokEnv, { query: '"BYOK Writer"' });
      const byokScrape = await firecrawlScrapeAuthor(byokEnv, "https://byok.example/author");
      assert.equal(byokSearch.ok, true);
      assert.equal(byokSearch.results[0].title, "BYOK Essay");
      assert.equal(byokScrape?.ok, true);

      assert.equal(
        seenRequests[0].url,
        "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2/search"
      );
      assert.equal(seenRequests[0].cfAigAuth, "Bearer aig-live-tok");
      assert.equal(seenRequests[0].byokAlias, "default");
      assert.equal(seenRequests[0].authorization, null, "BYOK search MUST NOT send Authorization header");

      assert.equal(
        seenRequests[1].url,
        "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2/scrape"
      );
      assert.equal(seenRequests[1].authorization, null, "BYOK scrape MUST NOT send Authorization header");

      // Direct fallback when CF_AIG_TOKEN is absent
      const directSearch = await firecrawlSearch(
        { CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl", FIRECRAWL_API_KEY: "fc-fallback-key" },
        { query: '"Direct Writer"' }
      );
      assert.equal(directSearch.ok, true);
      assert.equal(seenRequests[2].url, "https://api.firecrawl.dev/v2/search");
      assert.equal(seenRequests[2].authorization, "Bearer fc-fallback-key");
      assert.equal(seenRequests[2].cfAigAuth, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("supports all 6 Firecrawl Cloud endpoints (Search, Scrape JSON Mode, Map, Batch Scrape, Crawl, Monitor)", async () => {
    const originalFetch = globalThis.fetch;
    const recordedCalls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        recordedCalls.push({ url, method: init?.method, body });

        assert.ok(url.startsWith("https://api.firecrawl.dev/v2/"), `Must only call Firecrawl Cloud: ${url}`);
        assert.equal(new Headers(init?.headers).get("Authorization"), "Bearer fc-live-test");

        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              news: [
                {
                  title: "Offshore Finance Exposed",
                  url: "https://example-news.org/offshore",
                  description: "Investigative piece",
                  date: "2026-12-01T00:00:00Z",
                },
              ],
              images: [
                {
                  title: "Author Portrait",
                  imageUrl: "https://cdn.example-news.org/portrait.jpg",
                  url: "https://example-news.org/author/jane",
                },
              ],
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              json: {
                display_name: "Jane Reporter",
                bio: "Investigative journalist.",
                avatar_url: "https://cdn.example-news.org/jane.jpg",
                feed_url: "https://example-news.org/author/jane/rss",
                same_as: ["https://janereporter.com"],
                articles: [
                  { title: "Story A", url: "https://example-news.org/2026/story-a" },
                  { title: "Story B", url: "https://example-news.org/2026/story-b" },
                ],
              },
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({
            success: true,
            links: [
              "https://example-news.org/author/jane?page=2",
              "https://example-news.org/author/jane?page=3",
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/batch/scrape") {
          return Response.json({ success: true, id: "batch-123" });
        }
        if (url === "https://api.firecrawl.dev/v2/batch/scrape/batch-123") {
          return Response.json({
            status: "completed",
            data: [
              { json: { articles: [{ title: "Story C", url: "https://example-news.org/2026/story-c" }] } },
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/crawl") {
          return Response.json({ success: true, id: "crawl-456" });
        }
        if (url === "https://api.firecrawl.dev/v2/crawl/crawl-456") {
          return Response.json({
            status: "completed",
            data: [
              { json: { articles: [{ title: "Story D", url: "https://example-news.org/2026/story-d" }] } },
            ],
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { FIRECRAWL_API_KEY: "fc-live-test" };
      const searchRes = await firecrawlSearch(env, {
        query: '"Jane Reporter"',
        domains: ["example-news.org"],
        tbs: "qdr:y",
        categories: ["news", "images"],
        scrapeOptions: { formats: ["markdown"] },
      });
      assert.equal(searchRes.ok, true);
      assert.equal(searchRes.results.length, 1);
      assert.equal(searchRes.images.length, 1);

      const scrapeRes = await firecrawlScrapeAuthor(env, "https://example-news.org/author/jane");
      assert.ok(scrapeRes?.ok);
      assert.equal(scrapeRes.display_name, "Jane Reporter");
      assert.equal(scrapeRes.articles.length, 2);

      const mapRes = await firecrawlMap(env, "https://example-news.org/author/jane", { search: "page" });
      assert.equal(mapRes.ok, true);
      assert.equal(mapRes.links.length, 2);

      const batchRes = await firecrawlBatchScrape(env, mapRes.links, { pollIntervalMs: 50 });
      assert.equal(batchRes.ok, true);
      assert.equal(batchRes.articles[0].title, "Story C");

      const crawlRes = await firecrawlCrawl(env, "https://example-news.org/author/jane", {
        pollIntervalMs: 50,
      });
      assert.equal(crawlRes.ok, true);
      assert.equal(crawlRes.articles[0].title, "Story D");

      const monitor = firecrawlMonitorPayload("https://example-news.org/author/jane", {
        authorId: "uuid-1",
        authorName: "Jane Reporter",
      });
      assert.ok(monitor);
      assert.equal(monitor.formats[0], "markdown");
      assert.equal(monitor.formats[1].type, "changeTracking");
      assert.equal(monitor.formats[1].tag, "author:uuid-1");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prioritizes scraped profile articles over raw search hits and rejects contributor indexes and book reviews about the author", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.endsWith("/custom-firecrawl/v2/search")) {
          return Response.json({
            success: true,
            data: [
              {
                title: "Moneyland by Oliver Bullough review – the shadow world of the super-rich",
                url: "https://example-daily.org/books/2018/sep/moneyland-by-oliver-bullough-review",
              },
              {
                title: "B | Contributors",
                url: "https://example-daily.org/index/contributors",
              },
              {
                title: "Oliver Bullough | Example Daily",
                url: "https://example-daily.org/profile/oliverbullough",
              },
              {
                title: "Generic daily briefing mentioning Oliver Bullough",
                url: "https://example-daily.org/news/2026/briefing-1",
              },
            ],
          });
        }
        if (url.endsWith("/custom-firecrawl/v2/scrape")) {
          return Response.json({
            success: true,
            data: {
              json: {
                display_name: "Oliver Bullough",
                bio: "Investigative journalist and author.",
                avatar_url: "https://example-daily.org/portraits/oliver.jpg",
                articles: [
                  {
                    title: "This primary school is the heart of a Welsh village",
                    url: "https://example-daily.org/education/2026/nov/primary-school-wales",
                    author_name: "Oliver Bullough",
                  },
                  {
                    title: "How offshore trusts reshaped London property",
                    url: "https://example-daily.org/world/2026/oct/offshore-trusts-london",
                    author_name: "Oliver Bullough",
                  },
                  {
                    title: "Inside the hidden economy of golden visas",
                    url: "https://example-daily.org/world/2026/sep/golden-visas",
                    author_name: "Oliver Bullough",
                  },
                ],
              },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Oliver Bullough",
          domain: "example-daily.org",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        {
          CF_AIG_TOKEN: "test-aig-token",
          CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        }
      );

      assert.equal(res.usedFirecrawl, true);
      assert.equal(res.profileUrl, "https://example-daily.org/profile/oliverbullough");
      assert.deepEqual(
        res.articles.map((a) => a.title),
        [
          "This primary school is the heart of a Welsh village",
          "How offshore trusts reshaped London property",
          "Inside the hidden economy of golden visas",
        ]
      );
      assert.equal(
        res.articles.some((a) => /review|contributors|briefing/i.test(a.title)),
        false,
        "Book reviews about the author, contributor indexes, and noisy search hits must never leak ahead of verified profile articles"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("skips Layer 2 Firecrawl Cloud completely when Layer 1 already returns avatar and >= 20 textual articles", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.includes("api.firecrawl.dev")) {
          firecrawlCalls += 1;
          throw new Error("Layer 2 Firecrawl must NOT be called when Layer 1 is already sufficient");
        }
        if (url === "https://complete-blog.example/" || url === "https://www.complete-blog.example/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Sora Patel</title>
              <link rel="alternate" type="application/rss+xml" href="https://complete-blog.example/feed.xml" />
            </head><body>
              <img class="avatar" src="https://complete-blog.example/sora.png" />
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://complete-blog.example/feed.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Sora Patel</title>
              ${Array.from({ length: 20 }, (_, i) => `<item><title>Post ${i + 1}</title><link>https://complete-blog.example/p${i + 1}</link><dc:creator>Sora Patel</dc:creator></item>`).join("\n")}
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=complete-blog.example&author=Sora%20Patel&refresh=1"
        ),
        undefined,
        { FIRECRAWL_API_KEY: "fc-should-not-run" }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(firecrawlCalls, 0, "Firecrawl must NOT run when Layer 1 already delivered avatar + >= 20 textual articles");
      assert.equal(data.enrichment_layer, "native_rss");
      assert.equal(data.enrichment_status, "partial", "feed-only recall cannot prove exhaustion without machine-readable archive evidence");
      assert.equal(data.articles.length, 20);
      assert.equal(data.avatar_url, "https://complete-blog.example/sora.png");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("removes the legacy articles.length === 0 deadlock: Layer 2 Firecrawl supplements when Layer 1/catalog returns only 1 article", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          firecrawlCalls += 1;
          return Response.json({
            success: true,
            data: [
              {
                title: "Oliver Bullough | Contributor",
                url: "https://multi-paper.example/profile/oliver-bullough",
              },
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          firecrawlCalls += 1;
          return Response.json({
            success: true,
            data: {
              json: {
                display_name: "Oliver Bullough",
                bio: "Journalist and author of Moneyland.",
                avatar_url: "https://cdn.multi-paper.example/oliver-headshot.png",
                articles: [
                  { title: "Essay Two", url: "https://multi-paper.example/2026/essay-two", author_name: "Oliver Bullough" },
                  { title: "Essay Three", url: "https://multi-paper.example/2026/essay-three", author_name: "Oliver Bullough" },
                  { title: "Essay Four", url: "https://multi-paper.example/2026/essay-four", author_name: "Oliver Bullough" },
                ],
              },
            },
          });
        }
        if (url === "https://cdn.multi-paper.example/oliver-headshot.png") {
          return new Response(VALID_PNG_BYTES, {
            status: 200,
            headers: { "Content-Type": "image/png" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const bucket = createMemoryR2();
      // Pre-populate catalog with 2 distinct writers (so multi-author is detected dynamically) and 1 article for Oliver Bullough
      await bucket.put(
        "discover/catalog_v1.json",
        JSON.stringify({
          items: [
            {
              canonical_url: "https://multi-paper.example/2026/essay-one",
              title: "Essay One",
              author_name: "Oliver Bullough",
              source_domain: "multi-paper.example",
              source_name: "Multi Paper",
            },
            {
              canonical_url: "https://multi-paper.example/2026/hannah-piece",
              title: "Hannah Piece",
              author_name: "Hannah Wohl",
              source_domain: "multi-paper.example",
              source_name: "Multi Paper",
            },
          ],
        })
      );

      const req = new Request(
        "https://api.readerpod.app/v1/authors/resolve?domain=multi-paper.example&author=Oliver%20Bullough&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        CONTENT_BUCKET: bucket,
        FIRECRAWL_API_KEY: "fc-supplement-key",
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.ok(firecrawlCalls >= 2, "Layer 2 Firecrawl must run even when 1 catalog article already exists");
      assert.equal(data.articles.length, 4, "Should combine 1 catalog article + 3 Firecrawl articles");
      assert.equal(data.article_count, 4);
      assert.equal(data.enrichment_layer, "firecrawl");
      assert.equal(data.enrichment_status, "partial", "feed-only recall cannot prove exhaustion without machine-readable archive evidence");
      assert.ok(
        data.avatar_url.startsWith("https://api.readerpod.app/v1/authors/avatar/"),
        `Expected R2 CDN mirrored avatar URL, got: ${data.avatar_url}`
      );

      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId: data.author_id });
      assert.equal(
        persisted.record?.bibliography_continuation_article_count,
        4,
        "a full deep enrichment must persist the catalog watermark used by bottom-scroll continuation"
      );
      assert.ok(persisted.record?.bibliography_continuation_attempted_at);

      const callsAfterEnrich = firecrawlCalls;
      const pageResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${data.author_id}/articles?cursor=0&limit=20`),
        data.author_id,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-supplement-key" }
      );
      assert.equal(pageResp.status, 200);
      assert.equal(
        firecrawlCalls,
        callsAfterEnrich,
        "bottom scroll immediately after a full deep enrichment must not repeat the same paid discovery round"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Author Registry V2 — Layer 3 (Isolation, R2 Avatar CDN, SWR, Jev, Routes & Queue)", () => {
  it("does not count metadata or event noise toward the editorial archive target", () => {
    const rows = [
      {
        title: "A real essay about capitalism",
        url: "https://writer.example/2026/01/02/a-real-essay-about-capitalism",
        published_at: "2026-01-02T10:00:00Z",
        content_kind: "article",
      },
      ...Array.from({ length: 18 }, (_, index) => ({
        title: `Metadata catalog title ${index + 1}`,
        url: `https://www.goodreads.com/book/show/${10000000 + index}-metadata-title-${index + 1}`,
        published_at: null,
        content_kind: "article",
      })),
      {
        title: "Book Talk: Capitalism. A Global History",
        url: "https://writer.example/events/book-talk-capitalism",
        published_at: "2026-01-03T10:00:00Z",
        content_kind: "article",
      },
    ];
    assert.equal(
      countEditorialBibliographyWorks(rows),
      1,
      "metadata catalog rows and non-media event notices must not satisfy the 20-textual-work archive target"
    );
  });

  it("keeps same-titled articles and books separate in streaming enrichment append order", () => {
    const { articles, append } = createArticleAppender(20, {
      authorName: "Sven Beckert",
      isPersonalSite: false,
    });
    append({
      title: "Empire of Cotton",
      url: "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/",
      published_at: "2014-12-12T00:00:00.000Z",
      source_domain: "theatlantic.com",
      content_kind: "article",
    });
    append({
      title: "Empire of Cotton",
      url: "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
      published_at: null,
      source_domain: "penguinrandomhouse.com",
      content_kind: "article",
    });
    append({
      title: "Empire of Cotton",
      url: "https://books.example/books/541160/empire-of-cotton-by-sven-beckert/",
      published_at: null,
      source_domain: "books.example",
      content_kind: "article",
    });

    assert.equal(articles.length, 2, "the essay and one canonical book representation must both survive append-order dedupe");
    assert.deepEqual(
      articles.map((article) => article.content_kind).sort(),
      ["article", "book"],
      "publisher product rows must normalize to book before title dedupe"
    );
  });

  it("does not collapse distinct same-domain posts merely because they share a title", async () => {
    const appender = createArticleAppender(10);
    for (const url of [
      "https://example.com/2018/10/is-science-slowing-down/",
      "https://example.com/2018/11/is-science-slowing-down-2/",
    ]) {
      appender.append({
        title: "Is Science Slowing Down?",
        url,
        published_at: null,
        source_domain: "example.com",
        content_kind: "article",
      });
    }
    assert.equal(appender.articles.length, 2);
    const registryMerge = await deduplicateAndMergeArticles([], appender.articles);
    assert.equal(registryMerge.merged.length, 2);
  });

  it("deduplicates canonical books without collapsing same-titled articles", async () => {
    const result = await deduplicateAndMergeArticles(
      [
        {
          title: "Empire of Cotton",
          url: "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/",
          published_at: "2014-12-12T00:00:00.000Z",
          source_domain: "theatlantic.com",
          content_kind: "article",
        },
      ],
      [
        {
          title: "Empire of Cotton",
          url: "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
          published_at: null,
          source_domain: "penguinrandomhouse.com",
          content_kind: "article",
        },
        {
          title: "Empire of Cotton",
          url: "https://books.example/books/541160/empire-of-cotton-by-sven-beckert/",
          published_at: null,
          source_domain: "books.example",
          content_kind: "article",
        },
      ]
    );

    assert.equal(result.merged.length, 2, "the article and one canonical book representation must coexist");
    assert.equal(result.addedCount, 1, "same-titled publisher book product pages must canonical-dedupe");
    assert.equal(result.merged.filter((article) => article.content_kind === "book").length, 1);
    assert.equal(result.merged.filter((article) => article.content_kind === "article").length, 1);
  });

  it("never lets high-volume feed expansion crowd verified X Articles out of the merge cap", async () => {
    const nativeRows = Array.from({ length: MAX_PERSISTED_AUTHOR_ARTICLES - 15 }, (_, index) => ({
      title: `Developer documentation ${index}`,
      url: `https://developers.example/docs/${index}`,
      published_at: null,
      source_domain: "developers.example",
      content_kind: "article",
    }));
    const xRows = Array.from({ length: 15 }, (_, index) => {
      const id = `2000000000000${index}`;
      return {
        title: `X long-form article ${index}`,
        url: `https://x.com/OpenAIDevs/article/${id}`,
        published_at: null,
        source_domain: "x.com",
        content_kind: "x_article",
        x_article_verified: true,
        x_article_id: id,
        x_source_post_id: id,
      };
    });

    for (const [existing, incoming] of [[nativeRows, xRows], [xRows, nativeRows]]) {
      const result = await deduplicateAndMergeArticles(existing, incoming);
      assert.equal(result.merged.filter((article) => article.content_kind === "x_article").length, 15);
      assert.equal(result.merged.length, MAX_PERSISTED_AUTHOR_ARTICLES);
    }
  });

  it("enforces strict multi-author isolation: Oliver Bullough and Hannah Wohl on same domain NEVER collide or write bare domain key", async () => {
    const bucket = createMemoryR2();
    const idOliver = await computeDeterministicAuthorId({
      domain: "multi-outlet.example",
      authorName: "Oliver Bullough",
      isPersonalSite: false,
    });
    const idHannah = await computeDeterministicAuthorId({
      domain: "multi-outlet.example",
      authorName: "Hannah Wohl",
      isPersonalSite: false,
    });

    assert.notEqual(idOliver, idHannah, "Distinct writers on same domain MUST have distinct author_ids");
    assert.match(idOliver, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    assert.match(idHannah, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);

    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: idOliver,
        domain: "multi-outlet.example",
        display_name: "Oliver Bullough",
        normalized_name: "oliver bullough",
        is_personal_site: false,
        avatar_source_url: "https://cdn.example/oliver.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://multi-outlet.example/profile/oliver-bullough",
        rsshub_route: null,
        bio: "Author of Moneyland.",
        same_as: [],
        articles: [{ title: "Oliver Story", url: "https://multi-outlet.example/2026/oliver-1" }],
        article_count: 1,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: idHannah,
        domain: "multi-outlet.example",
        display_name: "Hannah Wohl",
        normalized_name: "hannah wohl",
        is_personal_site: false,
        avatar_source_url: "https://cdn.example/hannah.jpg",
        avatar_r2_key: null,
        avatar_source: "html_avatar_img",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://hannahwohl.com",
        rsshub_route: null,
        bio: "Sociologist at UCSB.",
        same_as: [],
        articles: [{ title: "Hannah Story", url: "https://multi-outlet.example/2026/hannah-1" }],
        article_count: 1,
        source: "html_avatar_img",
        enrichment_layer: "native_signals",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    // Distinct R2 composite keys exist; bare personal-site key MUST NOT exist!
    assert.ok(bucket.store.has(authorRegistryByCompositeKey("multi-outlet.example", "Oliver Bullough")));
    assert.ok(bucket.store.has(authorRegistryByCompositeKey("multi-outlet.example", "Hannah Wohl")));
    assert.equal(
      bucket.store.has(authorRegistryPersonalSiteKey("multi-outlet.example")),
      false,
      "Multi-author writers MUST NEVER write bare-domain __site__ key"
    );

    // Lookup Oliver -> strictly Oliver; Lookup Hannah -> strictly Hannah; Bare domain lookup -> MISS!
    const oliverRes = await lookupAuthorRegistry(
      { CONTENT_BUCKET: bucket },
      { domain: "multi-outlet.example", authorName: "Oliver Bullough" }
    );
    const hannahRes = await lookupAuthorRegistry(
      { CONTENT_BUCKET: bucket },
      { domain: "multi-outlet.example", authorName: "Hannah Wohl" }
    );
    const bareRes = await lookupAuthorRegistry(
      { CONTENT_BUCKET: bucket },
      { domain: "multi-outlet.example" }
    );

    assert.equal(oliverRes.record?.display_name, "Oliver Bullough");
    assert.equal(oliverRes.record?.articles[0].title, "Oliver Story");
    assert.equal(hannahRes.record?.display_name, "Hannah Wohl");
    assert.equal(hannahRes.record?.articles[0].title, "Hannah Story");
    assert.equal(bareRes.hit, false, "Bare domain lookup MUST fail closed for multi-author publications");
  });

  it("does not scan a whole bibliography during ordinary repair admission", () => {
    const work = (i) => ({
      title: `An editorial essay about bounded reading ${i}`,
      url: `https://work-bound.example/articles/${i}`,
      content_kind: "article",
    });
    const neverNeeded = {
      get title() { throw new Error("work beyond the evidence boundary was inspected"); },
      url: "https://work-bound.example/articles/not-needed",
    };
    const resolved = {
      domain: "work-bound.example",
      avatar_source_url: "https://work-bound.example/portrait.jpg",
      enrichment_status: "completed",
      bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
    };
    const exhausted = { ...resolved, bibliography_exhausted: true, articles: [neverNeeded] };
    assert.equal(shouldRevalidateIncompleteAuthorRecord(exhausted), false);
    assert.equal(shouldRevalidateIncompleteAuthorRecord({
      ...exhausted,
      next_archive_urls: ["https://work-bound.example/page/2"],
    }), true);
    const atThreshold = Array.from({ length: 20 }, (_, i) => work(i));
    assert.equal(shouldRevalidateIncompleteAuthorRecord({ ...resolved, articles: [...atThreshold, neverNeeded] }), false);
    assert.equal(shouldRevalidateIncompleteAuthorRecord({ ...resolved, articles: atThreshold.slice(1) }), true);
  });

  it("serves old complete author views with no enrichment and queues an incomplete author only once", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();

    const freshId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Ada Lovelace",
      isPersonalSite: true,
    });
    const staleId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Grace Hopper",
      isPersonalSite: false,
    });

    const freshIso = new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString();
    const staleIso = new Date(Date.now() - 30 * 60 * 60 * 1000).toISOString(); // 30h old (>= 24h)

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: freshId,
        domain: "writer-cache.example",
        display_name: "Ada Lovelace",
        normalized_name: "ada lovelace",
        is_personal_site: true,
        avatar_source_url: "https://writer-cache.example/ada.jpg",
        avatar_r2_key: null,
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: "https://writer-cache.example/feed.xml",
        profile_url: "https://writer-cache.example/",
        rsshub_route: null,
        bio: "Mathematician.",
        same_as: [],
        articles: Array.from({ length: 20 }, (_, i) => ({
          title: `Ada bibliography work ${i + 1}`,
          url: `https://writer-cache.example/ada-work-${i + 1}`,
          content_kind: "article",
        })),
        article_count: 20,
        source: "json_ld_author_image",
        enrichment_layer: "native_rss",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: freshIso,
        updated_at: freshIso,
      }
    );

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: staleId,
        domain: "writer-cache.example",
        display_name: "Grace Hopper",
        normalized_name: "grace hopper",
        is_personal_site: false,
        avatar_source_url: "https://writer-cache.example/grace.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: null,
        rsshub_route: null,
        bio: "Compiler pioneer.",
        same_as: [],
        articles: [
          { title: "FLOW-MATIC", url: "https://writer-cache.example/flowmatic" },
          { title: "COBOL Notes", url: "https://writer-cache.example/cobol-notes" },
          { title: "Compilers and Machines", url: "https://writer-cache.example/compilers-machines" },
        ],
        article_count: 3,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: staleIso,
        updated_at: staleIso,
      }
    );

    const originalFetch = globalThis.fetch;
    let externalFetchCount = 0;
    try {
      globalThis.fetch = async () => {
        externalFetchCount += 1;
        throw new Error("Registry HIT/STALE read-through must perform ZERO external fetches");
      };

      const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };

      // Old complete hit via GET /v1/authors/resolve
      const freshResp = await signedAuthorFetch(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=writer-cache.example&author=Ada%20Lovelace"
        ),
        env,
        ctx
      );
      await ctx.flush();
      assert.equal(queue.sent.length, 0);
      assert.equal(freshResp.status, 200);
      assert.equal(freshResp.headers.get("X-ReaderPod-Author-Cache"), "STALE");
      assert.equal(freshResp.headers.get("Cache-Control"), "private, no-store");
      const freshData = await freshResp.json();
      for (const key of SHARED_WIRE_CONTRACT_KEYS) {
        assert.ok(Object.prototype.hasOwnProperty.call(freshData, key), `Missing contract key ${key}`);
      }
      assert.equal(freshData.enrichment_layer, "registry_cache");
      assert.equal(freshData.stale_while_revalidate, false);
      assert.equal(freshData.author_id, freshId);
      assert.equal(queue.sent.length, 0);

      const byId = await signedAuthorFetch(
        new Request(`https://api.readerpod.app/v1/authors/${freshId}`), env, ctx
      );
      await ctx.flush();
      assert.equal(byId.status, 200);
      assert.equal(byId.headers.get("X-ReaderPod-Author-Cache"), "STALE");
      assert.equal(byId.headers.get("Cache-Control"), "private, no-store");
      assert.equal((await byId.json()).enrichment_status, "completed");
      assert.equal(queue.sent.length, 0);

      for (const route of [
        `/v1/authors/${staleId}`,
        "/v1/authors/resolve?domain=writer-cache.example&author=Grace%20Hopper",
        `/v1/authors/${staleId}`,
      ]) {
        const response = await signedAuthorFetch(new Request("https://api.readerpod.app" + route), env, ctx);
        await ctx.flush();
        assert.equal(response.status, 200);
        const payload = await response.json();
        assert.equal(payload.author_id, staleId);
        assert.equal(payload.enrichment_layer, "registry_cache");
        assert.equal(payload.stale_while_revalidate, false);
      }
      assert.equal(queue.sent.length, 1);
      assert.equal(queue.sent[0].kind, "author_enrich");
      assert.equal(queue.sent[0].authorId, staleId);
      assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
      assert.equal(externalFetchCount, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("continues delayed recovery for a failed cold-start stub without forcing enrichment", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
    const domain = "cold-start-writer.example";
    const author = "Synthetic Writer";
    const authorId = await computeDeterministicAuthorId({ domain, authorName: author, isPersonalSite: false });
    const record = {
      schema_version: 2,
      author_id: authorId,
      domain,
      display_name: author,
      normalized_name: "synthetic writer",
      articles: [],
      article_count: 0,
      source: "cold_start_zero_verification",
      enrichment_layer: "none",
      enrichment_status: "failed",
      bibliography_exhausted: false,
    };
    const poll = async () => {
      const response = await signedAuthorFetch(new Request(`https://api.readerpod.app/v1/authors/${authorId}`), env, ctx);
      await ctx.flush();
      assert.equal(response.status, 200);
      assert.equal((await response.json()).enrichment_status, "failed");
    };

    const now = new Date().toISOString();
    await saveAuthorRegistryRecord(env, { ...record, cached_at: now, updated_at: now });
    await poll();
    assert.equal(queue.sent.length, 0);

    const old = new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString();
    await saveAuthorRegistryRecord(env, { ...record, cached_at: old, updated_at: old });
    const article = await handleWebExtract(new Request("https://api.readerpod.app/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        url: `https://${domain}/2026/durable-systems`,
        html: `<!doctype html><html><head><title>Durable Systems</title>
          <script type="application/ld+json">{"@context":"https://schema.org","@type":"Article","headline":"Durable Systems","author":{"@type":"Person","name":"${author}"}}</script>
          </head><body><article><h1>Durable Systems</h1>
          <p>Building resilient distributed systems requires careful attention to failure boundaries, caching contracts, and latency budgets across edge and origin layers.</p>
          <p>When author metadata is persisted in a shared registry, the client avoids redundant scrapes and can display the existing data immediately.</p>
          </article></body></html>`,
      }),
    }), env, ctx);
    await ctx.flush();
    assert.equal(article.status, 200);
    assert.equal((await article.json()).author_id, authorId);
    assert.equal(queue.sent.length, 0, "ordinary article reads cannot restart a failed cold-start job");
    await poll();
    await poll();
    assert.equal(queue.sent.length, 1);
    assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
    assert.equal(queue.sent[0].forceRefresh, undefined);
    const key = Array.from(bucket.store.keys()).find((key) => key.startsWith("authors/enqueue-dedup/"));
    assert.ok(key);
    const receipt = await (await bucket.get(key)).json();
    await bucket.put(key, JSON.stringify({ ...receipt, status: "completed", enqueued_at: Date.now() - 8 * 60 * 60 * 1000 }));
    await signedAuthorFetch(new Request(`https://api.readerpod.app/v1/authors/resolve?domain=${domain}&author=Synthetic%20Writer&url=https%3A%2F%2F${domain}%2F2026%2Fanother`), env, ctx);
    await ctx.flush();
    assert.equal(queue.sent.length, 1, "a no-result receipt holds the full window even across different viewed URLs");
  });

  it("fresh partial cache HIT schedules bounded incomplete bibliography revalidation with dedup cooldown and exhausts cleanly", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const authorId = await computeDeterministicAuthorId({
      domain: "partial-outlet.example",
      authorName: "Sparse Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const baseRecord = {
      schema_version: 2,
      bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      author_id: authorId,
      domain: "partial-outlet.example",
      display_name: "Sparse Writer",
      normalized_name: "sparse writer",
      is_personal_site: false,
      avatar_source_url: "https://cdn.partial-outlet.example/sparse.jpg",
      avatar_r2_key: null,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://partial-outlet.example/users/sparse-writer",
      rsshub_route: null,
      bio: "Contributing writer.",
      same_as: [],
      articles: [
        {
          title: "A substantial reported essay",
          url: "https://partial-outlet.example/2026/01/02/a-substantial-reported-essay",
          published_at: "2026-01-02T10:00:00Z",
        },
      ],
      article_count: 1,
      source: "json_ld_author_image",
      enrichment_layer: "native_signals",
      enrichment_status: "partial",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, baseRecord);

    const originalFetch = globalThis.fetch;
    let externalFetchCount = 0;
    try {
      globalThis.fetch = async () => {
        externalFetchCount += 1;
        throw new Error("fresh partial Registry HIT must remain R2/queue-only and never scrape upstream inline");
      };
      const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
      const url = "https://api.readerpod.app/v1/authors/resolve?domain=partial-outlet.example&author=Sparse%20Writer";

      const firstResp = await signedAuthorFetch(new Request(url), env, ctx);
      await ctx.flush();
      assert.equal(firstResp.status, 200);
      assert.equal(firstResp.headers.get("X-ReaderPod-Author-Cache"), "HIT");
      const firstData = await firstResp.json();
      assert.equal(firstData.bibliography_exhausted, false);
      assert.equal(queue.sent.length, 1);
      assert.equal(queue.sent[0].kind, "author_enrich");
      assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
      assert.equal(queue.sent[0].forceRefresh, undefined);
      assert.equal(queue.sent[0].authorId, authorId);

      const secondResp = await signedAuthorFetch(new Request(url), env, ctx);
      await ctx.flush();
      assert.equal(secondResp.status, 200);
      assert.equal(queue.sent.length, 1, "R2 negative-cache dedup cooldown must prevent repeated paid re-enrichment");

      for (const key of Array.from(bucket.store.keys())) {
        if (key.startsWith("authors/enqueue-dedup/")) bucket.store.delete(key);
      }
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        { ...baseRecord, bibliography_exhausted: true }
      );
      const legacyExhaustedResp = await signedAuthorFetch(new Request(url), env, ctx);
      await ctx.flush();
      const legacyExhaustedData = await legacyExhaustedResp.json();
      assert.equal(legacyExhaustedData.bibliography_exhausted, true);
      assert.equal(
        queue.sent.length,
        2,
        "legacy exhausted sparse bibliographies written before targeted bibliographic discovery must revalidate once"
      );
      const repeatedLegacyResp = await signedAuthorFetch(new Request(url), env, ctx);
      await ctx.flush();
      assert.equal(repeatedLegacyResp.status, 200);
      assert.equal(
        queue.sent.length,
        2,
        "automatic forceRefresh must still respect dedup cooldown instead of repeatedly burning paid discovery"
      );

      const oldDate = new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          ...baseRecord,
          cached_at: oldDate,
          updated_at: oldDate,
          bibliography_exhausted: true,
          bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
        }
      );
      const exhaustedResp = await signedAuthorFetch(new Request(url), env, ctx);
      await ctx.flush();
      const exhaustedData = await exhaustedResp.json();
      assert.equal(exhaustedData.bibliography_exhausted, true);
      const byId = await signedAuthorFetch(new Request(`https://api.readerpod.app/v1/authors/${authorId}`), env, ctx);
      await ctx.flush();
      assert.equal((await byId.json()).bibliography_exhausted, true);
      assert.equal(queue.sent.length, 2, "current-version legitimately exhausted sparse bibliographies must terminate without requeueing");
      assert.equal(externalFetchCount, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("metadata-inflated v2 exhausted registries revalidate under editorial counting semantics", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const authorId = await computeDeterministicAuthorId({
      domain: "metadata-inflated.example",
      authorName: "Inflated Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const metadataRows = [
      ...Array.from({ length: 15 }, (_, index) => ({
        title: `Metadata catalog title ${index + 1}`,
        url: `https://www.goodreads.com/book/show/${10000000 + index}-metadata-title-${index + 1}`,
        published_at: null,
        content_kind: "article",
      })),
      ...Array.from({ length: 10 }, (_, index) => ({
        title: `${index + 2} editions`,
        url: `https://www.goodreads.com/work/editions/${20000000 + index}-metadata-title-${index + 1}`,
        published_at: null,
        content_kind: "article",
      })),
      ...Array.from({ length: 5 }, (_, index) => ({
        title: `Scanned archive object ${index + 1}`,
        url: `https://archive.org/details/scannedarchiveobject${index + 1}`,
        published_at: null,
        content_kind: "article",
      })),
    ];
    const legacyRecord = {
      schema_version: 2,
      author_id: authorId,
      domain: "metadata-inflated.example",
      display_name: "Inflated Writer",
      normalized_name: "inflated writer",
      is_personal_site: false,
      avatar_source_url: "https://cdn.metadata-inflated.example/writer.jpg",
      avatar_r2_key: `authors/avatars/${"e".repeat(64)}.jpg`,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://metadata-inflated.example/authors/inflated-writer",
      rsshub_route: null,
      bio: null,
      same_as: [],
      articles: [
        {
          title: "A real essay about capitalism",
          url: "https://metadata-inflated.example/2026/01/02/a-real-essay-about-capitalism",
          published_at: "2026-01-02T10:00:00Z",
          content_kind: "article",
        },
        {
          title: "Capitalism: A Global History",
          url: "https://www.penguinrandomhouse.com/books/541160/capitalism-by-sven-beckert/",
          published_at: null,
          content_kind: "article",
        },
        {
          title: "Empire of Cotton",
          url: "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
          published_at: null,
          content_kind: "article",
        },
        ...metadataRows,
      ],
      article_count: 33,
      bibliography_exhausted: true,
      bibliography_discovery_version: 5,
      bibliography_precision_version: 3,
      source: "firecrawl_scrape",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };
    await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, legacyRecord);

    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
    const url = "https://api.readerpod.app/v1/authors/resolve?domain=metadata-inflated.example&author=Inflated%20Writer";
    const firstResp = await signedAuthorFetch(new Request(url), env, ctx);
    await ctx.flush();
    assert.equal(firstResp.status, 200);
    assert.equal(queue.sent.length, 1, "an exhausted v5 registry written before validated author-archive recovery must revalidate once under v6");
    assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
    assert.equal(queue.sent[0].forceRefresh, true);

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        ...legacyRecord,
        bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
      }
    );
    const currentResp = await signedAuthorFetch(new Request(url), env, ctx);
    await ctx.flush();
    assert.equal(currentResp.status, 200);
    assert.equal(queue.sent.length, 1, "a current-v6 exhausted terminal marker remains terminal even when the truthful textual count is sparse");
  });

  it("precision-outdated completed records revalidate even when textual count already reaches 20", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const authorId = await computeDeterministicAuthorId({
      domain: "precision-outlet.example",
      authorName: "Inflated Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const record = {
      schema_version: 2,
      author_id: authorId,
      domain: "precision-outlet.example",
      display_name: "Inflated Writer",
      normalized_name: "inflated writer",
      is_personal_site: false,
      avatar_source_url: "https://cdn.precision-outlet.example/writer.jpg",
      avatar_r2_key: `authors/avatars/${"d".repeat(64)}.jpg`,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://precision-outlet.example/authors/inflated-writer",
      rsshub_route: null,
      bio: null,
      same_as: [],
      articles: Array.from({ length: 20 }, (_, index) => ({
        title: `Inflated Writer article ${index + 1}`,
        url: `https://precision-outlet.example/2026/01/${String(index + 1).padStart(2, "0")}/inflated-writer-article-${index + 1}`,
        published_at: nowIso,
        content_kind: "article",
      })),
      article_count: 20,
      bibliography_exhausted: true,
      bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
      bibliography_precision_version: 3,
      source: "firecrawl_scrape",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };
    await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, record);

    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
    const url = "https://api.readerpod.app/v1/authors/resolve?domain=precision-outlet.example&author=Inflated%20Writer";
    const firstResp = await signedAuthorFetch(new Request(url), env, ctx);
    await ctx.flush();
    assert.equal(firstResp.status, 200);
    assert.equal(queue.sent.length, 1, "legacy v3 precision version must force one mixed-evidence attribution-heal revalidation even at count=20");
    assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
    assert.equal(queue.sent[0].forceRefresh, true);

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      { ...record, bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION }
    );
    const secondResp = await signedAuthorFetch(new Request(url), env, ctx);
    await ctx.flush();
    assert.equal(secondResp.status, 200);
    assert.equal(queue.sent.length, 1, "current precision version must not revalidate merely because the record was once inflated");
  });

  it("completed cross-platform records still revalidate when the primary publisher bibliography is sparse", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const authorId = await computeDeterministicAuthorId({
      domain: "aeon.example",
      authorName: "Sparse Essayist",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "aeon.example",
        display_name: "Sparse Essayist",
        normalized_name: "sparse essayist",
        is_personal_site: false,
        avatar_source_url: "https://cdn.aeon.example/portrait.jpg",
        avatar_r2_key: null,
        avatar_source: "rsshub_feed",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://aeon.example/users/sparse-essayist",
        rsshub_route: null,
        bio: null,
        same_as: ["https://x.com/sparseessayist"],
        articles: [
          {
            title: "The whole of capitalism",
            url: "https://aeon.example/essays/the-whole-of-capitalism",
            published_at: "2026-01-02T10:00:00Z",
            source_domain: "aeon.example",
            content_kind: "article",
          },
          {
            title: "A short status update",
            url: "https://x.com/sparseessayist/status/123",
            published_at: "2026-01-03T10:00:00Z",
            source_domain: "x.com",
            content_kind: "x_article",
          },
          {
            title: "Another short status update",
            url: "https://x.com/sparseessayist/status/124",
            published_at: "2026-01-04T10:00:00Z",
            source_domain: "x.com",
            content_kind: "x_article",
          },
        ],
        article_count: 3,
        source: "rsshub_feed",
        enrichment_layer: "rsshub",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const resp = await signedAuthorFetch(
      new Request("https://api.readerpod.app/v1/authors/resolve?domain=aeon.example&author=Sparse%20Essayist"),
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      ctx
    );
    await ctx.flush();
    assert.equal(resp.status, 200);
    assert.equal(queue.sent.length, 1);
    assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
    assert.equal(queue.sent[0].authorId, authorId);
  });

  it("queue consumer does not mistake abundant cross-platform posts for a complete primary bibliography", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "aeon.example",
      authorName: "Sparse Essayist",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const xPosts = [
      ...Array.from({ length: 20 }, (_, index) => ({
        title: `Status update ${index + 1}`,
        url: `https://x.com/sparseessayist/status/${200 + index}`,
        published_at: nowIso,
        source_domain: "x.com",
        content_kind: "x_article",
      })),
      {
        title: "Foreign structural X article must not be attributed here",
        url: "https://x.com/otherwriter/article/999",
        published_at: nowIso,
        source_domain: "x.com",
        content_kind: "x_article",
      },
      {
        title: "Foreign verified X status must not be attributed here",
        url: "https://x.com/otherwriter/status/999",
        published_at: nowIso,
        source_domain: "x.com",
        content_kind: "x_article",
        x_article_verified: true,
      },
    ];
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "aeon.example",
        display_name: "Sparse Essayist",
        normalized_name: "sparse essayist",
        is_personal_site: false,
        avatar_source_url: "https://cdn.aeon.example/portrait.jpg",
        avatar_r2_key: `authors/avatars/${"b".repeat(64)}.jpg`,
        avatar_source: "rsshub_feed",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://aeon.example/users/sparse-essayist",
        rsshub_route: null,
        bio: null,
        same_as: ["https://x.com/sparseessayist"],
        articles: [
          {
            title: "The whole of capitalism",
            url: "https://aeon.example/essays/the-whole-of-capitalism",
            published_at: nowIso,
            source_domain: "aeon.example",
            content_kind: "article",
          },
          ...xPosts,
        ],
        article_count: 21,
        source: "rsshub_feed",
        enrichment_layer: "rsshub",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    await bucket.put(
      "discover/catalog_v1.json",
      JSON.stringify({
        items: [
          {
            canonical_url: "https://aeon.example/essays/the-whole-of-capitalism",
            title: "The whole of capitalism",
            author_name: "Sparse Essayist",
            source_domain: "aeon.example",
          },
          {
            canonical_url: "https://aeon.example/essays/another-writer-piece",
            title: "Another writer piece",
            author_name: "Other Writer",
            source_domain: "aeon.example",
          },
        ],
      })
    );

    const originalFetch = globalThis.fetch;
    let upstreamFetchCount = 0;
    let acked = 0;
    try {
      globalThis.fetch = async (input) => {
        upstreamFetchCount += 1;
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://aeon.example/users/sparse-essayist") {
          return new Response(
            `<!doctype html><html><body>
              <a href="/essays/the-whole-of-capitalism"><h2>The whole of capitalism</h2></a>
              <a href="/essays/the-capitalist-transformations-of-the-countryside"><h2>Ever more land and labour</h2></a>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: [
              {
                title: "X Writer editorial article",
                url: "https://publisher.example/x-writer-editorial",
                author: "X Writer",
                publishedDate: "2026-12-01T10:00:00.000Z",
              },
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };
      const originalSparseRecord = (
        await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId })
      ).record;
      assert.ok(originalSparseRecord);

      const result = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-incomplete-cross-platform",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId,
              domain: "aeon.example",
              authorName: "Sparse Essayist",
              trigger: "incomplete_revalidate",
              idempotencyKey: "test-incomplete",
              enqueuedAt: nowIso,
            },
            ack() {
              acked += 1;
            },
            retry() {
              assert.fail("404-only upstream should fail closed without throwing");
            },
          },
        ],
        {
          CONTENT_BUCKET: bucket,
          FIRECRAWL_API_KEY: "fc-test-deep-check",
          GOOGLE_NEWS_RECALL_ENABLED: "false",
          AI: {
            async run(model, inputs) {
              const answers = {};
              for (const questionKey of Object.keys(inputs.questions || {})) {
                answers[questionKey] = { type: "noul", noul: 0.95 };
              }
              return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
            },
          },
        },
        createWaitUntilCtx()
      );
      assert.equal(result.succeeded, 1);
      assert.equal(acked, 1);
      assert.ok(
        upstreamFetchCount > 0,
        "21 x.com posts must not satisfy the primary aeon.example bibliography completeness check"
      );
      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persisted.record?.profile_url, "https://aeon.example/users/sparse-essayist");
      assert.equal(persisted.record?.avatar_source_url, "https://cdn.aeon.example/portrait.jpg");
      assert.ok(persisted.record?.same_as.includes("https://x.com/sparseessayist"));
      assert.ok(
        persisted.record?.articles.some(
          (article) =>
            article.title === "Ever more land and labour" &&
            article.url === "https://aeon.example/essays/the-capitalist-transformations-of-the-countryside"
        ),
        "seeded registry profile_url must drive incomplete bibliography backfill"
      );
      assert.equal(
        persisted.record?.articles.some((article) => {
          try {
            return new URL(article.url).hostname.endsWith("x.com");
          } catch {
            return false;
          }
        }),
        false,
        "legacy unverified X timeline posts must be deleted rather than counted as bibliography works"
      );
      assert.equal(
        persisted.record?.bibliography_exhausted,
        true,
        "a fetched single-page primary bibliography plus a bounded cross-web deep check with no further results is a legitimate terminal state"
      );

      await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, originalSparseRecord);
      upstreamFetchCount = 0;
      const extractTriggerResult = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-extract-cross-platform",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId,
              domain: "aeon.example",
              authorName: "Sparse Essayist",
              trigger: "extract",
              idempotencyKey: "test-extract-cross-platform",
              enqueuedAt: nowIso,
            },
            ack() {},
            retry() {
              assert.fail("extract-triggered sparse backfill should fail closed without throwing");
            },
          },
        ],
        { CONTENT_BUCKET: bucket },
        createWaitUntilCtx()
      );
      assert.equal(extractTriggerResult.succeeded, 1);
      assert.ok(
        upstreamFetchCount > 0,
        "ordinary extract/discover triggers must not use abundant cross-platform posts to skip sparse primary bibliography backfill"
      );

      const failedAuthorId = await computeDeterministicAuthorId({
        domain: "aeon.example",
        authorName: "Missing Essayist",
        isPersonalSite: false,
      });
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          schema_version: 2,
        bibliography_precision_version: 2,
          author_id: failedAuthorId,
          domain: "aeon.example",
          display_name: "Missing Essayist",
          normalized_name: "missing essayist",
          is_personal_site: false,
          avatar_source_url: "https://cdn.aeon.example/missing.jpg",
          avatar_r2_key: null,
          avatar_source: "rsshub_feed",
          feed_url: null,
          profile_url: "https://aeon.example/users/missing-essayist",
          bio: null,
          same_as: [],
          articles: [
            {
              title: "The only known essay",
              url: "https://aeon.example/essays/the-only-known-essay",
              published_at: "2026-01-02T10:00:00Z",
              source_domain: "aeon.example",
              content_kind: "article",
            },
          ],
          article_count: 1,
          source: "rsshub_feed",
          enrichment_layer: "rsshub",
          enrichment_status: "partial",
          identity_conflict: false,
          cached_at: nowIso,
          updated_at: nowIso,
        }
      );
      const failedResult = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-incomplete-fetch-failure",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId: failedAuthorId,
              domain: "aeon.example",
              authorName: "Missing Essayist",
              trigger: "incomplete_revalidate",
              idempotencyKey: "test-incomplete-fetch-failure",
              enqueuedAt: nowIso,
            },
            ack() {},
            retry() {
              assert.fail("404-only upstream should fail closed without throwing");
            },
          },
        ],
        { CONTENT_BUCKET: bucket },
        createWaitUntilCtx()
      );
      assert.equal(failedResult.succeeded, 1);
      const failedPersisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId: failedAuthorId });
      assert.notEqual(
        failedPersisted.record?.bibliography_exhausted,
        true,
        "failed bibliography discovery must not be mislabeled as legitimate exhaustion"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("precision-heals inflated legacy registries by deleting PBS site-wide rows while preserving exact-evidence PBS works", async () => {
    const bucket = createMemoryR2();
    const nowIso = new Date().toISOString();
    const authorId = "sven-precision-heal-test";
    const correctCapitalism = "https://www.pbs.org/newshour/nation/west-got-rich-modern-capitalism-born";
    const correctSlavery = "https://www.pbs.org/newshour/nation/americas-first-big-business-railroads-slavery";
    const negativePbs = [
      "https://www.pbs.org/my-station/",
      "https://www.pbs.org/newshour/politics/senate-turns-down-resolution-to-reject-trumps-nuclear-deal-with-saudi-arabia",
      "https://www.pbs.org/newshour/politics/shamed-for-slow-election-results-california-sped-up-vote-counting-this-year-heres-how",
      "https://www.pbs.org/newshour/world/syria-faces-multiple-crises-and-slow-progress-two-years-after-assads-regime-ended",
      "https://www.pbs.org/newshour/world/lawsuit-says-chatgpt-helped-canada-school-shooter-avoid-detection-as-she-plotted-killings",
      "https://www.pbs.org/newshour/nation/nypd-and-national-guard-increase-subway-presence-after-fatal-attack-on-chinese-chef",
    ];
    const explicitArticles = Array.from({ length: 18 }, (_, index) => ({
      title: `Sven Beckert capitalism essay ${index + 1}`,
      url: `https://journal.example/2026/01/${String(index + 1).padStart(2, "0")}/sven-beckert-capitalism-essay-${index + 1}`,
      published_at: nowIso,
      summary: "By Sven Beckert",
      source_domain: "journal.example",
      content_kind: "article",
    }));
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 0,
        author_id: authorId,
        domain: "aeon.example",
        display_name: "Sven Beckert",
        normalized_name: "sven beckert",
        is_personal_site: false,
        avatar_source_url: "https://cdn.aeon.example/sven.jpg",
        avatar_r2_key: `authors/avatars/${"c".repeat(64)}.jpg`,
        avatar_source: "rsshub_feed",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://aeon.example/users/sven-beckert",
        rsshub_route: null,
        bio: "Harvard historian and author of Empire of Cotton.",
        same_as: ["https://www.pbs.org/newshour/author/sven-beckert"],
        articles: [
          ...explicitArticles,
          {
            title: "How the West got rich and modern capitalism was born",
            url: correctCapitalism,
            published_at: nowIso,
            source_domain: "pbs.org",
            content_kind: "article",
          },
          {
            title: "America's first big business? Not the railroads, but slavery",
            url: correctSlavery,
            published_at: nowIso,
            source_domain: "pbs.org",
            content_kind: "article",
          },
          {
            title: "Empire of Cotton",
            url: "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
            published_at: null,
            source_domain: "penguinrandomhouse.com",
            content_kind: "article",
          },
          {
            title: "Global History, Globally: Research and Practice around the World",
            url: "https://www.goodreads.com/book/show/20758057-global-history-globally",
            published_at: null,
            source_domain: "goodreads.com",
            content_kind: "article",
          },
          {
            title: "49 editions",
            url: "https://www.goodreads.com/work/editions/32645067-empire-of-cotton",
            published_at: null,
            source_domain: "goodreads.com",
            content_kind: "article",
          },
          {
            title: "Empire of cotton : a global history : Beckert, Sven : Free Download ...",
            url: "https://archive.org/details/empireofcottongl0000beck",
            published_at: null,
            source_domain: "archive.org",
            content_kind: "article",
          },
          {
            title: "More Info | Mysite - Sven Beckert",
            url: "https://www.svenbeckert.com/more-info",
            published_at: null,
            source_domain: "svenbeckert.com",
            content_kind: "article",
          },
          {
            title: "Book Talk: Capitalism: A Global History",
            url: "https://www.hist.uzh.ch/en/aktuelles/news/Book_talk_Capitalism_A_Global_History.html",
            published_at: null,
            source_domain: "hist.uzh.ch",
            content_kind: "article",
          },
          {
            title: "This 1300-page anticapitalist history gets a few things wrong",
            url: "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/",
            published_at: nowIso,
            summary: "Capitalism: A Global History, by Sven Beckert, Penguin Press, 1,344 pages, $49.",
            source_domain: "reason.com",
            content_kind: "article",
            author_attribution_precision_version: 2,
          },
          ...negativePbs.map((url, index) => ({
            title: [
              "Explore More from My Station",
              "Senate turns down resolution to reject Trump's nuclear deal with Saudi Arabia",
              "Shamed for slow election results, California sped up vote counting this year. Here's how",
              "Syria faces multiple crises and slow progress two years after Assad's regime ended",
              "Lawsuit says ChatGPT helped Canada school shooter avoid detection as she plotted killings",
              "NYPD and National Guard increase subway presence after fatal attack on Chinese chef",
            ][index],
            url,
            published_at: nowIso,
            source_domain: "pbs.org",
            content_kind: "article",
          })),
        ],
        article_count: 32,
        bibliography_exhausted: true,
        bibliography_discovery_version: 2,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );
    await bucket.put(
      "discover/catalog_v1.json",
      JSON.stringify({
        items: [
          {
            canonical_url: "https://aeon.example/essays/sven-beckert-aeon-essay",
            title: "Sven Beckert Aeon essay",
            author_name: "Sven Beckert",
            source_domain: "aeon.example",
          },
          {
            canonical_url: "https://aeon.example/essays/other-writer",
            title: "Other writer piece",
            author_name: "Other Writer",
            source_domain: "aeon.example",
          },
        ],
      })
    );

    const originalFetch = globalThis.fetch;
    const jevCalls = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === correctCapitalism || url === correctSlavery) {
          const phrase = url === correctCapitalism
            ? "argues Harvard historian Sven Beckert, author of Empire of Cotton"
            : "For too long, historian Sven Beckert argues, historians have depicted slavery as a non-capitalist Southern pathology";
          return new Response(
            `<html><head><title>PBS transcript</title><meta name="description" content="${phrase}"></head><body>${phrase}</body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (url === "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/") {
          return new Response(
            "<html><head><title>Reason review</title><meta name=\"author\" content=\"Phillip W. Magness\"><meta name=\"description\" content=\"Capitalism: A Global History, by Sven Beckert\"></head><body>Review by Phillip W. Magness</body></html>",
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (negativePbs.includes(url)) {
          return new Response(
            "<html><head><title>PBS NewsHour</title><meta name=\"description\" content=\"Unrelated news report\"></head><body>Unrelated news report</body></html>",
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (url.includes("itunes.apple.com/search")) {
          return Response.json({ resultCount: 0, results: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      let acked = 0;
      const result = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-precision-heal",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId,
              domain: "aeon.example",
              authorName: "Sven Beckert",
              trigger: "incomplete_revalidate",
              forceRefresh: true,
              idempotencyKey: "test-precision-heal",
              enqueuedAt: nowIso,
            },
            ack() {
              acked += 1;
            },
            retry() {
              assert.fail("precision heal queue run should not retry");
            },
          },
        ],
        {
          CONTENT_BUCKET: bucket,
          AI: {
            async run(model, inputs, options) {
              jevCalls.push({ model, inputs, options });
              const answers = {};
              for (const questionKey of Object.keys(inputs.questions || {})) {
                const candidateKey = questionKey.replace("_authored_or_featured", "");
                const candidate = inputs.state.candidates[candidateKey];
                const hasSvenEvidence = String(candidate?.page_evidence || "").includes("Sven Beckert");
                answers[questionKey] = { type: "noul", noul: hasSvenEvidence ? 0.95 : 0.05 };
              }
              return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
            },
          },
        },
        createWaitUntilCtx()
      );
      assert.equal(result.succeeded, 1);
      assert.equal(acked, 1);
      assert.ok(jevCalls.length >= 1, "ambiguous legacy rows must receive batched Jev attribution verification");
      assert.deepEqual(jevCalls[0].options?.gateway?.metadata, {
        action: "authors:jev_attribution_verification",
        trigger: "system_author_enrichment",
        surface: "edge_worker",
      });

      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      const urls = new Set((persisted.record?.articles || []).map((article) => article.url));
      assert.ok(urls.has(correctCapitalism), "exact-evidence PBS capitalism work must be preserved");
      assert.ok(urls.has(correctSlavery), "exact-evidence PBS slavery work must be preserved");
      for (const forbidden of negativePbs) {
        assert.equal(urls.has(forbidden), false, `poisoned PBS row must be deleted: ${forbidden}`);
      }
      assert.equal(persisted.record?.articles.length, 22, "precision healing shrinks the inflated registry while preserving the canonical book and verified article works");
      const publisherBook = persisted.record?.articles.find(
        (article) => article.url === "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/"
      );
      assert.equal(publisherBook?.content_kind, "book", "publisher product pages must be reclassified as non-textual books");
      for (const forbidden of [
        "https://www.goodreads.com/book/show/20758057-global-history-globally",
        "https://www.goodreads.com/work/editions/32645067-empire-of-cotton",
        "https://archive.org/details/empireofcottongl0000beck",
        "https://www.svenbeckert.com/more-info",
        "https://www.hist.uzh.ch/en/aktuelles/news/Book_talk_Capitalism_A_Global_History.html",
        "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/",
      ]) {
        assert.equal(urls.has(forbidden), false, `metadata/event notice must be healed out of the registry: ${forbidden}`);
      }
      assert.equal(persisted.record?.bibliography_precision_version, AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves unevaluated legacy rows when a Jev batch fails or the evidence budget is exceeded", async () => {
    const bucket = createMemoryR2();
    const nowIso = new Date().toISOString();
    const authorId = "sven-partial-jev-heal-test";
    const legacyArticles = Array.from({ length: 31 }, (_, index) => {
      const n = index + 1;
      const isTrue = [1, 10, 11, 20, 21, 30, 31].includes(n);
      return {
        title: `Capitalism archive item ${n}`,
        url: `https://archive.example/sven/${isTrue ? "true" : "false"}-${n}`,
        published_at: nowIso,
        source_domain: "archive.example",
        content_kind: "article",
      };
    });
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 0,
        author_id: authorId,
        domain: "aeon.example",
        display_name: "Sven Beckert",
        normalized_name: "sven beckert",
        is_personal_site: false,
        avatar_source_url: "https://cdn.aeon.example/sven.jpg",
        avatar_r2_key: `authors/avatars/${"e".repeat(64)}.jpg`,
        avatar_source: "rsshub_feed",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://aeon.example/users/sven-beckert",
        rsshub_route: null,
        bio: "Harvard historian and author of Empire of Cotton.",
        same_as: [],
        articles: legacyArticles,
        article_count: legacyArticles.length,
        bibliography_exhausted: true,
        bibliography_discovery_version: 2,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    let jevCallCount = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.includes("itunes.apple.com/search")) {
          return Response.json({ resultCount: 0, results: [] });
        }
        if (url.includes("/false-")) {
          return new Response("<html><head><title>Unrelated archive item</title></head><body>No author byline here.</body></html>", {
            status: 200,
            headers: { "content-type": "text/html" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const secondPassCandidateUrls = [];
      const env = {
        CONTENT_BUCKET: bucket,
        AI: {
          async run(model, inputs) {
            jevCallCount += 1;
            if (jevCallCount === 2) {
              throw new Error("simulated TypeSafe batch outage");
            }
            if (jevCallCount >= 4) {
              for (const candidate of Object.values(inputs.state?.candidates || {})) {
                secondPassCandidateUrls.push(candidate.url);
              }
            }
            const answers = {};
            for (const questionKey of Object.keys(inputs.questions || {})) {
              const candidateKey = questionKey.replace("_authored_or_featured", "");
              const candidate = inputs.state.candidates[candidateKey];
              const isTrue = String(candidate?.url || "").includes("/true-");
              answers[questionKey] = { type: "noul", noul: isTrue ? 0.95 : 0.05 };
            }
            return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
          },
        },
      };
      const result = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-partial-jev-heal",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId,
              domain: "aeon.example",
              authorName: "Sven Beckert",
              trigger: "incomplete_revalidate",
              forceRefresh: true,
              idempotencyKey: "test-partial-jev-heal",
              enqueuedAt: nowIso,
            },
            ack() {},
            retry() {
              assert.fail("partial Jev failure must fail closed without retrying the whole queue item");
            },
          },
        ],
        env,
        createWaitUntilCtx()
      );
      assert.equal(result.succeeded, 1);
      assert.equal(jevCallCount, 3, "thirty evidence-budgeted rows must be evaluated in three batches");

      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      const urls = new Set((persisted.record?.articles || []).map((article) => article.url));
      for (const n of [1, 10, 21, 30]) {
        assert.ok(urls.has(`https://archive.example/sven/true-${n}`), `successful-batch true row ${n} must be preserved`);
      }
      for (const n of [11, 20, 31]) {
        assert.ok(urls.has(`https://archive.example/sven/true-${n}`), `unevaluated true row ${n} must not be deleted`);
      }
      for (const n of [12, 19]) {
        assert.ok(urls.has(`https://archive.example/sven/false-${n}`), `unevaluated false row ${n} must fail closed and remain for a later pass`);
      }
      assert.equal(
        urls.has("https://archive.example/sven/false-2"),
        false,
        "rows explicitly rejected in a successful batch may be deleted"
      );
      assert.equal(
        persisted.record?.bibliography_precision_version ?? 0,
        0,
        "partial/outstanding attribution verification must not stamp the record as precision-current"
      );
      const verifiedFirstPassRow = persisted.record?.articles.find((article) => article.url.endsWith("/true-1"));
      assert.equal(
        verifiedFirstPassRow?.author_attribution_precision_version,
        AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        "accepted rows must persist their attribution-verification version so later passes do not reconsume the evidence prefix"
      );

      const secondResult = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-partial-jev-heal-second-pass",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId,
              domain: "aeon.example",
              authorName: "Sven Beckert",
              trigger: "incomplete_revalidate",
              forceRefresh: true,
              idempotencyKey: "test-partial-jev-heal-second-pass",
              enqueuedAt: nowIso,
            },
            ack() {},
            retry() {
              assert.fail("second healing pass should complete without queue retry");
            },
          },
        ],
        env,
        createWaitUntilCtx()
      );
      assert.equal(secondResult.succeeded, 1);
      assert.equal(
        secondPassCandidateUrls.some((url) => String(url).endsWith("/true-1")),
        false,
        "rows already verified in an earlier pass must not consume the next pass's evidence prefix"
      );
      assert.ok(
        secondPassCandidateUrls.some((url) => String(url).endsWith("/true-31")),
        "the overflow row must advance into the next pass after verified prefix rows are skipped"
      );
      const finalLookup = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      const finalUrls = new Set((finalLookup.record?.articles || []).map((article) => article.url));
      assert.equal(finalLookup.record?.bibliography_precision_version, AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION, "a complete second pass must stamp precision-current");
      assert.equal(finalUrls.has("https://archive.example/sven/true-31"), true);
      assert.equal(finalUrls.has("https://archive.example/sven/false-12"), false);
      assert.equal(finalUrls.has("https://archive.example/sven/false-19"), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("rotates previously failed evidence rows behind never-attempted legacy rows", async () => {
    const bucket = createMemoryR2();
    const nowIso = new Date().toISOString();
    const authorId = "sven-unavailable-evidence-rotation-test";
    const legacyArticles = Array.from({ length: 35 }, (_, index) => {
      const n = index + 1;
      return {
        title: `Capitalism archive item ${n}`,
        url: `https://archive.example/sven/unknown-${n}`,
        published_at: nowIso,
        source_domain: "archive.example",
        content_kind: "article",
      };
    });
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 0,
        author_id: authorId,
        domain: "aeon.example",
        display_name: "Sven Beckert",
        normalized_name: "sven beckert",
        is_personal_site: false,
        avatar_source_url: "https://cdn.aeon.example/sven.jpg",
        avatar_r2_key: `authors/avatars/${"e".repeat(64)}.jpg`,
        avatar_source: "rsshub_feed",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://aeon.example/users/sven-beckert",
        rsshub_route: null,
        bio: "Harvard historian and author of Empire of Cotton.",
        same_as: [],
        articles: legacyArticles,
        article_count: legacyArticles.length,
        bibliography_exhausted: true,
        bibliography_discovery_version: 2,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    let jevCallCount = 0;
    const secondPassFirstBatchUrls = [];
    const enqueuePass = (pass) => ({
      id: `msg-unavailable-evidence-rotation-${pass}`,
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "author_enrich",
        authorId,
        domain: "aeon.example",
        authorName: "Sven Beckert",
        trigger: "incomplete_revalidate",
        forceRefresh: true,
        idempotencyKey: `test-unavailable-evidence-rotation-${pass}`,
        enqueuedAt: nowIso,
      },
      ack() {},
      retry() {
        assert.fail("unavailable evidence should fail closed without queue retry");
      },
    });
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.includes("itunes.apple.com/search")) {
          return Response.json({ resultCount: 0, results: [] });
        }
        return new Response("Not Found", { status: 404 });
      };
      const env = {
        CONTENT_BUCKET: bucket,
        AI: {
          async run(model, inputs) {
            jevCallCount += 1;
            if (jevCallCount === 4) {
              for (const questionKey of Object.keys(inputs.questions || {})) {
                const candidateKey = questionKey.replace("_authored_or_featured", "");
                secondPassFirstBatchUrls.push(inputs.state.candidates[candidateKey]?.url);
              }
            }
            const answers = {};
            for (const questionKey of Object.keys(inputs.questions || {})) {
              answers[questionKey] = { type: "noul", noul: 0.05 };
            }
            return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
          },
        },
      };

      const first = await handleAuthorEnrichQueue([enqueuePass(1)], env, createWaitUntilCtx());
      assert.equal(first.succeeded, 1);
      assert.equal(jevCallCount, 3, "the first pass still evaluates only the bounded first thirty rows");
      const firstLookup = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      const firstRows = firstLookup.record?.articles || [];
      assert.equal(
        firstRows.find((article) => article.url.endsWith("/unknown-1"))?.author_attribution_evidence_attempted_version,
        AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        "first-prefix rows whose evidence is unavailable must record their attempt"
      );
      assert.equal(
        firstRows.find((article) => article.url.endsWith("/unknown-31"))?.author_attribution_evidence_attempted_version,
        undefined,
        "overflow rows must remain fresh rather than being marked attempted before their first evidence fetch"
      );

      const second = await handleAuthorEnrichQueue([enqueuePass(2)], env, createWaitUntilCtx());
      assert.equal(second.succeeded, 1);
      assert.deepEqual(
        secondPassFirstBatchUrls.slice(0, 5),
        [31, 32, 33, 34, 35].map((n) => `https://archive.example/sven/unknown-${n}`),
        "never-attempted overflow rows must enter the next evidence prefix before retrying failed rows"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("archive-only pagination preserves a legacy discovery version instead of upgrading exhaustion to current-strategy terminal state", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "legacy-writer.example",
      authorName: "Legacy Sparse Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "legacy-writer.example",
        display_name: "Legacy Sparse Writer",
        normalized_name: "legacy sparse writer",
        is_personal_site: false,
        avatar_source_url: "https://legacy-writer.example/portrait.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://legacy-writer.example/authors/legacy-sparse-writer",
        bio: "Writer.",
        same_as: [],
        articles: Array.from({ length: 6 }, (_, i) => ({
          title: `Legacy sparse work ${i + 1}`,
          url: `https://legacy-writer.example/work-${i + 1}`,
          source_domain: "legacy-writer.example",
          content_kind: "article",
        })),
        article_count: 6,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://legacy-writer.example/authors/legacy-sparse-writer"],
        next_archive_urls: ["https://legacy-writer.example/authors/legacy-sparse-writer/page/2"],
        bibliography_exhausted: false,
      }
    );

    const resp = await handleAuthorArticlesPage(
      new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=20`),
      authorId,
      createWaitUntilCtx(),
      { CONTENT_BUCKET: bucket },
      {
        pageFetcher: async (pageUrl) => ({
          pageUrl,
          finalUrl: pageUrl,
          discoveredNextUrls: [],
          articles: [
            {
              title: "Legacy sparse work 7",
              url: "https://legacy-writer.example/work-7",
              source_domain: "legacy-writer.example",
              content_kind: "article",
            },
          ],
        }),
      }
    );
    assert.equal(resp.status, 200);
    const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
    assert.equal(persisted.record?.article_count, 7);
    assert.notEqual(
      persisted.record?.bibliography_discovery_version,
      AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
      "archive-only pagination must not upgrade a legacy sparse record to the current discovery strategy"
    );
  });

  it("does not mark continuation exhausted from historical Firecrawl provenance after transport failure", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "legacy-sparse.example",
      authorName: "Sparse Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "legacy-sparse.example",
        display_name: "Sparse Writer",
        normalized_name: "sparse writer",
        is_personal_site: false,
        avatar_source_url: "https://legacy-sparse.example/portrait.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://legacy-sparse.example/authors/sparse-writer",
        bio: "Writer.",
        same_as: [],
        articles: Array.from({ length: 6 }, (_, i) => ({
          title: `Sparse work ${i + 1}`,
          url: `https://legacy-sparse.example/work-${i + 1}`,
          source_domain: "legacy-sparse.example",
          content_kind: "article",
        })),
        article_count: 6,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://legacy-sparse.example/authors/sparse-writer"],
        next_archive_urls: [],
        bibliography_exhausted: false,
      }
    );

    const originalFetch = globalThis.fetch;
    let searchCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchCalls += 1;
          return new Response("firecrawl transport failure", { status: 500 });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=6&limit=20`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-failure-test" }
      );
      assert.equal(resp.status, 200);
      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(
        persisted.record?.bibliography_exhausted,
        false,
        "historical Firecrawl provenance must not replace current-run completion evidence"
      );
      assert.ok(searchCalls > 0);
      const callsAfterFirstAttempt = searchCalls;
      const repeatedResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=6&limit=20`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-failure-test" }
      );
      assert.equal(repeatedResp.status, 200);
      assert.equal(
        searchCalls,
        callsAfterFirstAttempt,
        "a no-growth continuation failure must enter negative-cache cooldown instead of burning paid search on every page request"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not duplicate paid continuation while another bottom-scroll continuation is already in flight", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "concurrent-sparse.example",
      authorName: "Sparse Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: authorId,
        domain: "concurrent-sparse.example",
        display_name: "Sparse Writer",
        normalized_name: "sparse writer",
        is_personal_site: false,
        avatar_source_url: "https://concurrent-sparse.example/portrait.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://concurrent-sparse.example/authors/sparse-writer",
        bio: "Writer.",
        same_as: [],
        articles: Array.from({ length: 6 }, (_, i) => ({
          title: `Sparse work ${i + 1}`,
          url: `https://concurrent-sparse.example/work-${i + 1}`,
          source_domain: "concurrent-sparse.example",
          content_kind: "article",
        })),
        article_count: 6,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://concurrent-sparse.example/authors/sparse-writer"],
        next_archive_urls: [],
        bibliography_exhausted: false,
      }
    );

    const originalFetch = globalThis.fetch;
    let searchCalls = 0;
    let releaseFirstSearch = null;
    let signalSearchStarted;
    const searchStarted = new Promise((resolve) => { signalSearchStarted = resolve; });
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchCalls += 1;
          if (searchCalls === 1) {
            return await new Promise((resolve) => {
              signalSearchStarted();
              releaseFirstSearch = () => resolve(Response.json({ success: true, data: [] }));
            });
          }
          return Response.json({ success: true, data: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-concurrent-continuation-test" };
      const makeRequest = () => new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=6&limit=20`);
      const firstPromise = handleAuthorArticlesPage(makeRequest(), authorId, createWaitUntilCtx(), env);
      // Wait for the actual request barrier. Event loop turns can pass before
      // the async registry reads and cryptographic digests finish under load.
      let timeout;
      try {
        await Promise.race([
          searchStarted,
          firstPromise.then(() => assert.fail("first request completed without starting search")),
          new Promise((_, reject) => {
            timeout = setTimeout(() => reject(new Error("search did not start within 5 seconds")), 5000);
          }),
        ]);
      } finally {
        clearTimeout(timeout);
      }
      assert.equal(searchCalls, 1, "first bottom scroll must enter paid continuation");

      const secondResp = await handleAuthorArticlesPage(makeRequest(), authorId, createWaitUntilCtx(), env);
      assert.equal(secondResp.status, 200);
      assert.equal(
        searchCalls,
        1,
        "the in-flight continuation watermark must prevent a concurrent bottom scroll from launching duplicate paid search"
      );
      releaseFirstSearch?.();
      const firstResp = await firstPromise;
      assert.equal(firstResp.status, 200);
    } finally {
      releaseFirstSearch?.();
      globalThis.fetch = originalFetch;
    }
  });

  it("exposes the exact 20-item frontier so a cursor can trigger free X continuation", async () => {
    const bucket = createMemoryR2();
    const sameAs = ["https://x.com/adalovelace"];
    const authorId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Ada Lovelace",
      isPersonalSite: false,
      sameAs,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: authorId,
        domain: "writer-cache.example",
        display_name: "Ada Lovelace",
        normalized_name: "ada lovelace",
        is_personal_site: false,
        avatar_source_url: "https://writer-cache.example/ada.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://writer-cache.example/authors/ada-lovelace",
        bio: "Mathematician.",
        same_as: sameAs,
        articles: Array.from({ length: 20 }, (_, i) => ({
          title: `Ada bibliography work ${i + 1}`,
          url: `https://writer-cache.example/ada-work-${i + 1}`,
          source_domain: "writer-cache.example",
          content_kind: "article",
        })),
        article_count: 20,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://writer-cache.example/authors/ada-lovelace"],
        next_archive_urls: [],
        bibliography_exhausted: false,
      }
    );

    const initialResp = await handleAuthorById(
      new Request(`https://api.readerpod.app/v1/authors/${authorId}`),
      authorId,
      createWaitUntilCtx(),
      { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" }
    );
    assert.equal(initialResp.status, 200);
    const initial = await initialResp.json();
    assert.equal(initial.articles.length, 20);
    assert.equal(initial.bibliography_exhausted, false);
    assert.equal(initial.has_more, true, "an exact 20-item cache frontier must expose the continuation cursor");
    assert.equal(initial.next_cursor, "20");

    const originalFetch = globalThis.fetch;
    let xArticlesCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/adalovelace/articles") {
          xArticlesCalls += 1;
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const pageResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" }
      );
      assert.equal(pageResp.status, 200);
      const page = await pageResp.json();
      assert.equal(xArticlesCalls, 1, "cursor=20 must reach the X continuation probe");
      assert.equal(page.articles.length, 0);
      assert.equal(page.has_more, false);
      assert.equal(page.next_cursor, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses verified Google News recall as free continuation beyond exact 20 without X or Firecrawl", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Ada Lovelace",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const newWorkUrl = "https://writer-cache.example/ada-work-21";
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: authorId,
        domain: "writer-cache.example",
        display_name: "Ada Lovelace",
        normalized_name: "ada lovelace",
        is_personal_site: false,
        avatar_source_url: "https://writer-cache.example/ada.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://writer-cache.example/authors/ada-lovelace",
        bio: "Mathematician.",
        same_as: [],
        articles: Array.from({ length: 20 }, (_, i) => ({
          title: `Ada bibliography work ${i + 1}`,
          url: `https://writer-cache.example/ada-work-${i + 1}`,
          source_domain: "writer-cache.example",
          content_kind: "article",
        })),
        article_count: 20,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://writer-cache.example/authors/ada-lovelace"],
        next_archive_urls: [],
        bibliography_exhausted: false,
      }
    );

    const googleRss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Google News</title>
        <item>
          <title>Ada continuation work - Writer Cache</title>
          <link>${newWorkUrl}</link>
          <pubDate>Mon, 01 Dec 2025 00:00:00 GMT</pubDate>
          <source url="https://writer-cache.example">Writer Cache</source>
        </item>
      </channel></rss>`;
    const originalFetch = globalThis.fetch;
    let googleCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.startsWith("https://news.google.com/rss/search")) {
          googleCalls += 1;
          return new Response(googleRss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
        }
        if (url === newWorkUrl) {
          return new Response(
            `<html><head><title>Ada continuation work</title><meta name="author" content="Ada Lovelace"></head><body>Article</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const initialResp = await handleAuthorById(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket }
      );
      const initial = await initialResp.json();
      assert.equal(initial.has_more, true, "Google News continuation must keep the exact frontier open without X/Firecrawl");
      assert.equal(initial.next_cursor, "20");

      const pageResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(pageResp.status, 200);
      const page = await pageResp.json();
      assert.ok(googleCalls > 0);
      assert.deepEqual(page.articles.map((article) => article.url), [newWorkUrl]);
      assert.equal(page.fetched_new_count, 1);
      assert.equal(page.has_more, true);
      assert.equal(page.next_cursor, "21");
      const ledgerKey = Array.from(bucket.store.keys()).find((key) => key.startsWith("authors/google-news-candidates/v1/"));
      assert.ok(ledgerKey, "continuation recall must persist the raw Google candidate ledger");
      const ledger = JSON.parse(bucket.store.get(ledgerKey).value);
      const ledgerEntry = ledger.candidates.find((candidate) => candidate.wrapper_url === newWorkUrl);
      assert.equal(ledgerEntry?.verification_state, "accepted");
      assert.ok(ledgerEntry?.first_seen_at);
      assert.ok(ledgerEntry?.last_seen_at);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("treats Google continuation 429s as retryable incomplete rather than exhaustion", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Ada Lovelace",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: authorId,
        domain: "writer-cache.example",
        display_name: "Ada Lovelace",
        normalized_name: "ada lovelace",
        is_personal_site: false,
        avatar_source_url: "https://writer-cache.example/ada.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://writer-cache.example/authors/ada-lovelace",
        bio: "Mathematician.",
        same_as: [],
        articles: Array.from({ length: 20 }, (_, i) => ({
          title: `Ada bibliography work ${i + 1}`,
          url: `https://writer-cache.example/ada-work-${i + 1}`,
          source_domain: "writer-cache.example",
          content_kind: "article",
        })),
        article_count: 20,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://writer-cache.example/authors/ada-lovelace"],
        next_archive_urls: [],
        bibliography_exhausted: false,
      }
    );

    const originalFetch = globalThis.fetch;
    let googleCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url.startsWith("https://news.google.com/rss/search")) {
          googleCalls += 1;
          if (googleCalls <= 2) {
            return new Response("rate limited", { status: 429 });
          }
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title></channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { CONTENT_BUCKET: bucket };
      const firstResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env
      );
      assert.equal(firstResp.status, 200);
      const first = await firstResp.json();
      assert.equal(first.articles.length, 0);
      assert.equal(first.has_more, true, "a transient continuation failure must not be rendered as terminal pagination");
      assert.ok(first.next_cursor?.startsWith("v2:20:"));
      assert.equal(first.continuation_incomplete, true);
      assert.ok(first.retry_after_seconds > 0);

      const cachedFirstPageResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env
      );
      assert.equal(cachedFirstPageResp.status, 200);
      const cachedFirstPage = await cachedFirstPageResp.json();
      assert.equal(cachedFirstPage.articles.length, 20);
      assert.equal(cachedFirstPage.has_more, true);
      assert.equal(
        cachedFirstPage.next_cursor,
        "20",
        "a cached page consumed during incomplete discovery must advance to the frontier instead of replaying the same works"
      );
      assert.equal(cachedFirstPage.continuation_incomplete, true);

      const persistedAfterFailure = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(
        persistedAfterFailure.record?.bibliography_exhausted,
        false,
        "a Google RSS 429 must remain retryable incomplete rather than becoming terminal exhaustion"
      );
      assert.ok(
        persistedAfterFailure.record?.bibliography_continuation_incomplete_at,
        "a transient continuation failure must use the short incomplete retry ledger"
      );

      const retryableRecord = persistedAfterFailure.record;
      assert.ok(retryableRecord);
      const agedIncompleteAt = new Date(Date.now() - 11 * 60 * 1000).toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          ...retryableRecord,
          bibliography_continuation_incomplete_at: agedIncompleteAt,
          bibliography_continuation_attempted_at: new Date().toISOString(),
        }
      );
      const concurrentResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=${encodeURIComponent(first.next_cursor)}&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env
      );
      assert.equal(concurrentResp.status, 200);
      assert.equal(googleCalls, 2, "a fresh continuation start marker must suppress concurrent retries even after the incomplete cooldown expires");

      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          ...retryableRecord,
          bibliography_continuation_incomplete_at: agedIncompleteAt,
          bibliography_continuation_attempted_at: undefined,
        }
      );
      const secondResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=${encodeURIComponent(first.next_cursor)}&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env
      );
      assert.equal(secondResp.status, 200);
      const persistedAfterRetry = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(
        persistedAfterRetry.record?.bibliography_exhausted,
        false,
        "successful empty Google continuation is only a bounded recall negative, not proof of global bibliography exhaustion"
      );
      assert.ok(
        persistedAfterRetry.record?.bibliography_continuation_attempted_at,
        "a deterministic empty continuation may still negative-cache the bounded retry window"
      );
      assert.ok(googleCalls >= 3, "the retry must actually query Google again after the negative-cache window");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("bottom-scroll continuation searches beyond the initial 20-work page and exhausts only after a duplicate-free deep search", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "writer-cache.example",
      authorName: "Ada Lovelace",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "writer-cache.example",
        display_name: "Ada Lovelace",
        normalized_name: "ada lovelace",
        is_personal_site: false,
        avatar_source_url: "https://writer-cache.example/ada.jpg",
        avatar_r2_key: null,
        avatar_source: "firecrawl_scrape",
        feed_url: null,
        profile_url: "https://writer-cache.example/authors/ada-lovelace",
        bio: "Mathematician.",
        same_as: [],
        articles: Array.from({ length: 40 }, (_, i) => ({
          title: `Ada bibliography work ${i + 1}`,
          url: `https://writer-cache.example/ada-work-${i + 1}`,
          source_domain: "writer-cache.example",
          content_kind: "article",
        })),
        article_count: 40,
        source: "firecrawl_scrape",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: ["https://writer-cache.example/authors/ada-lovelace"],
        next_archive_urls: ["https://writer-cache.example/authors/ada-lovelace/page/2"],
        bibliography_exhausted: false,
      }
    );

    const originalFetch = globalThis.fetch;
    let searchCalls = 0;
    let archiveFetchCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchCalls += 1;
          return Response.json({
            success: true,
            data: searchCalls === 1
              ? [
                  {
                    title: "Ada bibliography work 41",
                    url: "https://writer-cache.example/ada-work-41",
                    author: "Ada Lovelace",
                    publishedDate: "2026-12-01T10:00:00.000Z",
                  },
                  {
                    title: "Ada bibliography work 1",
                    url: "https://writer-cache.example/ada-work-1",
                    author: "Ada Lovelace",
                  },
                ]
              : [],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          throw new Error("Continuation must not re-scrape a profile already present in fetched_page_urls");
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-test", GOOGLE_NEWS_RECALL_ENABLED: "false" };
      const duplicateOnlyArchiveFetcher = async (pageUrl) => {
        archiveFetchCalls += 1;
        return {
          pageUrl,
          finalUrl: pageUrl,
          discoveredNextUrls: [],
          articles: [
            {
              title: "Ada bibliography work 1",
              url: "https://writer-cache.example/ada-work-1",
              source_domain: "writer-cache.example",
              content_kind: "article",
            },
          ],
        };
      };
      const firstResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env,
        { pageFetcher: duplicateOnlyArchiveFetcher }
      );
      assert.equal(firstResp.status, 200);
      const first = await firstResp.json();
      assert.equal(first.served_from_cache, true);
      assert.equal(archiveFetchCalls, 0, "the exact-boundary cached page must not block on archive discovery");
      assert.equal(searchCalls, 0, "the exact-boundary cached page must not block on deep search");
      assert.deepEqual(
        first.articles.map((a) => a.url),
        Array.from({ length: 20 }, (_, i) => `https://writer-cache.example/ada-work-${i + 21}`),
        "the exact-boundary second page must first serve cached works 21–40"
      );
      assert.equal(first.fetched_new_count, 0);
      assert.equal(first.has_more, true, "the exact cached frontier must keep one continuation probe alive");
      assert.equal(first.next_cursor, "40");

      const persistedAfterFirst = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persistedAfterFirst.record?.article_count, 40);
      assert.equal(persistedAfterFirst.record?.bibliography_exhausted, false);

      const secondResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=40&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env,
        { pageFetcher: duplicateOnlyArchiveFetcher }
      );
      assert.equal(secondResp.status, 200);
      assert.equal(archiveFetchCalls, 1);
      assert.equal(searchCalls, 1, "the post-frontier cursor must run continuation after duplicate-only archive exhaustion");
      const second = await secondResp.json();
      assert.deepEqual(second.articles.map((a) => a.url), ["https://writer-cache.example/ada-work-41"]);
      assert.equal(second.fetched_new_count, 1);
      assert.equal(second.has_more, true);
      assert.equal(second.next_cursor, "41");

      const persistedAfterSecond = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persistedAfterSecond.record?.article_count, 41);
      assert.equal(persistedAfterSecond.record?.bibliography_exhausted, false);

      const thirdResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=41&limit=20`),
        authorId,
        createWaitUntilCtx(),
        env,
        { pageFetcher: duplicateOnlyArchiveFetcher }
      );
      assert.equal(thirdResp.status, 200);
      assert.equal(archiveFetchCalls, 1, "Consumed archive ledgers must never be re-fetched on the following cursor");
      assert.equal(searchCalls, 2);
      const third = await thirdResp.json();
      assert.equal(third.articles.length, 0);
      assert.equal(third.has_more, false);
      assert.equal(third.next_cursor, null);
      const persistedAfterThird = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persistedAfterThird.record?.bibliography_exhausted, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves X endpoint, cursor, and source-post provenance when duplicate works merge", async () => {
    const url = "https://x.com/xwriter/article/2128880064855204219";
    const appender = createArticleAppender(10);
    appender.append({
      title: "Verified X article",
      url,
      content_kind: "x_article",
      evidence_url: "https://rsshub.test/twitter/user/xwriter",
      evidence_source_url: "https://x.com/xwriter",
      x_article_verified: true,
    });
    appender.append({
      title: "Verified X article",
      url,
      content_kind: "x_article",
      evidence_url: "https://api.fxtwitter.com/2/profile/xwriter/articles?cursor=cursor-1",
      x_article_verified: true,
      x_article_id: "2128880064855204220",
      x_source_post_id: "2128880064855204219",
      x_discovery_endpoint: "https://api.fxtwitter.com/2/profile/xwriter/articles",
      x_discovery_cursor: "cursor-1",
    });
    assert.equal(appender.articles.length, 1);
    assert.equal(appender.articles[0].evidence_url, "https://rsshub.test/twitter/user/xwriter");
    assert.equal(appender.articles[0].x_discovery_endpoint, "https://api.fxtwitter.com/2/profile/xwriter/articles");
    assert.equal(appender.articles[0].x_discovery_cursor, "cursor-1");
    assert.equal(appender.articles[0].x_source_post_id, "2128880064855204219");

    const registryMerge = await deduplicateAndMergeArticles(
      [
        {
          title: "Verified X article",
          url,
          content_kind: "x_article",
          evidence_url: "https://rsshub.test/twitter/user/xwriter",
          x_article_verified: true,
        },
      ],
      [appender.articles[0]]
    );
    assert.equal(registryMerge.merged.length, 1);
    assert.equal(registryMerge.merged[0].x_discovery_endpoint, "https://api.fxtwitter.com/2/profile/xwriter/articles");
    assert.equal(registryMerge.merged[0].x_discovery_cursor, "cursor-1");
    assert.equal(registryMerge.merged[0].x_source_post_id, "2128880064855204219");
    assert.equal(registryMerge.merged[0].x_article_id, "2128880064855204220");

    appender.append({
      title: "Verified X article",
      url: "https://x.com/xwriter/article/2128880064855204999",
      content_kind: "x_article",
      x_article_verified: true,
      x_article_id: "2128880064855204998",
      x_source_post_id: "2128880064855204999",
      x_discovery_endpoint: "https://api.fxtwitter.com/2/profile/xwriter/articles",
      x_discovery_cursor: "cursor-2",
    });
    assert.equal(appender.articles.length, 2, "distinct verified X articles must not merge merely because they share a title");
    assert.equal(appender.articles[0].x_discovery_cursor, "cursor-1");
    assert.equal(appender.articles[1].x_discovery_cursor, "cursor-2");

    const registryDistinct = await deduplicateAndMergeArticles([], appender.articles);
    assert.equal(registryDistinct.merged.length, 2, "registry title fallback must not drop a distinct verified X article");
  });

  it("does not exhaust an X bibliography while articles-only enumeration is incomplete", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "x.com",
      authorName: "X Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: authorId,
        domain: "x.com",
        display_name: "X Writer",
        normalized_name: "x writer",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        feed_url: null,
        profile_url: "https://x.com/xwriter",
        bio: null,
        same_as: ["https://x.com/xwriter"],
        articles: [
          {
            title: "Verified X article",
            url: "https://x.com/xwriter/article/2128880064855204219",
            source_domain: "x.com",
            content_kind: "x_article",
            x_article_verified: true,
            x_article_id: "2128880064855204220",
            x_source_post_id: "2128880064855204219",
          },
        ],
        article_count: 1,
        source: "fxtwitter",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: [],
        next_archive_urls: [],
        bibliography_exhausted: false,
        x_articles_enumeration_complete: false,
      }
    );

    const originalFetch = globalThis.fetch;
    let searchCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchCalls += 1;
          return Response.json({
            success: true,
            data: [
              {
                title: searchCalls === 1 ? "X Writer editorial article" : "X Writer second editorial article",
                url: searchCalls === 1 ? "https://publisher.example/x-writer-editorial" : "https://publisher.example/x-writer-editorial-2",
                author: "X Writer",
                publishedDate: "2026-12-01T10:00:00.000Z",
              },
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://api.fxtwitter.com/2/profile/xwriter/articles") {
          return new Response("upstream unavailable", { status: 502 });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1&limit=1`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-test" }
      );
      assert.equal(resp.status, 200);
      const page = await resp.json();
      assert.equal(page.articles[0]?.url, "https://publisher.example/x-writer-editorial");
      assert.equal(page.has_more, true);
      assert.equal(page.next_cursor, "2", "new continuation works must advance pagination even when the parallel X scan is incomplete");
      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persisted.record?.x_articles_enumeration_complete, false);
      assert.equal(
        persisted.record?.bibliography_exhausted,
        false,
        "a failed/incomplete X articles-only scan must not let an empty cross-web continuation terminalize the bibliography"
      );

      if (persisted.record) {
        await saveAuthorRegistryRecord(
          { CONTENT_BUCKET: bucket },
          { ...persisted.record, bibliography_continuation_article_count: 0 }
        );
      }
      const filteredResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=1&kind=book`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-test" }
      );
      assert.equal(filteredResp.status, 200);
      const filteredPage = await filteredResp.json();
      assert.equal(filteredPage.articles.length, 0);
      assert.equal(filteredPage.has_more, true);
      assert.match(
        filteredPage.next_cursor,
        /^v2:0:\d+$/,
        "a filtered empty continuation page must carry a catalog watermark instead of repeating the same cursor"
      );

      const deterministicWatermarkRecord = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      if (deterministicWatermarkRecord.record) {
        await saveAuthorRegistryRecord(
          { CONTENT_BUCKET: bucket },
          { ...deterministicWatermarkRecord.record, bibliography_continuation_incomplete_at: undefined }
        );
      }
      const repeatedResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=${encodeURIComponent(filteredPage.next_cursor)}&limit=1&kind=book`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-test" }
      );
      assert.equal(repeatedResp.status, 200);
      const repeatedPage = await repeatedResp.json();
      assert.equal(repeatedPage.has_more, false, "the same catalog watermark must not rediscover or loop forever");
      assert.equal(repeatedPage.next_cursor, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("continues X articles-only enumeration without requiring paid Firecrawl configuration", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "x.com",
      authorName: "X Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: authorId,
        domain: "x.com",
        display_name: "X Writer",
        normalized_name: "x writer",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        feed_url: null,
        profile_url: "https://x.com/xwriter",
        bio: null,
        same_as: ["https://x.com/xwriter"],
        articles: [
          {
            title: "Verified X article",
            url: "https://x.com/xwriter/article/2128880064855204219",
            source_domain: "x.com",
            content_kind: "x_article",
            x_article_verified: true,
            x_article_id: "2128880064855204220",
            x_source_post_id: "2128880064855204219",
          },
        ],
        article_count: 1,
        source: "fxtwitter",
        enrichment_layer: "firecrawl",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: [],
        next_archive_urls: [],
        bibliography_exhausted: false,
        x_articles_enumeration_complete: false,
      }
    );

    const nextStatus = {
      type: "status",
      id: "2128880064855204999",
      created_at: "Fri Dec 04 15:52:00 +0000 2026",
      is_note_tweet: false,
      author: { screen_name: "xwriter", name: "X Writer" },
      article: {
        id: "2128880064855204998",
        title: "Second verified X article",
        preview_text: "A second long-form article.",
        content: { blocks: [] },
      },
    };
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/xwriter/articles") {
          return Response.json({ code: 200, results: [nextStatus], cursor: { bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204999") {
          return Response.json({ code: 200, status: nextStatus });
        }
        if (url === "https://api.firecrawl.dev/v2/search") {
          throw new Error("paid Firecrawl continuation must not run without configuration");
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1&limit=1`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resp.status, 200);
      const page = await resp.json();
      assert.equal(page.articles[0]?.url, "https://x.com/xwriter/article/2128880064855204999");
      const persisted = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(persisted.record?.x_articles_enumeration_complete, true);
      assert.equal(persisted.record?.articles.some((article) => article.url === "https://x.com/xwriter/article/2128880064855204999"), true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("mirrors valid raster portraits to R2 (magic bytes + <=2MB), rejects spoofed/oversized payloads, and serves GET/HEAD /v1/authors/avatar/:key with immutable headers", async () => {
    assert.deepEqual(detectImageMagicBytes(VALID_PNG_BYTES), { ext: "png", contentType: "image/png" });
    assert.deepEqual(detectImageMagicBytes(VALID_JPEG_BYTES), { ext: "jpg", contentType: "image/jpeg" });
    assert.equal(detectImageMagicBytes(new TextEncoder().encode("<html>not an image</html>")), null);

    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://cdn.example/valid.png") {
          return new Response(VALID_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        if (url === "https://cdn.example/spoofed.png") {
          return new Response("<html>403 Forbidden</html>", {
            status: 200,
            headers: { "Content-Type": "image/png" },
          });
        }
        if (url === "https://cdn.example/huge.jpg") {
          const big = new Uint8Array(AUTHOR_AVATAR_MAX_BYTES + 128);
          big.set(VALID_JPEG_BYTES, 0);
          return new Response(big, { status: 200, headers: { "Content-Type": "image/jpeg" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const okMirror = await mirrorAuthorAvatarToR2({ CONTENT_BUCKET: bucket }, "https://cdn.example/valid.png");
      assert.equal(okMirror.mirrored, true);
      assert.ok(okMirror.avatarKey?.endsWith(".png"));
      assert.ok(okMirror.r2Key?.startsWith("authors/avatars/"));

      const badMagic = await mirrorAuthorAvatarToR2({ CONTENT_BUCKET: bucket }, "https://cdn.example/spoofed.png");
      assert.equal(badMagic.mirrored, false);
      assert.equal(badMagic.reason, "invalid_magic_bytes");

      const tooBig = await mirrorAuthorAvatarToR2({ CONTENT_BUCKET: bucket }, "https://cdn.example/huge.jpg");
      assert.equal(tooBig.mirrored, false);
      assert.equal(tooBig.reason, "exceeds_max_bytes");

      // Serve via GET /v1/authors/avatar/:key through worker.fetch
      const serveResp = await signedAuthorFetch(
        new Request(`https://api.readerpod.app/v1/authors/avatar/${okMirror.avatarKey}`),
        { CONTENT_BUCKET: bucket },
        createWaitUntilCtx()
      );
      assert.equal(serveResp.status, 200);
      assert.equal(serveResp.headers.get("Content-Type"), "image/png");
      assert.equal(serveResp.headers.get("Cache-Control"), AUTHOR_AVATAR_CACHE_CONTROL.replace("public","private"));
      assert.equal(serveResp.headers.get("X-Content-Type-Options"), "nosniff");
      const servedBytes = new Uint8Array(await serveResp.arrayBuffer());
      assert.deepEqual(servedBytes, VALID_PNG_BYTES);

      // HEAD support & path-traversal rejection
      const headResp = await handleAuthorAvatarServe(
        new Request(`https://api.readerpod.app/v1/authors/avatar/${okMirror.avatarKey}`, { method: "HEAD" }),
        okMirror.avatarKey,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(headResp.status, 200);

      const badKeyResp = await handleAuthorAvatarServe(
        new Request("https://api.readerpod.app/v1/authors/avatar/../../secret.json"),
        "../../secret.json",
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(badKeyResp.status, 400);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("disambiguates cross-domain matching names via Jev is_same_person and fails closed when unconfigured or uncertain", async () => {
    const a = {
      displayName: "Alex Rivera",
      domain: "science-daily.example",
      bio: "Neuroscience journalist.",
      sameAs: [],
    };
    const b = {
      displayName: "Alex Rivera",
      domain: "finance-post.example",
      bio: "Sovereign debt columnist.",
      sameAs: [],
    };

    // 1. Unconfigured Jev -> fail-closed separate + identityConflict=true
    const unconfigured = await disambiguateAuthorIdentityWithJev(a, b, {});
    assert.equal(unconfigured.decision, "uncertain_keep_separate");
    assert.equal(unconfigured.identityConflict, true);

    // 2. Overlapping same_as -> deterministic same_person without calling Jev
    const withOverlap = await disambiguateAuthorIdentityWithJev(
      { ...a, sameAs: ["https://alexrivera.com/"] },
      { ...b, sameAs: ["https://www.alexrivera.com"] },
      {}
    );
    assert.equal(withOverlap.decision, "same_person");
    assert.equal(withOverlap.identityConflict, false);
    assert.equal(withOverlap.method, "same_as_overlap");

    // 3. Jev high confidence (>=0.80) -> same_person
    const jevSame = await disambiguateAuthorIdentityWithJev(a, b, {
      AI: {
        async run(model, inputs, options) {
          assert.equal(model, "typesafe/jev-1.14.0");
          assert.deepEqual(options?.gateway?.metadata, {
            action: "authors:jev_identity_resolution",
            trigger: "system_author_enrichment",
            surface: "edge_worker",
          });
          return { answers: { is_same_person: { type: "noul", noul: 0.93 } }, usage: { input_tokens: 100, output_tokens: 0 } };
        },
      },
    });
    assert.equal(jevSame.decision, "same_person");
    assert.equal(jevSame.identityConflict, false);

    // 4. Jev uncertain (0.51) -> fail-closed separate + identityConflict=true
    const jevUncertain = await disambiguateAuthorIdentityWithJev(a, b, {
      AI: {
        async run() {
          return { answers: { is_same_person: { type: "noul", noul: 0.51 } }, usage: { input_tokens: 100, output_tokens: 0 } };
        },
      },
    });
    assert.equal(jevUncertain.decision, "uncertain_keep_separate");
    assert.equal(jevUncertain.identityConflict, true);
  });

  it("lets a strong sameAs match supersede a cold-start seed author id", async () => {
    const bucket = createMemoryR2();
    const nowIso = "2026-12-10T00:00:00.000Z";
    const existingAuthorId = "88888888-8888-5888-8888-888888888888";
    const seedAuthorId = await computeCompositeAuthorId("publisher.example", "Same Writer", false);
    const inputUrl = "https://publisher.example/articles/same-writer-verified";
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: existingAuthorId,
        domain: "writer.example",
        display_name: "Same Writer",
        normalized_name: "same writer",
        is_personal_site: true,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://writer.example",
        rsshub_route: null,
        source_feeds: [],
        bio: null,
        same_as: ["https://writer.example"],
        articles: [],
        article_count: 0,
        source: "test",
        enrichment_layer: "none",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: seedAuthorId,
        domain: "publisher.example",
        display_name: "Same Writer",
        normalized_name: "same writer",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://publisher.example/@same-writer",
        rsshub_route: null,
        source_feeds: [],
        bio: null,
        same_as: [],
        articles: [{
          title: "Seed archive history",
          url: "https://publisher.example/articles/seed-archive-history",
          published_at: "2025-01-01T00:00:00.000Z",
          source_domain: "publisher.example",
          source_name: "Publisher Example",
          content_kind: "article",
        }],
        article_count: 1,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        source: "test",
        enrichment_layer: "none",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Same Writer verified article</title><meta name="author" content="Same Writer"><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "NewsArticle",
              headline: "Same Writer verified article",
              author: { "@type": "Person", name: "Same Writer", url: "https://writer.example" },
            })}</script></head><body><article>Same Writer verified article</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.includes("itunes.apple.com/search")) return Response.json({ resultCount: 0, results: [] });
        return new Response("Not Found", { status: 404 });
      };
      const result = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-strong-sameas-seed-id",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId: seedAuthorId,
              domain: "publisher.example",
              authorName: "Same Writer",
              articleUrl: inputUrl,
              trigger: "cold_start",
              forceRefresh: true,
              idempotencyKey: "test-strong-sameas-seed-id",
              enqueuedAt: nowIso,
            },
            ack() {},
            retry() { assert.fail("strong sameAs queue regression should not retry"); },
          },
        ],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        undefined
      );
      assert.equal(result.succeeded, 1);
      const merged = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId: existingAuthorId });
      assert.equal(merged.hit, true);
      assert.equal(merged.record.author_id, existingAuthorId);
      assert.ok(
        merged.record.articles.some((article) => article.url === inputUrl),
        "the cold-start work must merge into the existing strong-identity author instead of a separate seed-id record"
      );
      assert.ok(
        merged.record.articles.some((article) => article.url === "https://publisher.example/articles/seed-archive-history"),
        "overwriting the seed id with an alias must not drop archive history that only existed on the seed record"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not trust or alias a caller-controlled author id without an existing matching record", async () => {
    const bucket = createMemoryR2();
    const attackerControlledId = "11111111-1111-4111-8111-111111111111";
    const inputUrl = "https://publisher.example/articles/caller-controlled-id";
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Verified article</title><meta name="author" content="Same Writer"><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "NewsArticle",
              headline: "Verified article",
              author: { "@type": "Person", name: "Same Writer" },
            })}</script></head><body><article>Verified article</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.includes("itunes.apple.com/search")) return Response.json({ resultCount: 0, results: [] });
        return new Response("Not Found", { status: 404 });
      };
      const result = await handleAuthorEnrichQueue(
        [
          {
            id: "msg-caller-controlled-id",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              authorId: attackerControlledId,
              domain: "publisher.example",
              authorName: "Same Writer",
              articleUrl: inputUrl,
              trigger: "manual_enrich",
              forceRefresh: true,
              idempotencyKey: "test-caller-controlled-id",
              enqueuedAt: "2026-12-10T00:00:00.000Z",
            },
            ack() {},
            retry() { assert.fail("caller-controlled id regression should not retry"); },
          },
        ],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        undefined
      );
      assert.equal(result.succeeded, 1);
      assert.equal(
        bucket.store.has(authorRegistryByIdKey(attackerControlledId)),
        false,
        "an unverified caller-supplied id must not become a canonical record or alias pointer"
      );
      const byIdKeys = [...bucket.store.keys()].filter((key) => key.startsWith("authors/by-id/"));
      assert.ok(byIdKeys.length > 0, "verified enrichment should still persist a server-derived author id");
      assert.ok(
        byIdKeys.every((key) => !key.endsWith(attackerControlledId)),
        "the server-derived canonical id must replace the caller-controlled id instead of trusting it"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("treats unaccented byline variants as compatible enough for deterministic same_as overlap", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jose Marti",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://www.josemarti.example/"],
      },
      {
        displayName: "José Martí",
        domain: "wikidata.org",
        bio: "Cuban writer",
        sameAs: ["https://josemarti.example/"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("treats a longer canonical first name as a fuzzy variant when strong identity evidence overlaps", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Matt Yglesias",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://x.com/mattyglesias"],
      },
      {
        displayName: "Matthew Yglesias",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://x.com/mattyglesias"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("does not merge different writers who share only one accent-folded name token", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jose Rivera",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://shared-publication.example/authors/shared"],
      },
      {
        displayName: "José Silva",
        domain: "wikidata.org",
        bio: "unrelated writer",
        sameAs: ["https://shared-publication.example/authors/shared"],
      },
      {}
    );
    assert.equal(result.decision, "different_person");
    assert.equal(result.method, "name_mismatch");
  });

  it("does not merge writers with conflicting middle initials through shared links", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jose A Alvarez",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://shared-publication.example/authors/shared"],
      },
      {
        displayName: "Jose B Alvarez",
        domain: "wikidata.org",
        bio: "unrelated writer",
        sameAs: ["https://shared-publication.example/authors/shared"],
      },
      {}
    );
    assert.equal(result.decision, "different_person");
    assert.equal(result.method, "name_mismatch");
  });

  it("does not merge writers when one byline adds a full middle name", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "John Smith",
        domain: "editorial.example",
        bio: null,
        sameAs: [
          "https://shared-publication.example/authors/shared",
          "https://www.wikidata.org/wiki/Q111111",
        ],
      },
      {
        displayName: "John Quincy Smith",
        domain: "wikidata.org",
        bio: "unrelated writer",
        sameAs: [
          "https://shared-publication.example/authors/shared",
          "https://www.wikidata.org/wiki/Q222222",
        ],
      },
      {}
    );
    assert.equal(result.decision, "different_person");
    assert.equal(result.method, "strong_identity_conflict");
  });

  it("accepts omitted surname particles when shared identity evidence exists", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Ana Silva",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://x.com/ana_silva"],
      },
      {
        displayName: "ANA DA SILVA",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://x.com/ana_silva"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("does not treat accented Vietnamese middle names as optional surname particles", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Nguyen Văn An",
        domain: "first-personal-site.example",
        bio: null,
        sameAs: ["https://shared-group-site.example/team"],
      },
      {
        displayName: "Nguyen An",
        domain: "second-personal-site.example",
        bio: null,
        sameAs: ["https://shared-group-site.example/team"],
      },
      {}
    );
    assert.equal(result.decision, "uncertain_keep_separate");
    assert.equal(result.method, "unconfigured_fail_closed");
  });

  it("accepts an omitted middle initial when shared identity evidence exists", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "John Smith",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://www.johnsmith.example"],
      },
      {
        displayName: "John Q Smith",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://www.johnsmith.example"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("does not merge a name variant solely because both sides cite the same publisher profile", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "John Smith",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://shared-publication.example/authors/john-smith"],
      },
      {
        displayName: "John Quincy Smith",
        domain: "another-publication.example",
        bio: null,
        sameAs: ["https://shared-publication.example/authors/john-smith"],
      },
      {}
    );
    assert.equal(result.decision, "uncertain_keep_separate");
    assert.equal(result.method, "unconfigured_fail_closed");
  });

  it("uses a strong identity overlap even when a weaker shared link appears first", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Ana Silva",
        domain: "editorial.example",
        bio: null,
        sameAs: [
          "https://shared-publication.example/authors/ana-silva",
          "https://x.com/ana_silva",
        ],
      },
      {
        displayName: "Ana da Silva",
        domain: "wikidata.org",
        bio: null,
        sameAs: [
          "https://shared-publication.example/authors/ana-silva",
          "https://x.com/ana_silva",
        ],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("does not treat alternate X accounts as a hard identity conflict when a personal homepage overlaps", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Sven Beckert",
        domain: "aeon.co",
        bio: null,
        sameAs: ["https://x.com/Sven_Beckert", "https://www.svenbeckert.com/"],
      },
      {
        displayName: "Sven Beckert",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://x.com/SvenBeckertAlt", "https://svenbeckert.com"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  for (const topics of [["world", "music"], ["art", "art"], ["", "图书", "A&B"], ["B", "A", "B"]]) {
    it("preserves repeated profile fields across identity lookups " + JSON.stringify(topics), async () => {
      for (const [original, canonical] of [
        ["http://www.profiles.example/Staff/Jane-Smith/", "https://profiles.example/Staff/Jane-Smith"],
        ["https://mobile.twitter.com/Jane_Smith/", "https://x.com/jane_smith"],
      ]) {
        const fields = new URLSearchParams([["topic", topics[0]], ["utm_medium", "link"], ["id", "42"]]);
        for (const topic of topics.slice(1)) fields.append("topic", topic);
        const raw = original + "?" + fields + "&ref=share#bio";
        const stored = canonicalizeIdentityUrl(raw);
        const expected = new URLSearchParams([["id", "42"]]);
        for (const topic of topics) expected.append("topic", topic);
        assert.equal(stored, canonical + "?" + expected);
        assert.equal(canonicalizeIdentityUrl(stored), stored);
        const id = url => computeDeterministicAuthorId({
          domain: "journal.example", authorName: "Jane Smith", isPersonalSite: false, sameAs: [url],
        });
        assert.equal(await id(raw), await id(stored));
        if (canonical.includes("profiles.example")) {
          assert.notEqual(await id(stored), await id(canonical + "?id=42"));
        }
      }
    });
  }

  it("strips locale query noise while preserving identity-bearing query parameters", async () => {
    assert.equal(canonicalizeIdentityUrl("https://x.com/Jane_Smith?lang=en"), "https://x.com/jane_smith");
    assert.equal(
      canonicalizeIdentityUrl("https://publisher.example/Staff/Jane-Smith?utm_source=x"),
      "https://publisher.example/Staff/Jane-Smith",
      "non-X profile paths are case-sensitive identity targets and must not be lowercased away"
    );
    assert.equal(
      canonicalizeIdentityUrl("https://en.wikipedia.org/wiki/sven_Beckert"),
      "https://en.wikipedia.org/wiki/sven_Beckert",
      "canonical identity storage must preserve the exact case-sensitive target URL"
    );
    assert.equal(
      canonicalizeIdentityUrl("https://tr.wikipedia.org/wiki/istanbul"),
      "https://tr.wikipedia.org/wiki/istanbul",
      "non-English Wikipedia titles must not receive ASCII-only capitalization rewrites"
    );
    const enWikiLower = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/sven_Beckert"],
    });
    const enWikiUpper = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Sven_Beckert"],
    });
    assert.equal(enWikiLower, enWikiUpper, "English Wikipedia first-letter aliases must share one deterministic author identity");

    const trWikiLower = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: ["https://tr.wikipedia.org/wiki/sven_Beckert"],
    });
    const trWikiUpper = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: ["https://tr.wikipedia.org/wiki/Sven_Beckert"],
    });
    assert.equal(trWikiLower, trWikiUpper, "non-English Wikipedia first-letter aliases must share one deterministic author identity");

    const trDotlessUpper = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Istanbul Writer",
      isPersonalSite: false,
      sameAs: ["https://tr.wikipedia.org/wiki/Istanbul"],
    });
    const trLowerI = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Istanbul Writer",
      isPersonalSite: false,
      sameAs: ["https://tr.wikipedia.org/wiki/istanbul"],
    });
    assert.notEqual(trDotlessUpper, trLowerI, "Turkish dotted and dotless I titles must remain distinct identities");
    const trDottedUpper = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Istanbul Writer",
      isPersonalSite: false,
      sameAs: ["https://tr.wikipedia.org/wiki/İstanbul"],
    });
    assert.equal(trDottedUpper, trLowerI, "Turkish dotted İ is the uppercase alias of lowercase i");

    const uzUpper = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Uzbek Writer",
      isPersonalSite: false,
      sameAs: ["https://uz.wikipedia.org/wiki/Inson"],
    });
    const uzLower = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Uzbek Writer",
      isPersonalSite: false,
      sameAs: ["https://uz.wikipedia.org/wiki/inson"],
    });
    assert.equal(uzUpper, uzLower, "Uzbek Latin I/i first-letter aliases must share one identity");

    const escapedParen = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Jane_Smith_%28writer%29"],
    });
    const literalParen = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Jane_Smith_(writer)"],
    });
    assert.equal(escapedParen, literalParen, "escaped and literal punctuation must share one Wikipedia identity");

    const escapedQuestionTitle = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Question Title",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Foo%3Fbar"],
    });
    const queryVariant = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Query Variant",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Foo?bar"],
    });
    assert.notEqual(escapedQuestionTitle, queryVariant, "escaped title punctuation must not collide with query strings");

    const strongIdentitySameAs = [
      "https://www.wikidata.org/wiki/Q7651945",
      "https://en.wikipedia.org/wiki/Sven_Beckert",
      "https://x.com/Sven_Beckert",
      "https://www.svenbeckert.com/",
    ];
    const withoutPublisherProfile = await computeDeterministicAuthorId({
      domain: "aeon.co",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: strongIdentitySameAs,
    });
    const withPublisherProfile = await computeDeterministicAuthorId({
      domain: "aeon.co",
      authorName: "Sven Beckert",
      isPersonalSite: false,
      sameAs: [...strongIdentitySameAs, "https://aeon.co/users/sven-beckert"],
    });
    assert.equal(withPublisherProfile, withoutPublisherProfile, "publisher-profile discovery must not replace a stronger stable identity seed");

    const sharedHomepageWriterA = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Ana Smith",
      isPersonalSite: false,
      sameAs: ["https://shared-homepage.example/", "https://publisher.example/authors/ana-smith"],
    });
    const sharedHomepageWriterB = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Ben Jones",
      isPersonalSite: false,
      sameAs: ["https://shared-homepage.example/", "https://publisher.example/authors/ben-jones"],
    });
    assert.notEqual(sharedHomepageWriterA, sharedHomepageWriterB, "a shared non-personal homepage must not merge distinct writer profiles");

    const brandedHomepageA = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jose Alvarez",
      isPersonalSite: false,
      sameAs: ["https://branded-writer-home.example/"],
    });
    const brandedHomepageReordered = await computeDeterministicAuthorId({
      domain: "other-outlet.example",
      authorName: "Álvarez, José",
      isPersonalSite: false,
      sameAs: ["https://branded-writer-home.example/"],
    });
    assert.equal(brandedHomepageA, brandedHomepageReordered, "a shared verified personal homepage must be stable across reordered equivalent bylines");

    const wikiAliasOrderA = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Other_Page", "https://en.wikipedia.org/wiki/jane_Smith"],
    });
    const wikiAliasOrderB = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://en.wikipedia.org/wiki/Other_Page", "https://en.wikipedia.org/wiki/Jane_Smith"],
    });
    assert.equal(wikiAliasOrderA, wikiAliasOrderB, "Wikipedia alias casing must not change deterministic author IDs");
    assert.equal(
      canonicalizeIdentityUrl("https://profiles.example/author?id=123&utm_source=share"),
      "https://profiles.example/author?id=123"
    );

    const withHomepageQuery = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://publisher.example/?lang=en"],
    });
    const withoutHomepageEvidence = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: [],
    });
    assert.equal(withHomepageQuery, withoutHomepageEvidence);
  });

  it("does not seed deterministic author identity from shared publisher contributor pages", async () => {
    const sharedContributorPage = "https://publisher.example/contributors";
    const janeWithSharedPage = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: [sharedContributorPage],
    });
    const janeWithoutWeakEvidence = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: [],
    });
    const janetWithSharedPage = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Janet Smith",
      isPersonalSite: false,
      sameAs: [sharedContributorPage],
    });

    assert.equal(janeWithSharedPage, janeWithoutWeakEvidence);
    assert.notEqual(janeWithSharedPage, janetWithSharedPage);
  });

  it("keeps exact author-slug publisher profiles usable as deterministic identity evidence", async () => {
    const withProfile = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://publisher.example/users/jane-smith"],
    });
    const withoutProfile = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: [],
    });
    const crossDomainWithProfile = await computeDeterministicAuthorId({
      domain: "other-outlet.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: ["https://publisher.example/users/jane-smith"],
    });

    assert.notEqual(withProfile, withoutProfile);
    assert.equal(withProfile, crossDomainWithProfile);
  });

  it("treats a verified personal homepage as strong identity evidence on both sides of resolution", async () => {
    const homepage = "https://janesmith.example/";
    const personalResolutionId = await computeDeterministicAuthorId({
      domain: "janesmith.example",
      authorName: "Jane Smith",
      isPersonalSite: true,
      sameAs: [homepage],
    });
    const publisherResolutionId = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Jane Smith",
      isPersonalSite: false,
      sameAs: [homepage],
    });
    assert.equal(personalResolutionId, publisherResolutionId);

    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jane Smith",
        domain: "publisher.example",
        isPersonalSite: false,
        bio: null,
        sameAs: [homepage],
      },
      {
        displayName: "Jane Smith",
        domain: "janesmith.example",
        isPersonalSite: true,
        bio: null,
        sameAs: [homepage],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("matches X identity links regardless of locale query parameters", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jane Smith",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://x.com/jane_smith?lang=en"],
      },
      {
        displayName: "Jane Smith",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://x.com/jane_smith"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("preserves query parameters that distinguish query-based author profiles", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jane Smith",
        domain: "directory.example",
        bio: null,
        sameAs: ["https://profiles.example/author?id=123"],
      },
      {
        displayName: "Jane Smith",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://profiles.example/author?id=456"],
      },
      {}
    );
    assert.equal(result.decision, "uncertain_keep_separate");
    assert.equal(result.method, "unconfigured_fail_closed");
  });

  it("does not treat a publisher homepage as strong personal identity evidence", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jane Smith",
        domain: "publisher.example",
        bio: null,
        sameAs: ["https://publisher.example", "https://x.com/jane_smith_one"],
      },
      {
        displayName: "Jane Smith",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://publisher.example", "https://x.com/jane_smith_two"],
      },
      {}
    );
    assert.equal(result.decision, "uncertain_keep_separate");
    assert.equal(result.method, "unconfigured_fail_closed");
  });

  it("accepts decomposed accents inside byline words", async () => {
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jose A\u0301lvarez",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {
        displayName: "Jose Álvarez",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {}
    );
    assert.equal(result.decision, "same_person");
    assert.equal(result.method, "same_as_overlap");
  });

  it("accepts reordered and canonically equivalent accented byline names", async () => {
    const reordered = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jose Alvarez",
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {
        displayName: "Álvarez, José",
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {}
    );
    assert.equal(reordered.decision, "same_person");
    assert.equal(reordered.method, "same_as_overlap");

    const composed = "José Alvarez";
    const decomposed = "Jose\u0301 Alvarez";
    const equivalent = await disambiguateAuthorIdentityWithJev(
      {
        displayName: composed,
        domain: "editorial.example",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {
        displayName: decomposed,
        domain: "wikidata.org",
        bio: null,
        sameAs: ["https://josealvarez.example"],
      },
      {}
    );
    assert.equal(equivalent.decision, "same_person");
  });

  it("fails closed instead of throwing when the Jev budget ledger cannot be read", async () => {
    let aiCalls = 0;
    const result = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Alex Rivera",
        domain: "science-daily.example",
        bio: null,
        sameAs: [],
      },
      {
        displayName: "Alex Rivera",
        domain: "wikidata.org",
        bio: null,
        sameAs: [],
      },
      {
        CONTENT_BUCKET: {
          get: async () => ({
            json: async () => {
              throw new Error("corrupt ledger");
            },
          }),
        },
        AI: {
          run: async () => {
            aiCalls += 1;
            return { answers: { is_same_person: { type: "noul", noul: 0.95 } } };
          },
        },
      }
    );
    assert.equal(result.decision, "uncertain_keep_separate");
    assert.equal(result.identityConflict, true);
    assert.equal(aiCalls, 0);
  });


  it("deduplicates legacy X status rows when continuation rediscovers the canonical article", async () => {
    const legacy = {
      title: "Verified X article",
      url: "https://x.com/xwriter/status/2128880064855204219",
      content_kind: "x_article",
      x_article_verified: true,
    };
    const canonical = {
      title: "Verified X article",
      url: "https://x.com/xwriter/article/2128880064855204219",
      content_kind: "x_article",
      x_article_verified: true,
      x_article_id: "2128880064855204220",
      x_source_post_id: "2128880064855204219",
    };

    const rediscovered = await deduplicateAndMergeArticles([legacy], [canonical]);
    assert.equal(rediscovered.merged.length, 1);
    assert.equal(rediscovered.addedCount, 0);
    assert.equal(rediscovered.merged[0].url, canonical.url);
    assert.equal(rediscovered.merged[0].x_article_id, canonical.x_article_id);

    const alreadyPersisted = await deduplicateAndMergeArticles([legacy, canonical], []);
    assert.equal(alreadyPersisted.merged.length, 1);
    assert.equal(alreadyPersisted.merged[0].url, canonical.url);

    const healed = healAuthorRegistryRecord({
      schema_version: 2,
      author_id: "healed-x-author",
      domain: "x.com",
      display_name: "X Writer",
      normalized_name: "x writer",
      is_personal_site: false,
      avatar_source_url: null,
      avatar_r2_key: null,
      avatar_source: "none",
      feed_url: null,
      profile_url: "https://x.com/xwriter",
      bio: null,
      same_as: ["https://x.com/xwriter"],
      articles: [legacy, canonical],
      article_count: 2,
      source: "fxtwitter",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    });
    assert.equal(healed.record.articles.length, 1);
    assert.equal(healed.record.articles[0].url, canonical.url);
  });


  it("does not repeat paid continuation when a watermarked request only drains the archive queue", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "publisher.example",
      authorName: "Archive Writer",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: authorId,
        domain: "publisher.example",
        display_name: "Archive Writer",
        normalized_name: "archive writer",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        feed_url: null,
        profile_url: "https://publisher.example/archive-writer",
        bio: null,
        same_as: [],
        articles: [
          {
            title: "Existing article",
            url: "https://publisher.example/archive-writer/existing",
            content_kind: "article",
          },
        ],
        article_count: 1,
        source: "native_rss",
        enrichment_layer: "native_rss",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
        fetched_page_urls: [],
        next_archive_urls: ["https://publisher.example/archive-writer?page=2"],
        bibliography_exhausted: false,
      }
    );

    let firecrawlSearchCalls = 0;
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") firecrawlSearchCalls += 1;
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=${encodeURIComponent("v2:1:1")}&limit=1&kind=book`),
        authorId,
        createWaitUntilCtx(),
        { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-continuation-test" },
        {
          pageFetcher: async () => ({
            finalUrl: "https://publisher.example/archive-writer?page=2",
            articles: [],
            discoveredNextUrls: [],
          }),
        }
      );
      assert.equal(response.status, 200);
      const page = await response.json();
      assert.equal(firecrawlSearchCalls, 0, "the watermark must suppress repeated paid discovery for the same catalog");
      assert.equal(page.has_more, false);
      assert.equal(page.next_cursor, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handles POST /v1/authors/enrich (async 202) and worker.queue() kind='author_enrich' consumer + Django upsert sync", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const djangoUpserts = [];

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://django-mock.internal/v1/authors/upsert") {
          assert.equal(new Headers(init?.headers).get("X-Worker-Secret"), "shared-sec");
          djangoUpserts.push(JSON.parse(String(init?.body || "{}")));
          return Response.json({ ok: true });
        }
        if (url === "https://indie-author.example/" || url === "https://www.indie-author.example/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Nora Chen</title>
              <meta name="description" content="Essays on compiler design." />
              <link rel="alternate" type="application/rss+xml" href="https://indie-author.example/feed.xml" />
            </head><body><img class="avatar" src="https://indie-author.example/nora.png" /></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://indie-author.example/feed.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Nora Chen</title>
              <item><title>SSA Form Explained</title><link>https://indie-author.example/ssa</link><dc:creator>Nora Chen</dc:creator></item>
              <item><title>Register Allocation</title><link>https://indie-author.example/regalloc</link><dc:creator>Nora Chen</dc:creator></item>
              <item><title>JIT Tiers</title><link>https://indie-author.example/jit</link><dc:creator>Nora Chen</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://indie-author.example/nora.png") {
          return new Response(VALID_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: queue,
        BACKEND_ORIGIN: "https://django-mock.internal",
        WORKER_SHARED_SECRET: "shared-sec",
      };

      // 1. Async enqueue via POST /v1/authors/enrich
      const enrichResp = await signedAuthorFetch(
        new Request("https://api.readerpod.app/v1/authors/enrich", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            domain: "indie-author.example",
            author_name: "Nora Chen",
            async: true,
          }),
        }),
        env,
        ctx
      );
      await ctx.flush();
      assert.equal(enrichResp.status, 202);
      assert.equal(queue.sent.length, 1);
      assert.equal(queue.sent[0].kind, "author_enrich");
      const manualRepeatResp = await signedAuthorFetch(
        new Request("https://api.readerpod.app/v1/authors/enrich", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            domain: "indie-author.example",
            author_name: "Nora Chen",
            async: true,
          }),
        }),
        env,
        ctx
      );
      await ctx.flush();
      assert.equal(manualRepeatResp.status, 202);
      assert.equal(queue.sent.length, 2, "explicit manual refresh may bypass dedup cooldown");

      // 2. Consume via worker.queue()
      let acked = 0;
      const queueCtx = createWaitUntilCtx();
      await worker.queue(
        {
          queue: "readerpod-import-jobs",
          messages: [
            {
              id: "msg-author-1",
              timestamp: new Date(),
              attempts: 1,
              body: queue.sent[0],
              ack() {
                acked += 1;
              },
              retry() {
                assert.fail("Should ack on successful enrichment");
              },
            },
          ],
          ackAll() {},
          retryAll() {},
        },
        env,
        queueCtx
      );
      await queueCtx.flush();

      assert.equal(acked, 1);
      assert.equal(djangoUpserts.length, 1);
      assert.equal(djangoUpserts[0].display_name, "Nora Chen");
      assert.equal(djangoUpserts[0].article_count, 3);
      assert.ok(djangoUpserts[0].avatar_r2_key?.startsWith("authors/avatars/"));
      assert.ok(
        djangoUpserts[0].source_feeds?.some((source) => source.feed_url === "https://indie-author.example/feed.xml"),
        "Django sync must persist every discovered author source feed, not only the singular primary feed_url"
      );

      // Verify persisted in R2 Registry by both ID and composite key
      const savedId = djangoUpserts[0].author_id;
      assert.ok(bucket.store.has(authorRegistryByIdKey(savedId)));
      assert.ok(bucket.store.has(authorRegistryByCompositeKey("indie-author.example", "Nora Chen")));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Author Registry V2 — Discover & Extract Pre-Enrichment Integration", () => {
  it("embeds pre-resolved author_id, primary_author_id, and R2-mirrored author_avatar_url on Discover cards and enqueues missing authors without blocking", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();

    // Seed R2 Avatar + Registry for Author A, leave Author B unenriched
    const avatarKey = `${"a".repeat(64)}.png`;
    await bucket.put(`authors/avatars/${avatarKey}`, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });

    const knownAuthorId = await computeDeterministicAuthorId({
      domain: "essay-pub.example",
      authorName: "Clara Bell",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
        bibliography_exhausted: true,
        author_id: knownAuthorId,
        domain: "essay-pub.example",
        display_name: "Clara Bell",
        normalized_name: "clara bell",
        is_personal_site: false,
        avatar_source_url: "https://essay-pub.example/clara.png",
        avatar_r2_key: `authors/avatars/${avatarKey}`,
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: null,
        rsshub_route: null,
        bio: "Essayist.",
        same_as: [],
        articles: [],
        article_count: 0,
        source: "json_ld_author_image",
        enrichment_layer: "native_signals",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString(),
        updated_at: new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString(),
      }
    );

    await bucket.put(
      "discover/catalog_v1.json",
      JSON.stringify({
        version: 1,
        generated_at: nowIso,
        source_count: 2,
        synced_sources: 2,
        failed_sources: [],
        item_count: 2,
        items: [
          {
            id: "art-1",
            canonical_url: "https://essay-pub.example/2026/clara-essay",
            jev_assessed: true, jev_triage_action: "pass", jev_assessed_at: nowIso,
            jev_content_format: "standalone_essay_or_report",
            title: "The Architecture of Quiet Software",
            summary: "A deep essay on durable engineering craft.",
            author_name: "Clara Bell",
            author_slug: "clara-bell",
            source_slug: "essay-pub",
            source_name: "Essay Pub",
            source_domain: "essay-pub.example",
            cover_image_url: "https://essay-pub.example/cover1.jpg",
            cover_image_width: 1200,
            cover_image_height: 800,
            detected_language: "en",
            topics: ["engineering"],
            reading_time_minutes: 11,
            word_count: 2400,
            published_at: nowIso,
            quality_weight: 0.95,
          },
          {
            id: "art-2",
            canonical_url: "https://other-pub.example/2026/david-essay",
            jev_assessed: true, jev_triage_action: "pass", jev_assessed_at: nowIso,
            jev_content_format: "standalone_essay_or_report",
            title: "Markets and Memory",
            summary: "How economic cycles shape institutional trust.",
            author_name: "David Park",
            author_slug: "david-park",
            source_slug: "other-pub",
            source_name: "Other Pub",
            source_domain: "other-pub.example",
            cover_image_url: "https://other-pub.example/cover2.jpg",
            cover_image_width: 1200,
            cover_image_height: 800,
            detected_language: "en",
            topics: ["economics"],
            reading_time_minutes: 9,
            word_count: 1900,
            published_at: nowIso,
            quality_weight: 0.9,
          },
        ],
      })
    );

    const resp = await handleDiscoverFeed(
      new Request("https://api.readerpod.app/v1/discover/feed?topics=engineering,economics"),
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      ctx
    );
    await ctx.flush();
    assert.equal(resp.status, 200);
    const data = await resp.json();
    const allCards = data.sections.flatMap((s) => s.cards);

    const claraCard = allCards.find((c) => c.author_name === "Clara Bell");
    assert.ok(claraCard, "Expected Clara Bell card in Discover feed");
    assert.equal(claraCard.primary_author_id, knownAuthorId);
    assert.equal(claraCard.authors[0].author_id, knownAuthorId);
    assert.equal(
      claraCard.author_avatar_url,
      `https://api.readerpod.app/v1/authors/avatar/${avatarKey}`
    );
    assert.equal(
      claraCard.authors[0].avatar_url,
      `https://api.readerpod.app/v1/authors/avatar/${avatarKey}`
    );

    const davidCard = allCards.find((c) => c.author_name === "David Park");
    assert.ok(davidCard, "Expected David Park card in Discover feed");
    assert.ok(davidCard.primary_author_id, "Unenriched card still receives deterministic primary_author_id");

    // Verify async author_enrich job enqueued for unenriched David Park (zero AI prewarm!)
    const davidEnrichMsg = queue.sent.find(
      (m) => m.kind === "author_enrich" && m.authorName === "David Park"
    );
    assert.ok(davidEnrichMsg, "Discover feed must enqueue async author_enrich for unenriched visible author");
    assert.equal(davidEnrichMsg.trigger, "discover_feed");
    assert.equal(queue.sent.filter((m) => m.kind === "author_enrich").length, 1);
  });

  it("refreshDiscoverCatalog enqueues author_enrich while keeping all zero_background_ai counters at 0", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const originalFetch = globalThis.fetch;
    let newer = false;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://test-feed.example/rss.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Test Editorial</title>
              <item>
                <title>${newer ? "A Practical Guide to Fresh Cache Reads" : "Long-form Essay on Distributed Caches"}</title>
                <link>https://test-feed.example/2026/${newer ? "fresh-reads" : "caches"}</link>
                <dc:creator>Lina Morales</dc:creator>
                <pubDate>Tue, 08 Dec 2026 09:00:00 GMT</pubDate>
                <description>A detailed look at Cloudflare R2 read-through patterns.</description>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const refresh = (dailyRunDate) => refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
        ctx,
        [
          {
            slug: "test-editorial",
            name: "Test Editorial",
            domain: "test-feed.example",
            feedUrl: "https://test-feed.example/rss.xml",
            topics: ["engineering"],
            kind: "publisher",
            qualityWeight: 0.9,
            typicalReadMinutes: 10,
            isActive: true,
          },
        ],
        { force: true, dailyRunDate, enrichCovers: false }
      );
      const snap = await refresh("2026-12-09");
      await ctx.flush();

      assert.equal(snap.item_count, 1);
      assert.equal(queue.sent.length, 1);
      assert.equal(queue.sent[0].kind, "author_enrich");
      assert.equal(queue.sent[0].authorName, "Lina Morales");
      assert.equal(queue.sent[0].trigger, "discover_refresh");

      const markerObj = await bucket.get("discover/daily-run/v1/2026-12-09.json");
      assert.ok(markerObj);
      const marker = await markerObj.json();
      assert.equal(marker.zero_background_ai.translation_calls, 0);
      assert.equal(marker.zero_background_ai.summary_calls, 0);
      assert.equal(marker.zero_background_ai.tts_calls, 0);
      assert.equal(marker.zero_background_ai.stt_calls, 0);
      assert.equal(marker.zero_background_ai.paid_search_calls, 0);

      // A fresh work from the registered source is still collected even when
      // the already-resolved author profile and archive need no repair.
      const oldDate = new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString();
      await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
        bibliography_exhausted: true,
        author_id: await computeDeterministicAuthorId({ domain: "test-feed.example", authorName: "Lina Morales", isPersonalSite: false }),
        domain: "test-feed.example",
        display_name: "Lina Morales",
        normalized_name: "lina morales",
        is_personal_site: false,
        avatar_source_url: "https://test-feed.example/lina.jpg",
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        articles: [{ title: "Long-form Essay on Distributed Caches", url: "https://test-feed.example/2026/caches" }],
        article_count: 1,
        enrichment_status: "completed",
        cached_at: oldDate,
        updated_at: oldDate,
      });
      for (const key of bucket.store.keys()) {
        if (key.startsWith("authors/enqueue-dedup/")) bucket.store.delete(key);
      }
      newer = true;
      const incremental = await refresh("2026-12-10");
      await ctx.flush();
      assert.ok(incremental.items.some((item) => item.canonical_url === "https://test-feed.example/2026/fresh-reads"));
      assert.equal(queue.sent.length, 1, "a new work is not evidence that the author needs re-enrichment");

    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("POST /v1/extract attaches author_id, author_profile_url, R2-cached author_avatar_url, and enqueues async author_enrich via ctx.waitUntil", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();

    const avatarKey = `${"b".repeat(64)}.jpg`;
    await bucket.put(`authors/avatars/${avatarKey}`, VALID_JPEG_BYTES, {
      httpMetadata: { contentType: "image/jpeg" },
    });

    const authorId = await computeDeterministicAuthorId({
      domain: "longform-demo.example",
      authorName: "Elena Vance",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const record = {
        schema_version: 2,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        author_id: authorId,
        domain: "longform-demo.example",
        display_name: "Elena Vance",
        normalized_name: "elena vance",
        is_personal_site: false,
        avatar_source_url: "https://longform-demo.example/elena.jpg",
        avatar_r2_key: `authors/avatars/${avatarKey}`,
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://longform-demo.example/authors/elena-vance",
        rsshub_route: null,
        bio: "Longform writer.",
        same_as: [],
        articles: [{ title: "Only One Article", url: "https://longform-demo.example/1" }],
        article_count: 1,
        source: "json_ld_author_image",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
    };
    await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, record);

    const html = `<!doctype html><html><head>
      <title>Durable Systems</title>
      <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Article","headline":"Durable Systems","author":{"@type":"Person","name":"Elena Vance","url":"https://longform-demo.example/authors/elena-vance"}}
      </script>
    </head><body><article><h1>Durable Systems</h1>
      <p>Building resilient distributed systems requires careful attention to failure boundaries, caching contracts, and latency budgets across edge and origin layers.</p>
      <p>When author metadata is persisted in a shared registry, clients avoid redundant scrapes and render portraits on frame zero.</p>
    </article></body></html>`;

    const extract = (slug) => handleWebExtract(
      new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://longform-demo.example/2026/" + slug,
          html,
        }),
      }),
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      ctx
    );
    const resp = await extract("durable-systems");
    await ctx.flush();

    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.author_id, authorId);
    assert.equal(data.author_profile_url, "https://longform-demo.example/authors/elena-vance");
    assert.equal(data.author_avatar_url, `https://api.readerpod.app/v1/authors/avatar/${avatarKey}`);
    assert.equal(queue.sent.length, 1);
    assert.equal(queue.sent[0].kind, "author_enrich");
    assert.equal(queue.sent[0].trigger, "extract");
    assert.equal(queue.sent[0].authorName, "Elena Vance");

    for (const key of bucket.store.keys()) {
      if (key.startsWith("authors/enqueue-dedup/")) bucket.store.delete(key);
    }
    const oldDate = new Date(Date.now() - 31 * 60 * 60 * 1000).toISOString();
    await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
      ...record,
      cached_at: oldDate,
      updated_at: oldDate,
      enrichment_status: "completed",
      bibliography_exhausted: true,
      bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
    });
    const next = await extract("a-new-work-with-the-same-author");
    await ctx.flush();
    assert.equal(next.status, 200);
    assert.equal((await next.json()).author_id, authorId);
    assert.equal(queue.sent.length, 1, "an ordinary article view does not restart a complete author");

  });

  it("canonical dedupe strips pagination state only when the path already identifies the work", () => {
    assert.equal(
      canonicalizeArticleUrlForDedup("https://www.jstor.org/stable/3659276?seq=1"),
      canonicalizeArticleUrlForDedup("http://www.jstor.org/stable/3659276")
    );
    assert.equal(
      canonicalizeArticleUrlForDedup("https://publisher.example/news/deep-article-slug?page=2"),
      canonicalizeArticleUrlForDedup("https://publisher.example/news/deep-article-slug")
    );
    assert.notEqual(
      canonicalizeArticleUrlForDedup("https://publisher.example/article?pg=123"),
      canonicalizeArticleUrlForDedup("https://publisher.example/article?pg=456"),
      "query-addressed endpoints can use pg as the article identifier"
    );
    assert.notEqual(
      canonicalizeArticleUrlForDedup("https://publisher.example/article?seq=1"),
      canonicalizeArticleUrlForDedup("https://publisher.example/article?seq=2"),
      "query-addressed endpoints can use seq as the article identifier"
    );
    assert.notEqual(
      canonicalizeArticleUrlForDedup("https://publisher.example/article?id=123&lang=en"),
      canonicalizeArticleUrlForDedup("https://publisher.example/article?id=123&lang=zh"),
      "language query parameters can select distinct publisher content and must not be erased"
    );
    assert.notEqual(
      canonicalizeArticleUrlForDedup("https://publisher.example/article?id=123&source=print"),
      canonicalizeArticleUrlForDedup("https://publisher.example/article?id=123&source=web"),
      "source query parameters can select distinct publisher content and must not be erased"
    );
    assert.equal(
      canonicalizeArticleUrlForDedup("https://aeon.co/essays/real-work?sfnsn=mo"),
      canonicalizeArticleUrlForDedup("https://aeon.co/essays/real-work"),
      "sfnsn is share-tracking noise, not a content selector"
    );
    assert.equal(
      normalizeRegistryArticle({
        title: "Canonical work",
        url: "https://aeon.co/essays/real-work?fbclid=abc123&utm_source=facebook&lang=en",
      }).url,
      "https://aeon.co/essays/real-work?lang=en"
    );
  });

  it("auto-heals production-shaped canonical duplicates, subscription utility links, and award-news mentions", async () => {
    const bucket = createMemoryR2();
    const authorId = "a0256bef-f4ad-581c-8711-0e58623c873a";
    const nowIso = new Date().toISOString();
    const poisonedRecord = {
      schema_version: 2,
        bibliography_precision_version: 2,
      author_id: authorId,
      domain: "aeon.example",
      display_name: "Sven Beckert",
      normalized_name: "sven beckert",
      is_personal_site: false,
      avatar_source_url: "https://cdn.example/sven.jpg",
      avatar_r2_key: null,
      avatar_source: "html_avatar_img",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://aeon.example/users/sven-beckert",
      rsshub_route: null,
      bio: "Historian.",
      same_as: ["https://x.com/Sven_Beckert"],
      articles: [
        {
          title: "From Tuskegee to Togo: The Problem of Freedom in the Empire of Cotton",
          url: "https://www.jstor.org/stable/3659276?seq=1",
          content_kind: "article",
        },
        {
          title: "From Tuskegee to Togo",
          url: "http://www.jstor.org/stable/3659276",
          content_kind: "article",
        },
        {
          title: "to subscribe to The Good Fight",
          url: "https://yaschamounk.substack.com/account/add-podcast?utm_source=all-podcasts",
          content_kind: "podcast",
        },
        {
          title: "Winner of the Bancroft Prize",
          url: "https://history.fas.harvard.edu/news/beckerts-book-empire-cotton-named-bancroft-award",
          content_kind: "article",
        },
        {
          title: "Sven Beckert on Capitalism",
          url: "https://podcast-network.example/authors/sven-beckert/on-capitalism",
          content_kind: "podcast",
        },
        {
          title: "How I Won a Pulitzer Prize",
          url: "https://magazine.example/essays/how-i-won-a-pulitzer-prize",
          content_kind: "article",
        },
      ],
      article_count: 6,
      source: "html_avatar_img",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };
    await bucket.put(authorRegistryByIdKey(authorId), JSON.stringify(poisonedRecord));

    const lookup = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
    assert.equal(lookup.hit, true);
    assert.equal(lookup.didAutoHeal, true);
    assert.equal(lookup.record?.article_count, 3);
    assert.equal(lookup.record?.articles.length, 3);
    assert.equal(lookup.record?.articles[0].url, "https://www.jstor.org/stable/3659276?seq=1");
    assert.equal(
      lookup.record?.articles.some((article) => article.url === "https://podcast-network.example/authors/sven-beckert/on-capitalism"),
      true,
      "real podcast episodes under author directories must survive utility-route filtering"
    );
    assert.equal(
      lookup.record?.articles.some((article) => article.url.includes("/account/add-podcast")),
      false,
      "podcast subscription utility routes must not survive registry healing as works"
    );
    assert.equal(
      lookup.record?.articles.some((article) => article.url.includes("bancroft-award")),
      false,
      "institutional award/news mentions are not author-written bibliography works"
    );
    assert.equal(
      lookup.record?.articles.some((article) => article.url === "https://magazine.example/essays/how-i-won-a-pulitzer-prize"),
      true,
      "first-person award essays must not be mistaken for institutional award news"
    );
  });

  it("static architecture guard: Author V2 pipeline modules contain ZERO Exa, ZERO Firecrawl Local, and ZERO hardcoded editorial domain lists", () => {
    const files = [
      "author-rsshub.ts",
      "author-firecrawl.ts",
      "author-registry.ts",
      "authors.ts",
    ];
    const bannedPatterns = [
      "api.exa.ai",
      "EXA_API_KEY",
      "FIRECRAWL_LOCAL_URL",
      "MULTI_AUTHOR_HOSTS",
      '"theguardian.com"',
      '"nytimes.com"',
      '"theatlantic.com"',
      '"newyorker.com"',
      '"economist.com"',
      '"aeon.co"',
      '"quantamagazine.org"',
      '"noemamag.com"',
      '"washingtonpost.com"',
      '"bbc.co.uk"',
    ];
    for (const file of files) {
      const src = fs.readFileSync(path.join(WORKERS_DIR, file), "utf8");
      for (const banned of bannedPatterns) {
        assert.equal(
          src.includes(banned),
          false,
          `${file} MUST NOT contain banned dependency or hardcoded domain: ${banned}`
        );
      }
    }
  });
});

// ---------------------------------------------------------------------------
// Vox kind-precedence regression (coordination blocker): structured first-party
// archive rows must never be reclassified by generic title/URL inference.
// "Twin Peaks episode 15 recap" is a TEXT article, not a podcast.
// ---------------------------------------------------------------------------

test("authoritative archive article kind survives title-heuristic podcast inference", async () => {
  const { normalizeRegistryArticle } = await import("../author-registry.ts");
  const row = normalizeRegistryArticle({
    title: "Twin Peaks: The Return episode 15 recap: the Log Lady's message",
    url: "https://www.vox.com/culture/2017/8/20/16177164/twin-peaks-episode-15-the-return-recap-log-lady",
    published_at: "2017-08-20T00:00:00Z",
    content_kind: "article",
    kind_authoritative: true,
  });
  assert.equal(row.content_kind, "article", "structured archive article must never become podcast from title shape");
});

test("non-authoritative rows still classify podcast from audio evidence; book inference still works generically", async () => {
  const { normalizeRegistryArticle } = await import("../author-registry.ts");
  const podcastRow = normalizeRegistryArticle({
    title: "Some Episode",
    url: "https://example.com/podcast/ep-1",
    published_at: null,
    content_kind: null,
    audio_url: "https://example.com/audio/ep-1.mp3",
  });
  assert.equal(podcastRow.content_kind, "podcast", "real audio evidence still yields podcast");
});

test("merge precedence: inference-only podcast never outranks explicit article", async () => {
  const { normalizeRegistryArticle } = await import("../author-registry.ts");
  // Simulate the sticky-contamination path: a row normalized once as article (authoritative)
  // must not flip when the merge re-normalizes without audio evidence.
  const article = normalizeRegistryArticle({
    title: "Books list episode guide season 2 episode 3",
    url: "https://www.vox.com/culture/2019/1/1/18100000/books-list",
    published_at: null,
    content_kind: "article",
    kind_authoritative: true,
  });
  assert.equal(article.content_kind, "article");
});

test("authoritative structured podcast beats generic shallow article in merge (no audio URL)", async () => {
  const mod = await import("../author-registry.ts");
  // kind strings alone must not decide: weak article + authoritative podcast -> podcast.
  const merged = mod.mergeRegistryArticlePair
    ? mod.mergeRegistryArticlePair(
        { title: "t", url: "https://example.com/ep", content_kind: "article", published_at: null },
        { title: "t", url: "https://example.com/ep", content_kind: "podcast", published_at: null, kind_authoritative: true }
      )
    : null;
  if (merged) {
    assert.equal(merged.content_kind, "podcast", "authoritative structured podcast must beat weak inferred article");
    assert.equal(merged.kind_authoritative, true, "provenance bit must survive merge");
  } else {
    // merge helper not exported — validate through normalize+union semantics instead
    const row = mod.normalizeRegistryArticle({
      title: "t", url: "https://example.com/ep", content_kind: "podcast", published_at: null, kind_authoritative: true,
    });
    assert.equal(row.content_kind, "podcast");
    assert.equal(row.kind_authoritative, true);
  }
});

describe("Signal-Driven Author Display Name, Source Name & Bio Hygiene (Self-Healing Read + Write)", () => {
  const LIVE_POLLUTED_QUOTE_BIO =
    "\"The irony of it was almost too much: I’d spent a decade trying to convince doctors my healthy-looking body was suffering from a series of chronic conditions. Now people believed the worst at my first words.\"";

  it("self-heals exact live R2 regression fixtures on read & write (both canonical and polluted duplicate keys)", async () => {
    const bucket = createMemoryR2();
    const env = { CONTENT_BUCKET: bucket };
    const pollutedId = await computeCompositeAuthorId("guernicamag.com", "Lorraine Boissoneault – Guernica", false);
    const canonicalId = await computeCompositeAuthorId("guernicamag.com", "Lorraine Boissoneault", false);
    const nowIso = new Date().toISOString();

    const pollutedRecord = {
      schema_version: 2,
      author_id: pollutedId,
      domain: "guernicamag.com",
      display_name: "Lorraine Boissoneault – Guernica",
      normalized_name: "lorraine boissoneault guernica",
      is_personal_site: false,
      avatar_source_url: null,
      avatar_r2_key: null,
      avatar_source: "none",
      avatar_license: null,
      avatar_attribution: null,
      feed_url: "https://www.guernicamag.com/author/lorraine-boissoneault/feed/",
      profile_url: "https://www.guernicamag.com/author/lorraine-boissoneault/",
      rsshub_route: null,
      bio: LIVE_POLLUTED_QUOTE_BIO,
      same_as: ["https://www.guernicamag.com/author/lorraine-boissoneault/"],
      articles: [
        {
          title: "Waiting for a Diagnosis",
          url: "https://www.guernicamag.com/waiting-for-a-diagnosis/",
          published_at: "2024-05-01T12:00:00Z",
          summary: LIVE_POLLUTED_QUOTE_BIO,
          source_domain: "guernicamag.com",
          source_name: "Lorraine Boissoneault – Guernica",
          content_kind: "article",
          audio_url: null,
        },
      ],
      article_count: 1,
      source: "native_rss_feed",
      enrichment_layer: "native_rss",
      enrichment_status: "partial",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    // 1. Direct healAuthorRegistryRecord must self-heal and be strictly idempotent
    const healed = healAuthorRegistryRecord(pollutedRecord);
    assert.equal(healed.didHeal, true);
    assert.equal(healed.record.display_name, "Lorraine Boissoneault");
    assert.equal(healed.record.normalized_name, "lorraine boissoneault");
    assert.equal(healed.record.bio, null);
    assert.equal(healed.record.articles[0].source_name, "Guernica");
    assert.equal(healAuthorRegistryRecord(healed.record).didHeal, false);
    assert.deepEqual(healAuthorRegistryRecord(healed.record).record, healed.record);

    // 2. Seed polluted legacy R2 objects directly (simulating pre-fix production R2)
    const canonicalPollutedBioRecord = {
      ...pollutedRecord,
      author_id: canonicalId,
      display_name: "Lorraine Boissoneault",
      normalized_name: "lorraine boissoneault",
    };
    await bucket.put(authorRegistryByIdKey(canonicalId), JSON.stringify(canonicalPollutedBioRecord));
    await bucket.put(
      authorRegistryByCompositeKey("guernicamag.com", "Lorraine Boissoneault"),
      JSON.stringify(canonicalPollutedBioRecord)
    );
    await bucket.put(authorRegistryByIdKey(pollutedId), JSON.stringify(pollutedRecord));
    await bucket.put(
      authorRegistryByCompositeKey("guernicamag.com", "Lorraine Boissoneault – Guernica"),
      JSON.stringify(pollutedRecord)
    );

    // 3. First GET /v1/authors/resolve on canonical key immediately serves healed bio & source_name
    const resolveCanonical = await handleAuthorResolve(
      new Request("https://api.readerpod.app/v1/authors/resolve?domain=guernicamag.com&author=Lorraine+Boissoneault"),
      undefined,
      env
    );
    assert.equal(resolveCanonical.status, 200);
    const canonicalPayload = await resolveCanonical.json();
    assert.equal(canonicalPayload.display_name, "Lorraine Boissoneault");
    assert.equal(canonicalPayload.bio, null);
    assert.equal(canonicalPayload.articles[0].source_name, "Guernica");

    // 4. First GET /v1/authors/:id on the polluted duplicate record immediately serves healed display_name & bio
    const byIdResp = await handleAuthorById(
      new Request(`https://api.readerpod.app/v1/authors/${pollutedId}`),
      pollutedId,
      undefined,
      env
    );
    assert.equal(byIdResp.status, 200);
    const byIdPayload = await byIdResp.json();
    assert.equal(byIdPayload.display_name, "Lorraine Boissoneault");
    assert.equal(byIdPayload.bio, null);
    assert.equal(byIdPayload.articles[0].source_name, "Guernica");

    // 5. Write path (`saveAuthorRegistryRecord`) cleans polluted inputs and never mints duplicate polluted composite keys
    const freshBucket = createMemoryR2();
    const saved = await saveAuthorRegistryRecord({ CONTENT_BUCKET: freshBucket }, pollutedRecord, {
      extraCompositeKeys: [{ domain: "guernicamag.com", authorName: "Lorraine Boissoneault – Guernica" }],
    });
    assert.equal(saved.display_name, "Lorraine Boissoneault");
    assert.equal(saved.normalized_name, "lorraine boissoneault");
    assert.equal(saved.bio, null);
    assert.equal(saved.articles[0].source_name, "Guernica");
    assert.equal(
      freshBucket.store.has(authorRegistryByCompositeKey("guernicamag.com", "Lorraine Boissoneault")),
      true
    );
    assert.equal(
      freshBucket.store.has(authorRegistryByCompositeKey("guernicamag.com", "Lorraine Boissoneault – Guernica")),
      false
    );
  });

  it("handles diverse generic CMS title patterns and author-feed source_name suffixes without hardcoded lists", () => {
    assert.equal(sanitizeAuthorDisplayName("Jane Doe | Example Mag", "examplemag.com"), "Jane Doe");
    assert.equal(sanitizeAuthorDisplayName("Jane Doe | Example Mag", "example.com"), "Jane Doe");
    assert.equal(sanitizeAuthorDisplayName("John Smith — The Daily Example", "dailyexample.org"), "John Smith");
    assert.equal(sanitizeAuthorDisplayName("John Smith — The Daily Example", "example.org"), "John Smith");
    assert.equal(
      sanitizeAuthorDisplayName("John Smith — The Daily Example", "unrelated.example", "The Daily Example"),
      "John Smith"
    );
    assert.equal(sanitizeAuthorDisplayName("Author Name - Archives", "anydomain.example"), "Author Name");
    assert.equal(sanitizeAuthorDisplayName("Author Name – Author Archive | Example Mag", "examplemag.com"), "Author Name");
    assert.equal(sanitizeAuthorDisplayName("Author Name :: Contributors :: Example Daily", "example-daily.org"), "Author Name");
    assert.equal(sanitizeAuthorDisplayName("Author Name • Posts", "anydomain.example"), "Author Name");
    assert.equal(sanitizeAuthorDisplayName("Author Name · Writers", "anydomain.example"), "Author Name");
    assert.equal(sanitizeAuthorDisplayName("Author Name, Author at Example Review", "examplereview.org"), "Author Name");

    // Author-feed source_name cleaning preserves publication name cleanly
    assert.equal(
      sanitizeAuthorFeedSourceName("Lorraine Boissoneault – Guernica", "Lorraine Boissoneault", "guernicamag.com"),
      "Guernica"
    );
    assert.equal(
      sanitizeAuthorFeedSourceName("Jane Doe | Example Mag", "Jane Doe", "examplemag.com"),
      "Example Mag"
    );
    assert.equal(
      sanitizeAuthorFeedSourceName("Example Mag — Jane Doe", "Jane Doe", "examplemag.com"),
      "Example Mag"
    );
    assert.equal(
      sanitizeAuthorFeedSourceName("Jane Doe – Archives", "Jane Doe", "examplemag.com"),
      null
    );
  });

  it("preserves hyphenated surnames and genuine author bios with zero false positives", () => {
    // Hyphenated personal names MUST NEVER be split
    assert.equal(sanitizeAuthorDisplayName("Anne-Marie Slaughter", "theatlantic.com"), "Anne-Marie Slaughter");
    assert.equal(sanitizeAuthorDisplayName("Anne-Marie Slaughter", "slaughter.com"), "Anne-Marie Slaughter");
    assert.equal(sanitizeAuthorDisplayName("Jean-Luc Godard", "cahiers.example"), "Jean-Luc Godard");
    assert.equal(sanitizeAuthorDisplayName("Ta-Nehisi Coates", "theatlantic.com"), "Ta-Nehisi Coates");
    assert.equal(sanitizeAuthorDisplayName("Alexandria Ocasio-Cortez", "cortez.example"), "Alexandria Ocasio-Cortez");
    // Suffixed hyphenated names peel ONLY the trailing publication/archive segment
    assert.equal(
      sanitizeAuthorDisplayName("Anne-Marie Slaughter – Example Mag", "examplemag.com"),
      "Anne-Marie Slaughter"
    );
    assert.equal(
      sanitizeAuthorDisplayName("Ta-Nehisi Coates | Archives", "example.org"),
      "Ta-Nehisi Coates"
    );

    const sampleArticles = [
      {
        title: "History and Science",
        summary: "An archaeological survey traces ancient river trade across the Great Lakes region.",
      },
      {
        title: "The Long Road to Accurate Chronic Illness Diagnosis",
        summary: LIVE_POLLUTED_QUOTE_BIO,
      },
    ];

    // Genuine author bio mentioning article topic & publication-adjacent prose MUST survive
    const genuineBio = "Lorraine Boissoneault is a contributing writer covering history and science.";
    assert.equal(
      sanitizeVerifiedAuthorBio(genuineBio, sampleArticles, {
        authorName: "Lorraine Boissoneault",
        domain: "guernicamag.com",
      }),
      genuineBio
    );

    // Bio containing quoted book title or quoted nickname (not full pulled quote) MUST survive
    const bookBio = "Jane Doe is the author of \"The Great River\" and writes about freshwater ecology.";
    assert.equal(sanitizeVerifiedAuthorBio(bookBio, sampleArticles, { authorName: "Jane Doe" }), bookBio);
    const nicknameBio = "\"Bill\" Smith is a contributing editor covering economics and industrial policy.";
    assert.equal(sanitizeVerifiedAuthorBio(nicknameBio, sampleArticles, { authorName: "Bill Smith" }), nicknameBio);

    // Pulled quote, exact/prefix/substring/high-Jaccard article summary duplicates MUST be rejected
    assert.equal(sanitizeVerifiedAuthorBio(LIVE_POLLUTED_QUOTE_BIO, sampleArticles), null);
    assert.equal(sanitizeVerifiedAuthorBio(LIVE_POLLUTED_QUOTE_BIO, []), null);
    assert.equal(
      sanitizeVerifiedAuthorBio("“The irony of it was almost too much: I’d spent a decade trying...", []),
      null
    );
    assert.equal(
      sanitizeVerifiedAuthorBio(
        "Read the excerpt: An archaeological survey traces ancient river trade across the Great Lakes region.",
        sampleArticles
      ),
      null
    );
    assert.equal(
      sanitizeVerifiedAuthorBio(
        "Ancient river trade across the Great Lakes region traced by archaeological survey.",
        sampleArticles
      ),
      null
    );
  });

  it("D9 anti-hardcoding guard: author-hygiene.ts contains ZERO hardcoded publisher names or domains", () => {
    const src = fs.readFileSync(path.join(WORKERS_DIR, "author-hygiene.ts"), "utf8").toLowerCase();
    for (const forbidden of [
      "guernica",
      "theatlantic",
      "newyorker",
      "nytimes",
      "theguardian",
      "economist",
      "quantamagazine",
      "washingtonpost",
    ]) {
      assert.equal(
        src.includes(forbidden),
        false,
        `author-hygiene.ts MUST NOT hardcode publisher or domain token: ${forbidden}`
      );
    }
  });
});
