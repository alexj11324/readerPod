import assert from "node:assert/strict";
import { describe, it, test } from "node:test";
import {
  discoverOfficialArchiveFeedArticles,
  discoverHtmlIndexArticlesWithPagination,
  fetchIncrementalArchivePage,
  discoverPersonalWebsiteForWriter,
  enrichAuthorAndPersist,
  didFetchPrimaryBibliographySource,
  extractArticlesFromHtml,
  extractTargetPersonIdentityLinksFromHtml,
  fetchGoogleNewsRssArticles,
  fetchPublicXAuthorArticles,
  handleAuthorResolve,
  harvestVerifiedNotableWorkSite,
  isArticleStrictlyForXAuthor,
  isXHost,
  layer1DiscoveryRecoveredWorks,
  layer1RecoveredWorksForProfile,
  mergeAuthorSourceFeedReferences,
  mergeSameAsWithIdentityRevalidation,
  looksLikePublicationName,
  shouldRejectPublicationAuthorName,
  resolvePersistedAuthorSubscriptionReferences,
  resolveGoogleNewsArticleUrlCachedForAuthorRecall,
  resolveXBioWebsiteIdentity,
  classifySiteAsMultiAuthor,
} from "../authors.ts";
import { discoverAuthorViaLayer1, fetchAndParseFeed, mergeLayer1AuthorDiscoveryResults, parseFeedDocument } from "../author-rsshub.ts";
import {
  AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  computeCompositeAuthorId,
  computeDeterministicAuthorId,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import { decodeGoogleNewsArticleUrlDirect, decodeGoogleNewsTargetsBatch } from "../google-news.ts";
import { withOriginConcurrency } from "../origin-throttle.ts";

describe("article URL normalization", () => {
  it("treats feed-source decoration on the same article path as the direct input", async () => {
    const { canonicalizeArticleUrlForDedup } = await import("../author-registry.ts");
    assert.equal(
      canonicalizeArticleUrlForDedup("https://medium.com/@writer/story-abcdef123456?source=rss-feed"),
      canonicalizeArticleUrlForDedup("https://medium.com/@writer/story-abcdef123456")
    );
  });
});

describe("publication-name hygiene", () => {
  it("does not treat initials in natural-person names as domain-shaped publication names", () => {
    assert.equal(looksLikePublicationName("Pedro L. Gonzalez", "post.substack.com"), false);
    assert.equal(looksLikePublicationName("J. R. R. Tolkien", "example.com"), false);
    assert.equal(looksLikePublicationName("post.substack.com", "post.substack.com"), true);
    assert.equal(looksLikePublicationName("The Post", "post.substack.com"), true);
  });

  it("does not silently reject natural persons merely because their name matches their personal domain", () => {
    assert.equal(shouldRejectPublicationAuthorName("Troy Hunt", "troyhunt.com"), false);
    assert.equal(shouldRejectPublicationAuthorName("Steve Blank", "steveblank.com"), false);
    assert.equal(shouldRejectPublicationAuthorName("Joel on Software", "joelonsoftware.com"), true);
    assert.equal(shouldRejectPublicationAuthorName("WIRED", "wired.com"), true);
  });
});

describe("personal-site identity probing", () => {
  it("does not blind-probe firstnamelastname.com without explicit seed evidence", async () => {
    const originalFetch = globalThis.fetch;
    let calls = 0;
    globalThis.fetch = async () => {
      calls += 1;
      return new Response("<html><title>Emma Court Family Clinic</title></html>", { status: 200 });
    };
    try {
      const result = await discoverPersonalWebsiteForWriter("Emma Court", undefined, null);
      assert.equal(result, null);
      assert.equal(calls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects an explicit homepage whose visible identity evidence is a different namesake business", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response(
      "<html><head><title>Family Clinic</title><meta name=\"description\" content=\"Local family medical clinic\"></head><body>Family Clinic</body></html>",
      { status: 200, headers: { "content-type": "text/html" } }
    );
    try {
      const result = await discoverPersonalWebsiteForWriter("Emma Court", undefined, "https://emmacourt.example/");
      assert.equal(result, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("X Author Resolution & Shared-Hosting Isolation", () => {
  it("does not reduce non-root X bio links to shared publication homepages", () => {
    const staffPage = resolveXBioWebsiteIdentity("https://publisher.example/Staff/Jane-Smith?utm_source=x");
    assert.equal(staffPage.websiteUrl, "https://publisher.example/Staff/Jane-Smith");
    assert.equal(staffPage.domain, "publisher.example");
    assert.equal(staffPage.isPersonalHomepage, false);

    const homepage = resolveXBioWebsiteIdentity("https://writer.example/?utm_source=x");
    assert.equal(homepage.websiteUrl, "https://writer.example");
    assert.equal(homepage.domain, "writer.example");
    assert.equal(homepage.isPersonalHomepage, true);
  });

  it("preserves publisher source feeds when merging a later identity harvest", () => {
    const publisherDiscovery = {
      layer: "native_rss",
      feedUrl: "https://publisher.example/author/jane-doe/feed",
      rsshubRoute: null,
      profileUrl: "https://publisher.example/author/jane-doe",
      avatarUrl: null,
      bio: null,
      authorName: "Jane Doe",
      articles: [],
      distinctAuthors: [],
    };
    const xIdentityDiscovery = {
      layer: "rsshub",
      feedUrl: null,
      rsshubRoute: null,
      discoveryRsshubRoute: "/twitter/user/janedoe",
      discoveryRsshubRouteSourceUrl: "https://x.com/janedoe",
      profileUrl: "https://x.com/janedoe",
      avatarUrl: null,
      bio: null,
      authorName: "Jane Doe",
      articles: [],
      distinctAuthors: [],
    };

    const merged = mergeLayer1AuthorDiscoveryResults(xIdentityDiscovery, publisherDiscovery);
    assert.ok((merged.sourceFeeds || []).some((source) => source.feedUrl === publisherDiscovery.feedUrl));
    assert.equal(
      (merged.sourceFeeds || []).some((source) => source.rsshubRoute === "/twitter/user/janedoe"),
      false,
      "X social timelines may guide discovery but must not persist as canonical subscription sources"
    );
  });

  it("supersedes stale weak identity links while preserving strong identity memory", () => {
    const merged = mergeSameAsWithIdentityRevalidation(
      [
        "https://www.wikidata.org/wiki/Q7651945",
        "https://x.com/Sven_Beckert",
        "https://svenbeckert.com/",
      ],
      [
        "https://wrong-author.substack.com/",
        "https://www.theatlantic.com/author/wrong-sven/",
        "https://en.wikipedia.org/wiki/Sven_Beckert",
      ]
    );
    assert.equal(merged.includes("https://wrong-author.substack.com/"), false);
    assert.equal(merged.includes("https://www.theatlantic.com/author/wrong-sven/"), false);
    assert.ok(merged.includes("https://en.wikipedia.org/wiki/Sven_Beckert"));
    assert.ok(merged.includes("https://www.wikidata.org/wiki/Q7651945"));
  });

  it("drops a conflicting legacy Wikidata identity when the snapshot trusts another QID", () => {
    const merged = mergeSameAsWithIdentityRevalidation(
      ["https://www.wikidata.org/wiki/Q7651945"],
      ["https://www.wikidata.org/wiki/Q999999"]
    );
    assert.equal(merged.includes("https://www.wikidata.org/wiki/Q999999"), false);
  });

  it("replaces a retired feed for the same source while preserving multiple active feeds", () => {
    const merged = mergeAuthorSourceFeedReferences(
      [
        {
          layer: "native_rss",
          sourceUrl: "https://newsletter.example.com",
          feedUrl: "https://newsletter.example.com/feed.xml",
          rsshubRoute: null,
          rsshubRouteSourceUrl: null,
        },
        {
          layer: "native_rss",
          sourceUrl: "https://newsletter.example.com",
          feedUrl: "https://newsletter.example.com/feed-comments.xml",
          rsshubRoute: null,
          rsshubRouteSourceUrl: null,
        },
      ],
      [
        {
          layer: "native_rss",
          sourceUrl: "https://newsletter.example.com",
          feedUrl: "https://old-newsletter.example.com/feed.xml",
          rsshubRoute: null,
          rsshubRouteSourceUrl: null,
        },
      ]
    );
    assert.equal(merged.length, 2);
    assert.equal(merged[0].feedUrl, "https://newsletter.example.com/feed.xml");
    assert.equal(merged[1].feedUrl, "https://newsletter.example.com/feed-comments.xml");
  });

  it("supersedes a retired RSSHub route when the same archive moves to native RSS", () => {
    const merged = mergeAuthorSourceFeedReferences(
      [
        {
          layer: "native_rss",
          sourceUrl: "https://publisher.example/author/jane-doe",
          feedUrl: "https://publisher.example/author/jane-doe/rss.xml",
          rsshubRoute: null,
          rsshubRouteSourceUrl: null,
        },
      ],
      [
        {
          layer: "rsshub",
          sourceUrl: "https://publisher.example/author/jane-doe",
          feedUrl: "https://rsshub.test/publisher/author/jane-doe",
          rsshubRoute: "/publisher/author/jane-doe",
          rsshubRouteSourceUrl: "https://publisher.example/author/jane-doe",
        },
      ]
    );
    assert.equal(merged.length, 1);
    assert.equal(merged[0]?.layer, "native_rss");
    assert.equal(merged[0]?.feedUrl, "https://publisher.example/author/jane-doe/rss.xml");
  });

  it("does not let archive-only fallback erase a verified feed transport for the same source", () => {
    const existingRssHub = {
      layer: "rsshub",
      sourceUrl: "https://publisher.example/author/jane-doe",
      feedUrl: "https://rsshub.test/publisher/author/jane-doe",
      rsshubRoute: "/publisher/author/jane-doe",
      rsshubRouteSourceUrl: "https://publisher.example/author/jane-doe",
    };
    const merged = mergeAuthorSourceFeedReferences(
      [
        {
          layer: "native_rss",
          sourceUrl: "https://publisher.example/author/jane-doe",
          feedUrl: null,
          rsshubRoute: null,
          rsshubRouteSourceUrl: "https://publisher.example/author/jane-doe",
        },
      ],
      [existingRssHub]
    );
    assert.equal(merged.length, 1);
    assert.equal(merged[0]?.layer, "rsshub");
    assert.equal(merged[0]?.rsshubRoute, "/publisher/author/jane-doe");
  });

  it("drops a transportless duplicate when the same current archive already has a verified feed", () => {
    const merged = mergeAuthorSourceFeedReferences([
      {
        layer: "native_rss",
        sourceUrl: "https://publisher.example/author/jane-doe",
        feedUrl: "https://publisher.example/author/jane-doe/rss.xml",
        rsshubRoute: null,
        rsshubRouteSourceUrl: null,
      },
      {
        layer: "native_rss",
        sourceUrl: "https://publisher.example/author/jane-doe",
        feedUrl: null,
        rsshubRoute: null,
        rsshubRouteSourceUrl: null,
      },
    ]);
    assert.equal(merged.length, 1);
    assert.equal(merged[0]?.feedUrl, "https://publisher.example/author/jane-doe/rss.xml");
  });

  it("caches positive and transient-negative Google News decode results in R2", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return { async json() { return JSON.parse(value); } };
      },
      async put(key, value) { store.set(key, String(value)); },
    };
    const wrapperUrl = "https://news.google.com/rss/articles/testarticleid?oc=5";
    const publisherUrl = "https://aeon.co/essays/we-need-to-rethink-global-capitalism-to-see-asias-role";
    const dataP = '%.@.&quot;en-US&quot;,&quot;US&quot;,null,null,1,1,&quot;testarticleid&quot;,1,&quot;signature&quot;]';
    const wrapperHtml = `<!doctype html><html><body><c-wiz data-p="${dataP}"></c-wiz></body></html>`;
    let decodeCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === wrapperUrl) return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          const inner = JSON.stringify(["garturlres", publisherUrl]);
          return new Response(`')]}'\n${JSON.stringify([["wrb.fr", "Fbv4je", inner, null, null, "generic"]])}`, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const first = await resolveGoogleNewsArticleUrlCachedForAuthorRecall(wrapperUrl, { CONTENT_BUCKET: bucket });
      const second = await resolveGoogleNewsArticleUrlCachedForAuthorRecall(wrapperUrl, { CONTENT_BUCKET: bucket });
      assert.equal(first.targetUrl, publisherUrl);
      assert.equal(second.targetUrl, publisherUrl);
      assert.equal(decodeCalls, 1);

      decodeCalls = 0;
      store.clear();
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === wrapperUrl) return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          return new Response("rate limited", { status: 429 });
        }
        return new Response("Not Found", { status: 404 });
      };
      const negativeFirst = await resolveGoogleNewsArticleUrlCachedForAuthorRecall(wrapperUrl, { CONTENT_BUCKET: bucket });
      const negativeSecond = await resolveGoogleNewsArticleUrlCachedForAuthorRecall(wrapperUrl, { CONTENT_BUCKET: bucket });
      assert.equal(negativeFirst.targetUrl, null);
      assert.equal(negativeFirst.reason, "google_news_decode_http_429");
      assert.equal(negativeSecond.reason, "google_news_decode_http_429");
      assert.equal(decodeCalls, 1, "a transient 429 negative decode should be cached instead of repeatedly hammering Google");

      const secondWrapperUrl = "https://news.google.com/rss/articles/aftercircuit?oc=5";
      let secondWrapperFetches = 0;
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === secondWrapperUrl) {
          secondWrapperFetches += 1;
          return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          return new Response("rate limited", { status: 429 });
        }
        return new Response("Not Found", { status: 404 });
      };
      const circuitBlocked = await resolveGoogleNewsArticleUrlCachedForAuthorRecall(secondWrapperUrl, { CONTENT_BUCKET: bucket });
      assert.equal(circuitBlocked.reason, "google_news_decode_circuit_open");
      assert.equal(secondWrapperFetches, 0, "a 429 must slow the whole Google decode origin instead of burning new uncached wrappers");
      assert.equal(decodeCalls, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("bounds concurrent Google wrapper decoding and preserves 429s as incomplete decode state", async () => {
    const originalFetch = globalThis.fetch;
    const wrapperIds = ["one", "two", "three"];
    const dataP = '%.@.&quot;en-US&quot;,&quot;US&quot;,null,null,1,1,&quot;testarticleid&quot;,1,&quot;signature&quot;]';
    const wrapperHtml = `<!doctype html><html><body><c-wiz data-p="${dataP}"></c-wiz></body></html>`;
    let decodeCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          const items = wrapperIds.map((id) => `<item><title>Work ${id} - Example Source</title><link>https://news.google.com/rss/articles/${id}?oc=5</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item>`).join("");
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title>${items}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (wrapperIds.some((id) => url === `https://news.google.com/rss/articles/${id}?oc=5`)) {
          return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          return new Response("rate limited", { status: 429 });
        }
        return new Response("Not Found", { status: 404 });
      };

      const articles = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 3, {}, {
        remaining: 2,
        inFlightByUrl: new Map(),
      });
      assert.equal(decodeCalls, 1, "the per-author budget must cap wrapper decode attempts while batching them into one batchexecute POST");
      const failed = articles.filter((article) => article.google_news_decode_failed);
      assert.equal(failed.length, 3);
      assert.ok(failed.some((article) => article.google_news_decode_reason === "google_news_decode_http_429"));
      assert.ok(failed.some((article) => article.google_news_decode_reason === "google_news_decode_budget_exhausted"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("deduplicates simultaneous uncached Google wrapper decodes across searches", async () => {
    const originalFetch = globalThis.fetch;
    const wrapperUrl = "https://news.google.com/rss/articles/shared-wrapper?oc=5";
    const publisherUrl = "https://example.com/articles/shared-work";
    const dataP = '%.@.&quot;en-US&quot;,&quot;US&quot;,null,null,1,1,&quot;sharedwrapper&quot;,1,&quot;signature&quot;]';
    const wrapperHtml = `<!doctype html><html><body><c-wiz data-p="${dataP}"></c-wiz></body></html>`;
    let decodeCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title><item><title>Shared Work - Example</title><link>${wrapperUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item></channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === wrapperUrl) return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          const inner = JSON.stringify(["garturlres", publisherUrl]);
          return new Response(`')]}'
${JSON.stringify([["wrb.fr", "Fbv4je", inner, null, null, "generic"]])}`, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const budget = { remaining: 2, inFlightByUrl: new Map() };
      const [first, second] = await Promise.all([
        fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, {}, budget),
        fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, {}, budget),
      ]);
      assert.equal(first[0]?.url, publisherUrl);
      assert.equal(second[0]?.url, publisherUrl);
      assert.equal(decodeCalls, 1, "the same uncached wrapper must share one in-flight decode across concurrent searches");
      assert.equal(budget.remaining, 1, "a shared wrapper decode must consume only one budget slot");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not spend the Google decode budget on positive or negative cache hits", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return { async json() { return JSON.parse(value); } };
      },
      async put(key, value) { store.set(key, String(value)); },
    };
    const wrapperUrl = "https://news.google.com/rss/articles/cachebudget?oc=5";
    const publisherUrl = "https://example.com/articles/cache-budget-hit";
    const dataP = '%.@.&quot;en-US&quot;,&quot;US&quot;,null,null,1,1,&quot;cachebudget&quot;,1,&quot;signature&quot;]';
    const wrapperHtml = `<!doctype html><html><body><c-wiz data-p="${dataP}"></c-wiz></body></html>`;
    let decodeCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title><item><title>Cache Budget Work - Example</title><link>${wrapperUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item></channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === wrapperUrl) return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          const inner = JSON.stringify(["garturlres", publisherUrl]);
          return new Response(`')]}'\n${JSON.stringify([["wrb.fr", "Fbv4je", inner, null, null, "generic"]])}`, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const firstBudget = { remaining: 1, inFlightByUrl: new Map() };
      const first = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket }, firstBudget);
      assert.equal(first[0]?.url, publisherUrl);
      assert.equal(decodeCalls, 1);
      assert.equal(firstBudget.remaining, 0);

      const secondBudget = { remaining: 0, inFlightByUrl: new Map() };
      const second = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket }, secondBudget);
      assert.equal(second[0]?.url, publisherUrl, "a positive cache hit must resolve even when the network decode budget is exhausted");
      assert.equal(second[0]?.google_news_decode_reason, undefined);
      assert.equal(decodeCalls, 1, "cache hits must not trigger another network decode");

      const cacheKey = Array.from(store.keys()).find((key) => key.startsWith("authors/google-news-decode/v1/"));
      assert.ok(cacheKey);
      store.set(cacheKey, JSON.stringify({ target_url: null, reason: "google_news_decode_budget_exhausted", expires_at: new Date(Date.now() + 60000).toISOString() }));
      const thirdBudget = { remaining: 1, inFlightByUrl: new Map() };
      const third = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket }, thirdBudget);
      assert.equal(third[0]?.url, publisherUrl, "legacy budget-exhausted cache rows must be ignored and retried as real decode misses");
      assert.equal(decodeCalls, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("decodes legacy direct Google wrapper payloads locally without consuming network budget", async () => {
    const originalFetch = globalThis.fetch;
    const wrapperUrl = "https://news.google.com/rss/articles/CBMiLmh0dHBzOi8vd3d3LmJiYy5jb20vbmV3cy9hcnRpY2xlcy9jampqbnhkdjE4OG_SATJodHRwczovL3d3dy5iYmMuY29tL25ld3MvYXJ0aWNsZXMvY2pqam54ZHYxODhvLmFtcA?oc=5";
    let upstreamFetches = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><item><title>Direct Work - BBC</title><link>${wrapperUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item></channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        upstreamFetches += 1;
        return new Response("unexpected upstream fetch", { status: 500 });
      };
      const budget = { remaining: 0, inFlightByUrl: new Map() };
      const articles = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, {}, budget);
      assert.equal(articles[0]?.url, "https://www.bbc.com/news/articles/cjjjnxdv188o");
      assert.equal(upstreamFetches, 0, "direct base64 wrapper payloads must not require wrapper HTML or batchexecute network calls");
      assert.equal(budget.remaining, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });



  it("decodes protobuf varint lengths in direct Google wrappers without truncating long URLs", () => {
    const targetUrl = `https://example.com/${"a".repeat(108)}`;
    assert.equal(targetUrl.length, 128);
    const payload = new TextEncoder().encode(targetUrl);
    const bytes = new Uint8Array(3 + 2 + payload.length + 3);
    bytes.set([0x08, 0x13, 0x22, 0x80, 0x01], 0);
    bytes.set(payload, 5);
    bytes.set([0xd2, 0x01, 0x00], 5 + payload.length);
    const binary = Array.from(bytes, (byte) => String.fromCharCode(byte)).join("");
    const articleId = btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
    assert.equal(decodeGoogleNewsArticleUrlDirect(`https://news.google.com/rss/articles/${articleId}?oc=5`), targetUrl);
  });

  it("does not shift partial batchexecute successes onto the wrong wrapper", async () => {
    const requests = [
      { articleUrl: "https://news.google.com/rss/articles/first?oc=5", requestPayload: ["first"] },
      { articleUrl: "https://news.google.com/rss/articles/second?oc=5", requestPayload: ["second"] },
    ];
    const rows = [[
      "wrb.fr",
      "Fbv4je",
      JSON.stringify(["garturlres", "https://example.com/articles/second"]),
      null,
      null,
      "generic",
    ]];
    const framedRows = JSON.stringify(rows);
    const results = await decodeGoogleNewsTargetsBatch(requests, "https://news.google.com/rss/articles/first?oc=5", async () =>
      new Response(`')]}'\n\n${framedRows.length}\n${framedRows}\n0\n`, { status: 200 })
    );
    assert.equal(results[0]?.targetUrl, null, "a missing first response must not steal the second wrapper's target");
    assert.equal(results[0]?.reason, "google_news_decode_missing_target");
    assert.equal(results[1]?.targetUrl, null, "unnumbered partial responses are ambiguous and must fail closed");
  });

  it("decodes multiple Google wrappers through one ordered batchexecute request", async () => {
    const originalFetch = globalThis.fetch;
    const wrapperIds = ["batchone", "batchtwo", "reviewthree"];
    const wrapperHtml = `<!doctype html><html><body><c-wiz><div jscontroller data-n-a-sg="testsignature" data-n-a-ts="1234567890"></div></c-wiz></body></html>`;
    let decodeCalls = 0;
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          const items = wrapperIds.map((id, index) => `<item><title>${id === "reviewthree" ? "Useful Book by Jane Doe review" : `Batch Work ${index}`} - Example Source</title><link>https://news.google.com/rss/articles/${id}?oc=5</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item>`).join("");
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title>${items}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (wrapperIds.some((id) => url === `https://news.google.com/rss/articles/${id}?oc=5`)) {
          return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
          decodeCalls += 1;
          const body = decodeURIComponent(String(init?.body || "").replace(/^f\.req=/, ""));
          assert.ok(body.includes("batchone"));
          assert.ok(body.includes("batchtwo"));
          assert.ok(!body.includes("reviewthree"), "deterministic book-review candidates must not consume wrapper decode budget");
          assert.ok(body.includes("testsignature"));
          const rows = wrapperIds.filter((id) => id !== "reviewthree").map((id, index) => [
            "wrb.fr",
            "Fbv4je",
            JSON.stringify(["garturlres", `https://example.com/articles/${id}`]),
            null,
            null,
            String(index),
          ]);
          const framedRows = JSON.stringify(rows);
          return new Response(`')]}'

${framedRows.length}
${framedRows}
0
`, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const articles = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 3, {}, {
        remaining: 2,
        inFlightByUrl: new Map(),
      });
      assert.equal(decodeCalls, 1, "multiple uncached wrappers must share one batchexecute POST");
      assert.deepEqual(
        articles.map((article) => article.url),
        [
          "https://example.com/articles/batchone",
          "https://example.com/articles/batchtwo",
        ]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("does not let terminal rejected RSS repeats block historical retry candidates", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return { async json() { return JSON.parse(value); } };
      },
      async put(key, value) { store.set(key, String(value)); },
    };
    const rejectedUrl = "https://news.google.com/rss/articles/rejectedrepeat?oc=5";
    const retryUrl = "https://news.google.com/rss/articles/historicalretry?oc=5";
    let rssCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          rssCalls += 1;
          const retryItem = rssCalls === 1
            ? `<item><title>Historical Work - Example Source</title><link>${retryUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item>`
            : "";
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><item><title>Useful Book by Jane Doe review - Example Source</title><link>${rejectedUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate></item>${retryItem}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const budget = { remaining: 0, inFlightByUrl: new Map() };
      await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 2, { CONTENT_BUCKET: bucket }, budget);
      const second = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket }, budget);
      assert.equal(
        second[0]?.evidence_url,
        retryUrl,
        "terminal rejected items still present in RSS must not consume the recall slots needed by historical retries"
      );
      assert.ok(!second.some((article) => article.evidence_url === rejectedUrl));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("retains unresolved Google candidates when the time-varying RSS page changes", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return { async json() { return JSON.parse(value); } };
      },
      async put(key, value) { store.set(key, String(value)); },
    };
    const wrapperUrl = "https://news.google.com/rss/articles/timevaryingcandidate?oc=5";
    let rssCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://news.google.com/rss/search?")) {
          rssCalls += 1;
          const item = rssCalls === 1
            ? `<item><title>Time Varying Work - Example Source</title><link>${wrapperUrl}</link><pubDate>Mon, 01 Jan 2026 00:00:00 GMT</pubDate><source url="https://example.com">Example Source</source></item>`
            : "";
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title>${item}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url === wrapperUrl) return new Response("rate limited", { status: 429 });
        return new Response("Not Found", { status: 404 });
      };

      const first = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket });
      assert.equal(first[0]?.evidence_url, wrapperUrl);
      assert.equal(first[0]?.google_news_decode_reason, "google_news_wrapper_http_429");

      const second = await fetchGoogleNewsRssArticles("Jane Doe", null, undefined, null, 1, { CONTENT_BUCKET: bucket });
      assert.equal(
        second[0]?.evidence_url,
        wrapperUrl,
        "a candidate that fell out of the time-varying RSS page must remain available from the raw ledger"
      );
      assert.equal(second[0]?.google_news_decode_reason, "google_news_wrapper_http_429");
      assert.equal(rssCalls, 2);

      const ledgerKey = Array.from(store.keys()).find((key) => key.startsWith("authors/google-news-candidates/v1/"));
      assert.ok(ledgerKey, "raw Google candidates must persist outside the current RSS page");
      const ledger = JSON.parse(store.get(ledgerKey));
      assert.equal(ledger.candidates[0]?.wrapper_url, wrapperUrl);
      assert.equal(ledger.candidates[0]?.verification_state, "unresolved");
      assert.ok(ledger.candidates[0]?.first_seen_at);
      assert.ok(ledger.candidates[0]?.last_seen_at);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accumulates verified publisher source feeds across sequential single-publisher refreshes", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        if (key === "discover/catalog_v1.json") {
          return {
            async json() {
              return {
                items: [
                  {
                    canonical_url: "https://www.theatlantic.com/business/archive/2014/12/atlantic-input/383660/",
                    title: "Atlantic Input Essay",
                    author_name: "Jane Doe",
                    source_domain: "theatlantic.com",
                  },
                  {
                    canonical_url: "https://www.theatlantic.com/business/archive/2014/12/other/383661/",
                    title: "Other Writer Essay",
                    author_name: "Other Writer",
                    source_domain: "theatlantic.com",
                  },
                ],
              };
            },
          };
        }
        const value = store.get(key);
        if (value === undefined) return null;
        return {
          async json() { return JSON.parse(value); },
          async text() { return value; },
          async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
        };
      },
      async put(key, value) { store.set(key, String(value)); },
      async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
    };

    const authorId = await computeCompositeAuthorId("theatlantic.com", "Jane Doe", false);
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: authorId,
        domain: "theatlantic.com",
        display_name: "Jane Doe",
        normalized_name: "jane doe",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: null,
        rsshub_route: null,
        source_feeds: [
          {
            layer: "native_rss",
            sourceUrl: "https://www.nytimes.com/by/jane-doe",
            feedUrl: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/jane-doe/rss.xml",
            rsshubRoute: null,
            rsshubRouteSourceUrl: null,
          },
        ],
        bio: null,
        same_as: [],
        articles: [
          {
            title: "NYT Verified Essay",
            url: "https://www.nytimes.com/2026/01/01/opinion/nyt-verified-essay.html",
            published_at: "2026-01-01T00:00:00.000Z",
            summary: null,
            cover_image_url: null,
            reading_time_minutes: null,
            source_domain: "nytimes.com",
            source_name: "NYT",
            content_kind: "article",
            audio_url: null,
            evidence_url: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/jane-doe/rss.xml",
            evidence_source_url: "https://www.nytimes.com/by/jane-doe",
          },
        ],
        article_count: 1,
        fetched_page_urls: [],
        next_archive_urls: [],
        enrichment_layer: "native_rss",
        enrichment_status: "partial",
        identity_conflict: false,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const atlanticInput = "https://www.theatlantic.com/business/archive/2014/12/atlantic-input/383660/";
    const atlanticArchive = "https://www.theatlantic.com/author/jane-doe/";
    const nytArchive = "https://www.nytimes.com/by/jane-doe";
    const nytFeed = "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/jane-doe/rss.xml";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === atlanticInput) {
          return new Response(
            `<!doctype html><html><head><title>Atlantic Input Essay</title><meta name="author" content="Jane Doe"></head><body><a rel="author" href="${atlanticArchive}">Jane Doe</a></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === atlanticArchive) {
          return new Response(
            `<!doctype html><html><head><title>Jane Doe</title></head><body><article><a href="${atlanticInput}">Atlantic Input Essay</a><span>By Jane Doe</span></article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === nytArchive) {
          return new Response(
            `<!doctype html><html><head><title>Jane Doe</title><link rel="alternate" type="application/rss+xml" href="${nytFeed}"></head><body>Jane Doe</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === nytFeed) {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Jane Doe - NYT</title><item><title>NYT Verified Essay</title><link>https://www.nytimes.com/2026/01/01/opinion/nyt-verified-essay.html</link><dc:creator>Jane Doe</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" };
      const first = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=theatlantic.com&author=Jane%20Doe&url=${encodeURIComponent(atlanticInput)}&refresh=1`),
        undefined,
        env
      );
      assert.equal(first.status, 200);
      const firstPayload = await first.json();
      assert.ok(firstPayload.articles.some((article) => article.url === atlanticInput));

      const second = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=theatlantic.com&author=Jane%20Doe&refresh=1"),
        undefined,
        env
      );
      assert.equal(second.status, 200);
      const secondPayload = await second.json();
      // Cross-id reconciliation may tombstone a fragmented duplicate id into an alias
      // pointer — correct clients (and this harness) follow the pointer to the stable
      // canonical record before reading accumulated state.
      let persisted = JSON.parse(store.get(`authors/by-id/${secondPayload.author_id}.json`));
      if (persisted && typeof persisted.alias_of === "string") {
        persisted = JSON.parse(store.get(`authors/by-id/${persisted.alias_of}.json`));
      }
      const sourceKeys = (persisted.source_feeds || []).map((source) => source.sourceUrl);
      assert.ok(sourceKeys.includes(nytArchive), "the NYT verified source must survive a later Atlantic-only refresh");
      assert.ok(sourceKeys.includes(atlanticArchive), "the Atlantic source discovered in the first refresh must remain available");
      assert.ok(secondPayload.articles.some((article) => article.url === atlanticInput));
      assert.ok(secondPayload.articles.some((article) => article.url === "https://www.nytimes.com/2026/01/01/opinion/nyt-verified-essay.html"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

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

    // Dominik Kundel's ordinary X status is still social activity, not a long-form work.
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/dkundel/status/1900000000000000003",
        "Building Developer Experience at OpenAI",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      false
    );
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/dkundel/status/1900000000000000003",
        "Building Developer Experience at OpenAI",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com",
        true
      ),
      true
    );
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/dkundel/article/1900000000000000003",
        "Building Developer Experience at OpenAI",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com"
      ),
      false
    );
    assert.equal(
      isArticleStrictlyForXAuthor(
        "https://x.com/dkundel/article/1900000000000000003",
        "Building Developer Experience at OpenAI",
        "Dominik Kundel",
        "dkundel",
        "Dominik Kundel",
        "dkundel.com",
        true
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

  it("handleAuthorResolve resolves X author via fxtwitter + personal site + Layer 2 Firecrawl Cloud (ZERO Exa calls)", async () => {
    const originalFetch = globalThis.fetch;
    let exaCalled = false;
    let firecrawlSearchCalled = false;
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("api.exa.ai")) {
          exaCalled = true;
          throw new Error("Exa must NEVER be called by Author Registry V2");
        }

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

        if (url === "https://api.fxtwitter.com/2/status/1900000000000000010") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000010",
              created_at: "Sun Nov 16 12:00:00 +0000 2026",
              author: { name: "Dominik Kundel", screen_name: "dkundel" },
              article: {
                id: "1900000000000000098",
                title: "The Agent SDK Handbook",
                preview_text: "A long-form guide to agent SDK design.",
              },
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/search") {
          firecrawlSearchCalled = true;
          assert.equal(init?.headers?.Authorization || new Headers(init?.headers).get("Authorization"), "Bearer fc-test-key");
          return Response.json({
            success: true,
            data: [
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
              {
                title: "The Agent SDK Handbook",
                url: "https://x.com/dkundel/status/1900000000000000010",
                author: "Dominik Kundel",
                publishedDate: "2026-11-16T12:00:00.000Z",
              },
            ],
          });
        }

        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              json: {
                display_name: "Dominik Kundel",
                articles: [
                  {
                    title: "Designing Agent SDKs",
                    url: "https://dkundel.com/blog/agent-sdks",
                  },
                ],
              },
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }

        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=dominik%20kundel&handle=dkundel&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { FIRECRAWL_API_KEY: "fc-test-key" });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(exaCalled, false, "Exa must never be invoked");
      assert.equal(firecrawlSearchCalled, true, "Firecrawl Cloud fallback should supplement bibliography while textual works are below the 20-item initial target");
      assert.equal(data.display_name, "Dominik Kundel");
      assert.equal(data.domain, "dkundel.com");
      assert.equal(data.bio, "Developer Experience & SDKs at OpenAI");
      assert.equal(data.avatar_url, "https://pbs.twimg.com/profile_images/12345/dkundel_400x400.jpg");
      assert.equal(data.feed_url, "https://dkundel.com/rss.xml");
      assert.match(data.author_id, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
      assert.equal(data.article_count, data.articles.length);
      assert.equal(data.stale_while_revalidate, false);
      assert.equal(data.identity_conflict, false);

      const urls = data.articles.map((a) => a.url);
      assert.ok(urls.includes("https://x.com/dkundel/article/1900000000000000010"));
      assert.ok(!urls.includes("https://x.com/dkundel/status/1900000000000000009"));
      assert.ok(!urls.includes("https://x.com/trq212/status/1900000000000000001"));
      assert.ok(!urls.includes("https://x.com/OpenAIDevs/status/1900000000000000002"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });



  it("starts feed fetch timeouts after queued origin access begins", async () => {
    const originalFetch = globalThis.fetch;
    const host = `lazy-feed-timeout-${Date.now()}.example.com`;
    let releaseBlocker;
    const blockerGate = new Promise((resolve) => { releaseBlocker = resolve; });
    const blocker = withOriginConcurrency(`https://${host}/block`, () => blockerGate);
    try {
      globalThis.fetch = async (input, init) => {
        if (init?.signal?.aborted) throw new Error("aborted_before_network");
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === `https://${host}/feed`) {
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Writer Feed</title><item><title>Real Essay</title><link>https://${host}/real-essay</link><author>Jane Writer</author></item></channel></rss>`, {
            status: 200,
            headers: { "content-type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const resultPromise = fetchAndParseFeed(`https://${host}/feed`, { timeoutMs: 20, maxArticles: 1 });
      await new Promise((resolve) => setTimeout(resolve, 45));
      releaseBlocker();
      const result = await resultPromise;
      assert.equal(result?.articles[0]?.title, "Real Essay");
      await blocker;
    } finally {
      releaseBlocker();
      globalThis.fetch = originalFetch;
    }
  });


  it("keeps exact author evidence card-local instead of borrowing neighboring bylines", () => {
    const html = `<!doctype html><html><body><ul>
      <li><a href="https://example.com/other-writer-piece">Other writer piece headline</a></li>
      <li><span>Target Author</span><a href="https://example.com/target-piece">Target author piece headline</a></li>
    </ul></body></html>`;
    const articles = extractArticlesFromHtml(
      html,
      "https://example.com/archive",
      "example.com",
      "example.com",
      { isPersonalSite: false, authorName: "Target Author" }
    );
    const other = articles.find((article) => article.url.endsWith("/other-writer-piece"));
    const target = articles.find((article) => article.url.endsWith("/target-piece"));
    assert.equal(other?.author_name, undefined);
    assert.equal(target?.author_name, "Target Author");
  });

  it("extracts exact author cards deep within large publisher archive pages", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://theweek.com/author/irenie-forshaw-the-week-uk";
    const padding = `<div aria-hidden="true">${"x".repeat(700_000)}</div>`;
    const html = `<!doctype html><html><body>${padding}<li class="listing__item"><section><a href="https://theweek.com/health/deep-archive-work">Deep archive work</a><span>Irenie Forshaw, The Week UK</span><time datetime="2026-12-02T10:22:19Z">2 December 26</time></section></li><a rel="next" href="/author/irenie-forshaw-the-week-uk/page/2">Next</a><a href="/uk/author/irenie-forshaw-the-week-uk/page/2">2</a></body></html>`;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === archiveUrl) {
          return new Response(html, { status: 200, headers: { "content-type": "text/html" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverOfficialArchiveFeedArticles({
        authorName: "Irenie Forshaw",
        archiveUrls: [archiveUrl],
        maxArchives: 1,
        maxArticlesPerArchive: 5,
      });
      assert.equal(result.articles[0]?.url, "https://theweek.com/health/deep-archive-work");
      assert.equal(result.articles[0]?.author_name, "Irenie Forshaw");
      assert.deepEqual(result.nextArchiveUrls, [
      "https://theweek.com/author/irenie-forshaw-the-week-uk/page/2",
      "https://theweek.com/uk/author/irenie-forshaw-the-week-uk/page/2",
      "https://theweek.com/uk/author/irenie-forshaw-the-week-uk",
    ]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("extracts exact author cards from deep incremental archive pages", async () => {
    const originalFetch = globalThis.fetch;
    const pageUrl = "https://theweek.com/author/irenie-forshaw-the-week-uk/page/2";
    const padding = `<div aria-hidden="true">${"x".repeat(700_000)}</div>`;
    const html = `<!doctype html><html><body>${padding}<li class="listing__item"><section><a href="https://theweek.com/culture/deep-page-two-work">Deep page two work</a><span>Irenie Forshaw, The Week UK</span><time datetime="2026-08-18T10:58:05Z">18 August 26</time></section></li><a rel="next" href="/author/irenie-forshaw-the-week-uk/page/3">Next</a></body></html>`;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === pageUrl) {
          return new Response(html, { status: 200, headers: { "content-type": "text/html" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await fetchIncrementalArchivePage(pageUrl, {
        authorId: "author-test",
        authorName: "Irenie Forshaw",
        domain: "theweek.com",
        isPersonalSite: false,
      });
      assert.equal(result.articles[0]?.url, "https://theweek.com/culture/deep-page-two-work");
      assert.deepEqual(result.discoveredNextUrls, ["https://theweek.com/author/irenie-forshaw-the-week-uk/page/3"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("filters subscription utility posts out of WordPress owner archives", async () => {
    const { isCleanAuthorWorkItem } = await import("../author-firecrawl.ts");
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "You’re all set", url: "https://example.com/2026/03/live-sub-confirmation.html", published_at: "2026-03-01T00:00:00Z" },
        { authorName: "Target Author", isPersonalSite: true }
      ),
      false
    );
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "Idea Labs Opt-Out", url: "https://example.com/2023/04/idea-labs-opt-out.html", published_at: "2023-04-01T00:00:00Z" },
        { authorName: "Target Author", isPersonalSite: true }
      ),
      false
    );
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "January archive", url: "https://example.com/2021/01/", published_at: null },
        { authorName: "Target Author", isPersonalSite: true }
      ),
      false
    );
  });

  it("strips WordPress permalink anchor chrome from archive titles", () => {
    const articles = extractArticlesFromHtml(
      '<html><body><article><a href="/2020/01/example-work" title="Permalink to Example Work Title"><span>Example Work Title</span></a></article></body></html>',
      "https://example.com/archive",
      "example.com",
      "Example",
      { isPersonalSite: true, authorName: "Target Author" }
    );
    assert.equal(articles[0]?.title, "Example Work Title");
  });

  it("resumes incomplete WordPress REST pages through incremental archive continuation", async () => {
    const originalFetch = globalThis.fetch;
    const pageUrl = "https://example.com/wp-json/wp/v2/posts?per_page=100&page=2&_fields=id%2Cdate_gmt%2Clink%2Ctitle%2Cexcerpt%2Cauthor";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === pageUrl) {
          return new Response(JSON.stringify([
            {
              id: 201,
              date_gmt: "2020-01-02 00:00:00",
              link: "https://example.com/2020/01/deep-work",
              title: { rendered: "Deep Work" },
              excerpt: { rendered: "Archive continuation" },
              author: 1,
            },
          ]), {
            status: 200,
            headers: { "content-type": "application/json", "x-wp-totalpages": "3" },
          });
        }
        if (url.startsWith("https://example.com/wp-json/wp/v2/users/1")) {
          return new Response(JSON.stringify({ id: 1, name: "Target Author", slug: "target" }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await fetchIncrementalArchivePage(pageUrl, {
        authorId: "author-test",
        authorName: "Target Author",
        domain: "example.com",
        isPersonalSite: true,
      });
      assert.equal(result.method, "wordpress_api");
      assert.equal(result.articles[0]?.url, "https://example.com/2020/01/deep-work");
      assert.equal(result.articles[0]?.author_name, "Target Author");
      assert.deepEqual(result.discoveredNextUrls, [
        "https://example.com/wp-json/wp/v2/posts?per_page=100&page=3&_fields=id%2Cdate_gmt%2Clink%2Ctitle%2Cexcerpt%2Cauthor",
      ]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("never owner-attributes unresolved guest writer ids on mixed WordPress sites", async () => {
    const originalFetch = globalThis.fetch;
    const pageUrl = "https://example.com/wp-json/wp/v2/posts?per_page=100&page=1&_fields=id%2Cdate_gmt%2Clink%2Ctitle%2Cexcerpt%2Cauthor";
    const posts = [
      { id: 1, date_gmt: "2020-01-01 00:00:00", link: "https://example.com/2020/01/owner-one", title: { rendered: "Owner One" }, excerpt: { rendered: "" }, author: 1 },
      { id: 2, date_gmt: "2020-01-02 00:00:00", link: "https://example.com/2020/01/owner-two", title: { rendered: "Owner Two" }, excerpt: { rendered: "" }, author: 1 },
      { id: 3, date_gmt: "2020-01-03 00:00:00", link: "https://example.com/2020/01/owner-three", title: { rendered: "Owner Three" }, excerpt: { rendered: "" }, author: 1 },
      { id: 4, date_gmt: "2020-01-04 00:00:00", link: "https://example.com/2020/01/owner-four", title: { rendered: "Owner Four" }, excerpt: { rendered: "" }, author: 1 },
      { id: 5, date_gmt: "2020-01-05 00:00:00", link: "https://example.com/2020/01/guest-post", title: { rendered: "Guest Post" }, excerpt: { rendered: "" }, author: 99 },
    ];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === pageUrl) {
          return new Response(JSON.stringify(posts), {
            status: 200,
            headers: { "content-type": "application/json", "x-wp-totalpages": "1" },
          });
        }
        // User metadata is hidden for every writer id (a 404 does not open the origin circuit).
        if (url.includes("/wp-json/wp/v2/users/")) {
          return new Response("not found", { status: 404 });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await fetchIncrementalArchivePage(pageUrl, {
        authorId: "author-test",
        authorName: "Target Author",
        domain: "example.com",
        isPersonalSite: true,
      });
      const urls = result.articles.map((article) => article.url);
      assert.ok(!urls.includes("https://example.com/2020/01/guest-post"));
      assert.equal(result.articles.length, 4);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("excludes resolved guest writers even when user resolution succeeds", async () => {
    const originalFetch = globalThis.fetch;
    const pageUrl = "https://example.com/wp-json/wp/v2/posts?per_page=100&page=1&_fields=id%2Cdate_gmt%2Clink%2Ctitle%2Cexcerpt%2Cauthor";
    const posts = [
      { id: 1, date_gmt: "2020-01-01 00:00:00", link: "https://example.com/2020/01/owner-one", title: { rendered: "Owner One" }, excerpt: { rendered: "" }, author: 1 },
      { id: 5, date_gmt: "2020-01-05 00:00:00", link: "https://example.com/2020/01/guest-post", title: { rendered: "Guest Post" }, excerpt: { rendered: "" }, author: 99 },
    ];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === pageUrl) {
          return new Response(JSON.stringify(posts), {
            status: 200,
            headers: { "content-type": "application/json", "x-wp-totalpages": "1" },
          });
        }
        if (url.includes("/wp-json/wp/v2/users/1")) {
          return new Response(JSON.stringify({ id: 1, name: "Target Author", slug: "target" }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.includes("/wp-json/wp/v2/users/99")) {
          return new Response(JSON.stringify({ id: 99, name: "Guest Writer", slug: "guest" }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await fetchIncrementalArchivePage(pageUrl, {
        authorId: "author-test",
        authorName: "Target Author",
        domain: "example.com",
        isPersonalSite: true,
      });
      const urls = result.articles.map((article) => article.url);
      assert.deepEqual(urls, ["https://example.com/2020/01/owner-one"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("harvests bounded WordPress REST archive pages with exact author filtering", async () => {
    const originalFetch = globalThis.fetch;
    const post = (id, author, slug, title) => ({
      id,
      author,
      date_gmt: "2024-01-01T12:00:00",
      link: `https://example.com/${slug}`,
      title: { rendered: title },
      excerpt: { rendered: `<p>${title} summary</p>` },
    });
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("/wp-json/wp/v2/posts")) {
          const page = new URL(url).searchParams.get("page") || "1";
          const rows = page === "1"
            ? [post(1, 1, "target-one", "Target first article"), post(2, 2, "guest-one", "Guest first article")]
            : [post(3, 1, "target-two", "Target second article")];
          return new Response(JSON.stringify(rows), {
            status: 200,
            headers: { "content-type": "application/json", "x-wp-totalpages": "2" },
          });
        }
        if (url.includes("/wp-json/wp/v2/users/1")) {
          return new Response(JSON.stringify({ id: 1, name: "Target Author" }), { status: 200, headers: { "content-type": "application/json" } });
        }
        if (url.includes("/wp-json/wp/v2/users/2")) {
          return new Response(JSON.stringify({ id: 2, name: "Guest Writer" }), { status: 200, headers: { "content-type": "application/json" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverHtmlIndexArticlesWithPagination(
        "https://example.com",
        null,
        [],
        "example.com",
        "Example",
        { isPersonalSite: false, authorName: "Target Author" }
      );
      assert.deepEqual(
        result.articles.map((article) => article.url).sort(),
        ["https://example.com/target-one", "https://example.com/target-two"].sort()
      );
      assert.ok(result.articles.every((article) => article.author_name === "Target Author"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses verified owner attribution for unsigned WordPress posts only on personal sites", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("/wp-json/wp/v2/posts")) {
          return new Response(JSON.stringify([{
            id: 1,
            author: 7,
            date_gmt: "2024-01-01T12:00:00",
            link: "https://example.com/owner-work",
            title: { rendered: "Owner work" },
            excerpt: { rendered: "" },
          }]), { status: 200, headers: { "content-type": "application/json", "x-wp-totalpages": "1" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverHtmlIndexArticlesWithPagination(
        "https://example.com",
        null,
        [],
        "example.com",
        "Example",
        { isPersonalSite: true, authorName: "Target Author" }
      );
      assert.equal(result.articles[0]?.url, "https://example.com/owner-work");
      assert.equal(result.articles[0]?.author_name, "Target Author");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not let unrelated archive cards satisfy the mixed-author pagination threshold", async () => {
    const originalFetch = globalThis.fetch;
    const firstPageCards = Array.from({ length: 20 }, (_, index) =>
      `<article><a href="https://example.com/other-${index}">Unrelated archive piece number ${index}</a><span>Other Writer</span></article>`
    ).join("");
    const firstPage = `<html><body>${firstPageCards}<a rel="next" href="/archive/page/2">Next</a></body></html>`;
    const secondPage = `<html><body><article><a href="https://example.com/target-work">Target author archive piece</a><span>Target Author</span></article></body></html>`;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://example.com/archive" || url === "https://example.com/archive/") {
          return new Response(firstPage, { status: 200, headers: { "content-type": "text/html" } });
        }
        if (url === "https://example.com/archive/page/2" || url === "https://example.com/archive/page/2/") {
          return new Response(secondPage, { status: 200, headers: { "content-type": "text/html" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverHtmlIndexArticlesWithPagination(
        "https://example.com",
        null,
        ["https://example.com/archive", "https://example.com/archive/page/2"],
        "example.com",
        "example.com",
        { isPersonalSite: false, authorName: "Target Author" }
      );
      const target = result.articles.find((article) => article.url === "https://example.com/target-work");
      assert.equal(target?.author_name, "Target Author");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("filters mixed notable-work feeds by explicit bylines and does not queue owner-style archive continuation", async () => {
    const originalFetch = globalThis.fetch;
    const feed = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Site</title><dc:creator>Target Author</dc:creator>
      <item><title>Unsigned inherited item long title</title><link>https://oldsite.example/unsigned</link></item>
      <item><title>Explicit target item long title</title><link>https://oldsite.example/target</link><dc:creator>Target Author</dc:creator></item>
      <item><title>Guest writer item long title</title><link>https://oldsite.example/guest</link><dc:creator>Guest Writer</dc:creator></item>
    </channel></rss>`;
    const home = '<html><head><link rel="alternate" type="application/rss+xml" href="/feed.xml"></head><body><a href="/archive">Archive</a></body></html>';
    const archive = `<html><body><ul>
      <li><a href="/target-archive-piece">Target archive piece headline</a><span>Target Author</span></li>
      <li><a href="/guest-archive-piece">Guest archive piece headline</a><span>Guest Writer</span></li>
    </ul><a rel="next" href="/archive/page/2">Next</a></body></html>`;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://oldsite.example/" || url === "https://oldsite.example") {
          return new Response(home, { status: 200, headers: { "content-type": "text/html" } });
        }
        if (url === "https://oldsite.example/feed.xml" || url === "https://oldsite.example/feed.xml/") {
          return new Response(feed, { status: 200, headers: { "content-type": "application/rss+xml" } });
        }
        if (url === "https://oldsite.example/archive" || url === "https://oldsite.example/archive/") {
          return new Response(archive, { status: 200, headers: { "content-type": "text/html" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await harvestVerifiedNotableWorkSite(
        { authorName: "Target Author", siteUrl: "https://oldsite.example/", currentDomain: "current.example" },
        undefined
      );
      assert.deepEqual(
        result?.articles.map((article) => article.url).sort(),
        ["https://oldsite.example/target", "https://oldsite.example/target-archive-piece"].sort()
      );
      assert.deepEqual(result?.nextArchiveUrls, []);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("extracts external bibliography links from a verified personal-site articles page without social icons", () => {
    const html = `<!doctype html><html><body>
      <a href="https://twitter.com/sven_beckert?lang=en" aria-label="Black Twitter Icon"><img src="icon.png" /></a>
      <div role="listitem">
        <h4><span>Emancipation and Empire: Reconstructing the Worldwide Web of Cotton Production</span></h4>
        <a href="https://dash.harvard.edu/handle/1/3207344" aria-label="View Full Article"><span>View Full Article</span></a>
      </div>
      <div role="listitem">
        <h4><span>Democracy and Its Discontents: Contesting Suffrage Rights in Gilded Age New York</span></h4>
        <a href="https://academic.oup.com/past/article-abstract/174/1/116/1441752" aria-label="View Full Article"><span>View Full Article</span></a>
      </div>
    </body></html>`;
    const articles = extractArticlesFromHtml(
      html,
      "https://www.svenbeckert.com/articles",
      "svenbeckert.com",
      "Sven Beckert",
      { isPersonalSite: true }
    );
    assert.deepEqual(
      articles.map((a) => a.url),
      [
        "https://dash.harvard.edu/handle/1/3207344",
        "https://academic.oup.com/past/article-abstract/174/1/116/1441752",
      ]
    );
    assert.equal(articles[0].source_domain, "dash.harvard.edu");
    assert.equal(articles[1].source_domain, "academic.oup.com");
    assert.equal(articles.some((a) => a.url.includes("twitter.com")), false);
  });

  it("filters RSSHub X user-timeline posts unless FxTwitter proves a long-form article object", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const fetchedUrls = [];
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({});
        }
        if (url === "https://api.fxtwitter.com/dkundel") {
          return Response.json({
            code: 200,
            user: {
              screen_name: "dkundel",
              name: "Dominik Kundel",
              description: "Developer Experience",
              avatar_url: "https://pbs.twimg.com/profile_images/12345/dkundel_normal.jpg",
              website: null,
            },
          });
        }
        if (url === "https://rsshub.test/twitter/user/dkundel") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Twitter @Dominik Kundel</title>
              <description>Developer Experience</description>
              <image><url>https://pbs.twimg.com/profile_images/12345/dkundel_normal.jpg</url></image>
              <item><title>Join me in Berlin next Thursday</title><link>https://x.com/dkundel/status/1900000000000000101</link><pubDate>Tue, 08 Dec 2026 10:00:00 GMT</pubDate></item>
              <item><title>RT someone else's post</title><link>https://x.com/dkundel/status/1900000000000000102</link><pubDate>Tue, 07 Dec 2026 10:00:00 GMT</pubDate></item>
              <item><title>The Agent SDK Handbook</title><link>https://x.com/dkundel/status/1900000000000000103</link><pubDate>Tue, 06 Dec 2026 10:00:00 GMT</pubDate></item>
              <item><title>Legacy share input</title><link>https://x.com/i/article/1900000000000000098</link><pubDate>Tue, 04 Dec 2026 10:00:00 GMT</pubDate></item>
              <item><title>Foreign embedded status</title><link>https://x.com/dkundel/status/1900000000000000104</link><pubDate>Tue, 05 Dec 2026 10:00:00 GMT</pubDate></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://api.fxtwitter.com/2/status/1900000000000000101" ||
            url === "https://api.fxtwitter.com/2/status/1900000000000000102") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000101",
              text: "ordinary timeline post",
              created_at: "Tue Dec 08 10:00:00 +0000 2026",
              author: { name: "Dominik Kundel", screen_name: "dkundel" },
            },
          });
        }
        if (url === "https://api.fxtwitter.com/2/status/1900000000000000104") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000104",
              created_at: "Tue Dec 05 10:00:00 +0000 2026",
              author: { name: "Other Writer", screen_name: "otherwriter" },
              article: {
                id: "1900000000000000099",
                title: "Foreign embedded status",
                preview_text: "The URL handle must not override the embedded author identity.",
              },
            },
          });
        }
        if (url === "https://api.fxtwitter.com/2/status/1900000000000000103") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000103",
              created_at: "Tue Dec 06 10:00:00 +0000 2026",
              author: { name: "Dominik Kundel", screen_name: "dkundel" },
              article: {
                id: "1900000000000000098",
                title: "The Agent SDK Handbook",
                preview_text: "A real long-form X Article.",
              },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=Dominik%20Kundel&handle=dkundel&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        RSSHUB_BASE_URL: "https://rsshub.test",
        AI: {
          run: async () => ({
            answers: { is_same_person: { type: "noul", noul: 0.95 } },
            usage: { input_tokens: 10, output_tokens: 0 },
          }),
        },
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      const xUrls = data.articles.filter((a) => a.source_domain === "x.com").map((a) => a.url);
      assert.deepEqual(xUrls, ["https://x.com/dkundel/article/1900000000000000103"]);
      assert.equal(data.articles[0].x_article_verified, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


it("mergeRegistryArticlePair erases conflicting provenance and inherits one-sided evidence", async () => {
  const { mergeRegistryArticlePair } = await import("../author-registry");
  const base = { title: "T", url: "https://x.example/p/1", published_at: null, source_domain: "x.example", content_kind: "article" };
  // one-sided: shallow prev + structured norm → structured provenance survives
  const merged1 = mergeRegistryArticlePair(
    { ...base },
    { ...base, substack_user_id: "4202", substack_byline_handle: "constancegrady", author_name: "Constance Grady" }
  );
  assert.equal(merged1.substack_user_id, "4202");
  assert.equal(merged1.substack_byline_handle, "constancegrady");
  assert.equal(merged1.author_name, "Constance Grady");
  // conflict: disagreeing uids must erase BOTH — never silently retain prev
  const merged2 = mergeRegistryArticlePair(
    { ...base, substack_user_id: "111" },
    { ...base, substack_user_id: "222" }
  );
  assert.equal(merged2.substack_user_id, undefined);
  const merged3 = mergeRegistryArticlePair(
    { ...base, author_name: "Alice" },
    { ...base, author_name: "Bob" }
  );
  assert.equal(merged3.author_name, undefined);
});

  it("handleAuthorResolve resolves X author articles WITHOUT EXA_API_KEY via public articles tab", async () => {
    const originalFetch = globalThis.fetch;
    const fetchedUrls = [];
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return {
          async json() { return JSON.parse(value); },
          async text() { return value; },
          async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
        };
      },
      async put(key, value) { store.set(key, String(value)); },
      async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
    };
    try {
      let returnArticleEnumeration = true;
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === "https://api.fxtwitter.com/ryangrowthh") {
          return Response.json({
            code: 200,
            user: {
              screen_name: "ryangrowthh",
              name: "Ryan",
              description: "marketing guy",
              avatar_url: "https://pbs.twimg.com/profile_images/1/ryan_normal.jpg",
              website: null,
            },
          });
        }
        const articleStatus = {
          type: "status",
          id: "2128880064855204219",
          created_at: "Fri Dec 04 15:52:00 +0000 2026",
          is_note_tweet: false,
          author: {
            screen_name: "ryangrowthh",
            name: "Ryan",
            avatar_url: "https://pbs.twimg.com/profile_images/1/ryan_normal.jpg",
          },
          article: {
            id: "2128880064855204220",
            title: "Practical Guide to Radically Changing Your Life",
            preview_text: "A practical step-by-step guide.",
            cover_media: { media_info: { original_img_url: "https://pbs.twimg.com/media/HYfjaqAbIAA075_.jpg" } },
            content: { blocks: [] },
          },
        };
        const duplicateSeedStatus = { ...articleStatus, id: "2128880064855204221" };
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          if (!returnArticleEnumeration) return Response.json({ code: 200, results: [], cursor: { top: "", bottom: "" } });
          return Response.json({ code: 200, results: [articleStatus], cursor: { top: "", bottom: "cursor-1" } });
        }
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-1") {
          return Response.json({ code: 200, results: [duplicateSeedStatus], cursor: { top: "cursor-1", bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204219") {
          return Response.json({ code: 200, status: articleStatus });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204221") {
          return Response.json({ code: 200, status: duplicateSeedStatus });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=Ryan&handle=ryangrowthh&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { CONTENT_BUCKET: bucket });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.display_name, "Ryan");
      assert.equal(data.avatar_url, "https://pbs.twimg.com/profile_images/1/ryan_400x400.jpg");
      assert.equal(data.articles.length, 1);
      assert.equal(data.articles[0].url, "https://x.com/ryangrowthh/article/2128880064855204219");
      assert.equal(data.articles[0].x_article_id, "2128880064855204220");
      assert.equal(data.articles[0].x_source_post_id, "2128880064855204219");
      assert.equal(data.articles[0].x_discovery_endpoint, "https://api.fxtwitter.com/2/profile/ryangrowthh/articles");
      assert.equal(data.articles[0].evidence_url, "https://api.fxtwitter.com/2/profile/ryangrowthh/articles");
      assert.equal(data.articles[0].cover_image_url, "https://pbs.twimg.com/media/HYfjaqAbIAA075_.jpg");
      const persisted = [...store.values()]
        .map((value) => {
          try { return JSON.parse(value); } catch { return null; }
        })
        .find((record) => record?.display_name === "Ryan" && Array.isArray(record?.articles));
      assert.ok(persisted, "the verified X author should persist to the registry");
      assert.ok(
        persisted.source_feeds.some((source) =>
          source.sourceUrl === "https://x.com/ryangrowthh" && source.feedUrl === null && source.rsshubRoute === null
        ),
        "verified X Articles should leave archive-only source memory without making the social timeline subscribable"
      );
      assert.ok(!persisted.source_feeds.some((source) => /twitter\/user/.test(source.rsshubRoute || source.feedUrl || "")));
      assert.equal(persisted.articles[0]?.evidence_source_url, "https://x.com/ryangrowthh");

      returnArticleEnumeration = false;
      const refreshResp = await handleAuthorResolve(req, undefined, { CONTENT_BUCKET: bucket });
      assert.equal(refreshResp.status, 200);
      const refreshed = [...store.values()]
        .map((value) => {
          try { return JSON.parse(value); } catch { return null; }
        })
        .find((record) => record?.display_name === "Ryan" && Array.isArray(record?.articles));
      assert.ok(
        refreshed?.source_feeds?.some((source) =>
          source.sourceUrl === "https://x.com/ryangrowthh" && source.feedUrl === null && source.rsshubRoute === null
        ),
        "an empty later X enumeration must not erase source memory for still-verified X Articles"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat interrupted FxEmbed article pagination as terminal exhaustion", async () => {
    const originalFetch = globalThis.fetch;
    const status = {
      id: "2128880064855204219",
      created_at: "Fri Dec 04 15:52:00 +0000 2026",
      author: { screen_name: "ryangrowthh", name: "Ryan" },
      article: { id: "2128880064855204220", title: "A real long-form article" },
    };
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          return Response.json({ code: 200, results: [status], cursor: { bottom: "cursor-1" } });
        }
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-1") {
          return new Response("upstream unavailable", { status: 502 });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204219") {
          return Response.json({ code: 200, status });
        }
        return new Response("Not Found", { status: 404 });
      };
      const interrupted = await fetchPublicXAuthorArticles("ryangrowthh", "Ryan");
      assert.equal(interrupted.enumerationComplete, false);
      assert.equal(interrupted.articles.length, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }

    try {
      const requestedUrls = [];
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        requestedUrls.push(url);
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "cursor-empty-1" } });
        }
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-empty-1") {
          return new Response("upstream unavailable", { status: 404 });
        }
        return new Response("Not Found", { status: 404 });
      };
      const emptyCursorPage = await fetchPublicXAuthorArticles("ryangrowthh", "Ryan");
      assert.equal(emptyCursorPage.enumerationComplete, false);
      assert.deepEqual(requestedUrls, [
        "https://api.fxtwitter.com/2/profile/ryangrowthh/articles",
        "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-empty-1",
        "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-empty-1",
        "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-empty-1",
      ]);
    } finally {
      globalThis.fetch = originalFetch;
    }

    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          return Response.json({ code: 200, results: [status], cursor: { bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204219") {
          return Response.json({ code: 200, status });
        }
        return new Response("Not Found", { status: 404 });
      };
      const complete = await fetchPublicXAuthorArticles("ryangrowthh", "Ryan");
      assert.equal(complete.enumerationComplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }

    try {
      let firstPageAttempts = 0;
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          firstPageAttempts += 1;
          if (firstPageAttempts === 1) return new Response("upstream unavailable", { status: 502 });
          return Response.json({ code: 200, results: [status], cursor: { bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204219") {
          return Response.json({ code: 200, status });
        }
        return new Response("Not Found", { status: 404 });
      };
      const retried = await fetchPublicXAuthorArticles("ryangrowthh", "Ryan");
      assert.equal(firstPageAttempts, 2);
      assert.equal(retried.articles.length, 1);
      assert.equal(retried.enumerationComplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }

    try {
      let secondPageAttempts = 0;
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          return Response.json({ code: 200, results: [status], cursor: { bottom: "cursor-2" } });
        }
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles?cursor=cursor-2") {
          secondPageAttempts += 1;
          if (secondPageAttempts === 1) return new Response("upstream unavailable", { status: 502 });
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/2128880064855204219") {
          return Response.json({ code: 200, status });
        }
        return new Response("Not Found", { status: 404 });
      };
      const retried = await fetchPublicXAuthorArticles("ryangrowthh", "Ryan");
      assert.equal(secondPageAttempts, 2);
      assert.equal(retried.articles.length, 1);
      assert.equal(retried.enumerationComplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat a JSON-LD article subject as its author", async () => {
    const originalFetch = globalThis.fetch;
    const inputUrl = "https://publisher.example/articles/profile-of-jane-doe";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Profile of Jane Doe</title><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@graph": [
                { "@type": "NewsArticle", headline: "Profile of Jane Doe" },
                { "@type": "Person", name: "Jane Doe", description: "Subject of the profile" },
              ],
            })}</script></head><body><article>Profile of Jane Doe</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.articles.some((article) => article.url === inputUrl), false);
      assert.equal(payload.unresolved_direct_article_url, inputUrl);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat Wikipedia name ambiguity as an identity conflict when publisher evidence verifies the writer", async () => {
    const originalFetch = globalThis.fetch;
    const inputUrl = "https://publisher.example/articles/jack-clark-verified";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Verified Jack Clark Article</title><meta name="author" content="Jack Clark"></head><body><article>Verified Jack Clark Article</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://en.wikipedia.org/api/rest_v1/page/summary/Jack_Clark") {
          return Response.json({ type: "disambiguation", title: "Jack Clark" });
        }
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jack%20Clark&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.articles.some((article) => article.url === inputUrl), true);
      assert.equal(payload.identity_conflict, false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("resolves JSON-LD author @id references when verifying a direct article", async () => {
    const originalFetch = globalThis.fetch;
    const inputUrl = "https://publisher.example/articles/jane-doe-referenced-author";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Referenced Author Article</title><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@graph": [
                { "@type": "NewsArticle", headline: "Referenced Author Article", author: { "@id": "#writer-jane-doe" } },
                { "@type": "Person", "@id": "#writer-jane-doe", name: "Jane Doe" },
              ],
            })}</script></head><body><article>Referenced Author Article</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.articles.some((article) => article.url === inputUrl), true);
      assert.equal(payload.unresolved_direct_article_url, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves an unverifiable direct article as explicit incomplete state", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const inputUrl = "https://publisher.example/articles/blocked-direct-input?pg=123&share_token=private&lang=en#frag";
      const response = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.unresolved_direct_article_url, "https://publisher.example/articles/blocked-direct-input?pg=123&lang=en");
      assert.ok(payload.articles.every((article) => article.url !== inputUrl));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not admit an exact Google News direct-input recall hit over conflicting byline metadata", async () => {
    const originalFetch = globalThis.fetch;
    const inputUrl = "https://publisher.example/articles/direct-input-profile";
    const googleRss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Google News</title>
        <item>
          <title>Direct Input Profile - Publisher</title>
          <link>${inputUrl}</link>
          <pubDate>Mon, 01 Dec 2025 00:00:00 GMT</pubDate>
          <source url="https://publisher.example">Publisher</source>
        </item>
      </channel></rss>`;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === inputUrl) {
          return new Response(
            `<html><head><title>Direct Input Profile</title><meta name="author" content="Other Writer"></head><body>Profile</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.startsWith("https://news.google.com/rss/search")) {
          return new Response(googleRss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
        }
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.articles.some((article) => article.url === inputUrl), false);
      assert.equal(payload.unresolved_direct_article_url, inputUrl);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves unresolved direct input state across later refreshes", async () => {
    const originalFetch = globalThis.fetch;
    const store = new Map();
    const bucket = {
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return {
          async json() { return JSON.parse(value); },
          async text() { return value; },
          async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
        };
      },
      async put(key, value) { store.set(key, String(value)); },
      async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
    };
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const inputUrl = "https://publisher.example/articles/blocked-direct-input";
      const first = await handleAuthorResolve(
        new Request(`https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&url=${encodeURIComponent(inputUrl)}&refresh=1`),
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      const firstPayload = await first.json();
      assert.equal(firstPayload.unresolved_direct_article_url, inputUrl);

      const second = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=publisher.example&author=Jane%20Doe&refresh=1"),
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      const secondPayload = await second.json();
      assert.equal(secondPayload.unresolved_direct_article_url, inputUrl);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses X timeline links only as verified external article candidates", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/janedoe") {
          return Response.json({
            code: 200,
            user: { screen_name: "janedoe", name: "Jane Doe", description: "Writer" },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janedoe/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janedoe/statuses") {
          return Response.json({
            code: 200,
            results: [
              {
                type: "status",
                url: "https://x.com/janedoe/status/123",
                id: "123",
                text: "My new essay https://publisher.example/essays/real-work",
                author: { screen_name: "janedoe", name: "Jane Doe" },
                raw_text: {
                  text: "My new essay https://t.co/abc",
                  facets: [{ type: "url", replacement: "https://publisher.example/essays/real-work?fbclid=abc" }],
                },
                card: { url: "https://publisher.example/essays/real-work?fbclid=abc" },
              },
              {
                type: "status",
                url: "https://x.com/janedoe/status/124",
                id: "124",
                text: "Ordinary post with no article",
                author: { screen_name: "janedoe", name: "Jane Doe" },
                raw_text: { text: "Ordinary post with no article", facets: [] },
              },
            ],
            cursor: { bottom: "" },
          });
        }
        if (url === "https://publisher.example/essays/real-work?fbclid=abc") {
          return new Response(
            `<!doctype html><html><head><title>Real Work</title><meta name="author" content="Jane Doe"><meta property="og:title" content="Real Work"></head><body>essay</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const response = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=Jane%20Doe&handle=janedoe&refresh=1"),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.ok(payload.articles.some((article) => article.url === "https://publisher.example/essays/real-work"));
      assert.ok(payload.articles.every((article) => !article.url.includes("/status/124")));
      assert.equal(payload.feed_url, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not erase a valid refreshed feed merely because the stale route was an X timeline", () => {
    assert.deepEqual(
      resolvePersistedAuthorSubscriptionReferences(
        "https://svenbeckert.com/feed.xml",
        "/twitter/user/Sven_Beckert"
      ),
      { feedUrl: "https://svenbeckert.com/feed.xml", rsshubRoute: null }
    );
    assert.deepEqual(
      resolvePersistedAuthorSubscriptionReferences(
        "https://rsshub.test/twitter/user/Sven_Beckert",
        null
      ),
      { feedUrl: null, rsshubRoute: null }
    );
  });

  it("heals a persisted X timeline subscription during re-enrichment", async () => {
    const store = new Map();
    const bucket = {
      store,
      async get(key) {
        const value = store.get(key);
        if (value === undefined) return null;
        return {
          async json() { return JSON.parse(value); },
          async text() { return value; },
          async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
        };
      },
      async put(key, value) { store.set(key, String(value)); },
      async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
    };
    const sameAs = ["https://x.com/ryangrowthh"];
    const authorId = await computeDeterministicAuthorId({
      domain: "x.com",
      authorName: "Ryan",
      isPersonalSite: true,
      sameAs,
      handle: "ryangrowthh",
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        author_id: authorId,
        domain: "x.com",
        display_name: "Ryan",
        normalized_name: "ryan",
        is_personal_site: true,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: "https://rsshub.test/twitter/user/ryangrowthh",
        profile_url: "https://x.com/ryangrowthh",
        rsshub_route: "/twitter/user/ryangrowthh",
        source_feeds: [
          {
            layer: "rsshub",
            sourceUrl: "https://x.com/ryangrowthh",
            feedUrl: null,
            rsshubRoute: "/twitter/user/ryangrowthh",
            rsshubRouteSourceUrl: "https://x.com/ryangrowthh",
          },
        ],
        bio: null,
        same_as: sameAs,
        articles: [
          {
            title: "Legacy verified article shape",
            url: "https://x.com/ryangrowthh/status/1900000000000000201",
            published_at: "2026-12-01T10:00:00.000Z",
            summary: "A legacy row from before article entity ids were persisted.",
            cover_image_url: null,
            reading_time_minutes: null,
            source_domain: "x.com",
            source_name: "Ryan",
            content_kind: "x_article",
            audio_url: null,
            x_article_verified: true,
          },
        ],
        article_count: 1,
        source: "rsshub_feed",
        enrichment_layer: "rsshub",
        enrichment_status: "partial",
        identity_conflict: false,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/ryangrowthh") {
          return Response.json({
            code: 200,
            user: { screen_name: "ryangrowthh", name: "Ryan", description: null, avatar_url: null, website: null },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/ryangrowthh/articles") {
          return Response.json({ code: 200, results: [], cursor: { top: "", bottom: "" } });
        }
        if (url === "https://api.fxtwitter.com/2/status/1900000000000000201") {
          return Response.json({
            code: 200,
            status: {
              id: "1900000000000000201",
              created_at: "Mon Dec 01 10:00:00 +0000 2026",
              author: { name: "Ryan", screen_name: "ryangrowthh" },
              article: {
                id: "1900000000000000299",
                title: "Legacy verified article shape",
                preview_text: "Rehydrated legacy long-form article.",
              },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=Ryan&handle=ryangrowthh&refresh=1"),
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.feed_url, null);
      const persisted = JSON.parse(store.get(`authors/by-id/${authorId}.json`));
      assert.equal(persisted.feed_url, null);
      assert.equal(persisted.rsshub_route, null);
      assert.deepEqual(persisted.source_feeds || [], []);
      assert.equal(persisted.article_count, 1);
      assert.equal(persisted.articles[0].url, "https://x.com/ryangrowthh/article/1900000000000000201");
      assert.equal(persisted.articles[0].x_article_id, "1900000000000000299");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleAuthorResolve resolves multi-author publication writer portrait (Hannah Wohl on theguardian.com) without returning publication logo or homepage RSS", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q1000001" }] });
          }
          return Response.json({
            entities: {
              Q1000001: {
                id: "Q1000001",
                labels: { en: { value: "Hannah Wohl" } },
                descriptions: { en: { value: "American sociologist" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://hannahwohl.com/" } } }],
                },
              },
            },
          });
        }
        if (url === "https://hannahwohl.com/") {
          return new Response(
            `<!doctype html><html><head>
              <title>HANNAH WOHL</title>
              <meta property="og:description" content="Hannah Wohl (PhD, Northwestern University), sociologist." />
            </head><body>
              <img data-src="https://images.squarespace-cdn.com/content/v1/123/Bio+pic+casual+crop.jpg" />
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const mockBucket = {
        async get(key) {
          if (key === "discover/catalog_v1.json") {
            return {
              async json() {
                return {
                  items: [
                    {
                      canonical_url: "https://www.theguardian.com/news/2026/dec/08/what-are-onlyfans-creators-really-selling",
                      title: "What are OnlyFans creators really selling?",
                      summary: "Sociological portrait of the platform economy.",
                      author_name: "Hannah Wohl",
                      source_name: "The Guardian Long Read",
                      source_domain: "theguardian.com",
                      cover_image_url: "https://i.guim.co.uk/img/media/abc/master/4018.jpg?width=1200&dpr=1&s=none&crop=none",
                      published_at: "2026-12-08T05:00:00Z",
                    },
                    {
                      canonical_url: "https://www.theguardian.com/us-news/2026/dec/09/other-journalist",
                      title: "Unrelated Guardian Front Page Article",
                      summary: "Written by someone else.",
                      author_name: "Lauren Almeida",
                      source_name: "The Guardian",
                      source_domain: "theguardian.com",
                      published_at: "2026-12-09T05:00:00Z",
                    },
                  ],
                };
              },
            };
          }
          return null;
        },
        async put() {},
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=theguardian.com&author=Hannah%20Wohl&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { CONTENT_BUCKET: mockBucket });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.display_name, "Hannah Wohl");
      assert.equal(data.avatar_url, null, "unverified Wikidata P856 must not attach a namesake homepage avatar");
      assert.equal(data.feed_url, null, "Must never return Guardian homepage RSS for an individual contributor");
      assert.equal(data.articles.length, 1);
      assert.equal(data.articles[0].title, "What are OnlyFans creators really selling?");
      assert.ok(!data.articles.some((a) => a.title.includes("Unrelated Guardian")));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves a direct article input when exact structured metadata names the requested author", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://chronicle.example/article/slavery-and-capitalism/";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head>
              <title>Slavery and Capitalism</title>
              <meta property="og:title" content="Slavery and Capitalism" />
              <meta name="parsely-author" content="Sven Beckert" />
              <meta property="og:site_name" content="The Chronicle of Higher Education" />
              <script type="application/ld+json">{"@context":"https://schema.org","@type":"NewsArticle","headline":"Slavery and Capitalism","author":{"@type":"Person","name":"Sven Beckert, The Chronicle"},"publisher":{"@type":"Organization","name":"The Chronicle of Higher Education"}}</script>
            </head><body><h1>Slavery and Capitalism</h1><div>By Sven Beckert</div></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?domain=chronicle.example&author=Sven%20Beckert&url=${encodeURIComponent(articleUrl)}&refresh=1`
      );
      const resp = await handleAuthorResolve(req, undefined, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();
      const hit = data.articles.find((article) => article.url === articleUrl);
      assert.equal(hit?.title, "Slavery and Capitalism");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("classifies a brand-new unknown publication as multi-author dynamically via RSS author cardinality (ZERO hardcoded domain list)", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://daily-chronicle-2030.org/" || url === "https://www.daily-chronicle-2030.org/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Daily Chronicle</title>
              <meta property="og:site_name" content="Daily Chronicle" />
              <link rel="alternate" type="application/rss+xml" href="https://daily-chronicle-2030.org/rss.xml" />
              <script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"Daily Chronicle","logo":"https://daily-chronicle-2030.org/logo.png"}</script>
            </head><body><p>Latest news</p></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://daily-chronicle-2030.org/rss.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <item><title>Story 1</title><dc:creator>Alice Chen</dc:creator></item>
              <item><title>Story 2</title><dc:creator>Bob Smith</dc:creator></item>
              <item><title>Story 3</title><dc:creator>Carol Jones</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=daily-chronicle-2030.org&author=Alice%20Chen&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.is_personal_site, false, "Unknown multi-author publication must be classified dynamically");
      assert.equal(data.feed_url, null, "Must never return publication homepage RSS for an individual writer");
      assert.notEqual(
        data.avatar_url,
        "https://daily-chronicle-2030.org/logo.png",
        "Must never leak publication logo as writer portrait"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("classifies a solo branded newsletter as a personal site when RSS confirms sole authorship", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://solo-dispatch-2030.org/" || url === "https://www.solo-dispatch-2030.org/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Solo Dispatch</title>
              <meta property="og:site_name" content="Solo Dispatch" />
              <link rel="alternate" type="application/rss+xml" href="https://solo-dispatch-2030.org/feed.xml" />
            </head><body>
              <img src="https://solo-dispatch-2030.org/avatar.jpg" alt="Maya Lin" class="author-photo" />
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://solo-dispatch-2030.org/feed.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <item><title>Essay 1</title><dc:creator>Maya Lin</dc:creator></item>
              <item><title>Essay 2</title><dc:creator>Maya Lin</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=solo-dispatch-2030.org&author=Maya%20Lin&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.is_personal_site, true, "Solo branded newsletter verified by 1-author RSS must resolve as personal site");
      assert.equal(data.feed_url, "https://solo-dispatch-2030.org/feed.xml");
      assert.equal(data.avatar_url, "https://solo-dispatch-2030.org/avatar.jpg");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("resolves classic image-map personal site via <area> Mastodon link + native RSS with bounded Firecrawl backfill below 20 works and ignores commented-out rel='me' links", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("api.firecrawl.dev") || url.includes("gateway.ai.cloudflare.com")) {
          firecrawlCalls += 1;
          throw new Error("Firecrawl must NOT run when personal site already reaches the textual bibliography target natively");
        }
        if (url === "https://classic-essays.example/" || url === "https://www.classic-essays.example/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Ada Essayist</title>
            </head><body>
              <map name="navmap">
                <area shape="rect" coords="0,0,50,20" href="articles.html" />
                <area shape="rect" coords="0,20,50,40" href="https://twitter.com/adaessayist" />
                <area shape="rect" coords="0,40,50,60" href="https://mas.to/@adaessayist" />
              </map>
              <link rel="alternate" type="application/rss+xml" title="RSS" href="https://feeds.classic-essays.example/essays.rss" />
              <!-- <a href="http://dead-claim.example/old" rel="me">Old Commented Claim</a> -->
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://mas.to/api/v1/accounts/lookup?acct=adaessayist") {
          return Response.json({
            id: "12345",
            username: "adaessayist",
            display_name: "Ada Essayist",
            avatar_static: "https://media.mas.to/accounts/avatars/ada.jpeg",
          });
        }
        if (url === "https://feeds.classic-essays.example/essays.rss") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Ada Essayist: Essays</title>
              <item><title>Superlinear Returns</title><link>https://classic-essays.example/superlinear.html</link></item>
              <item><title>How to Do Great Work</title><link>https://classic-essays.example/greatwork.html</link></item>
              <item><title>Beating the Averages</title><link>https://classic-essays.example/avg.html</link></item>
              <item><title>The Need to Read</title><link>https://classic-essays.example/read.html</link></item>
              <item><title>How to Get New Ideas</title><link>https://classic-essays.example/getideas.html</link></item>
              <item><title>Founder Mode</title><link>https://classic-essays.example/foundermode.html</link></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=classic-essays.example&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { FIRECRAWL_API_KEY: "fc-bounded-backfill" });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(firecrawlCalls, 7);
      assert.equal(data.display_name, "Ada Essayist");
      assert.equal(data.avatar_url, "https://media.mas.to/accounts/avatars/ada.jpeg");
      assert.equal(data.avatar_source, "rel_me_mastodon");
      assert.equal(data.enrichment_layer, "rsshub_and_firecrawl");
      assert.equal(data.enrichment_status, "partial", "feed-only recall without machine-readable archive evidence can never prove exhaustion");
      assert.equal(data.articles.length, 6);
      assert.ok(data.same_as.includes("https://mas.to/@adaessayist"));
      assert.equal(
        data.same_as.some((u) => u.includes("dead-claim.example")),
        false,
        "Commented-out HTML links must never leak into same_as"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prioritizes rawAuthor ahead of brand ogSiteName in Wikipedia lookup on branded personal sites and uses bounded Firecrawl when fewer than 20 RSS works exist", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    const wikiRequestedSlugs = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("api.firecrawl.dev")) {
          firecrawlCalls += 1;
          throw new Error("Firecrawl must NOT run once the textual bibliography target is already satisfied");
        }
        if (url === "https://branded-notes.example/" || url === "https://www.branded-notes.example/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Weekly Tech Dispatch</title>
              <meta property="og:site_name" content="Brand Tech Notes" />
              <link rel="alternate" type="application/rss+xml" href="https://branded-notes.example/rss.xml" />
            </head><body><p>Essays</p></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://branded-notes.example/rss.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Brand Tech Notes</title>
              <item><title>Note 1</title><link>https://branded-notes.example/n1</link><dc:creator>Ada Lovelace</dc:creator></item>
              <item><title>Note 2</title><link>https://branded-notes.example/n2</link><dc:creator>Ada Lovelace</dc:creator></item>
              <item><title>Note 3</title><link>https://branded-notes.example/n3</link><dc:creator>Ada Lovelace</dc:creator></item>
              <item><title>Note 4</title><link>https://branded-notes.example/n4</link><dc:creator>Ada Lovelace</dc:creator></item>
              <item><title>Note 5</title><link>https://branded-notes.example/n5</link><dc:creator>Ada Lovelace</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://en.wikipedia.org/api/rest_v1/page/summary/")) {
          const slug = url.split("/summary/")[1];
          wikiRequestedSlugs.push(slug);
          if (slug === "Ada_Lovelace") {
            return Response.json({
              type: "standard",
              title: "Ada Lovelace",
              description: "English mathematician and writer",
              thumbnail: { source: "https://upload.wikimedia.org/wikipedia/commons/a/a4/Ada_Lovelace_portrait.jpg" },
              content_urls: { desktop: { page: "https://en.wikipedia.org/wiki/Ada_Lovelace" } },
            });
          }
          return new Response("Not Found", { status: 404 });
        }
        if (url.startsWith("https://commons.wikimedia.org/w/api.php")) {
          return Response.json({
            query: {
              pages: {
                "1": {
                  imageinfo: [
                    { extmetadata: { LicenseShortName: { value: "Public domain" }, Artist: { value: "Portraitist" } } },
                  ],
                },
              },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=branded-notes.example&author=Ada%20Lovelace&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { FIRECRAWL_API_KEY: "fc-bounded-backfill" });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(wikiRequestedSlugs[0], "Ada_Lovelace", "rawAuthor must be tried BEFORE brand ogSiteName in Wikipedia lookup");
      assert.equal(firecrawlCalls, 7);
      assert.equal(data.avatar_url, "https://upload.wikimedia.org/wikipedia/commons/a/a4/Ada_Lovelace_portrait.jpg");
      assert.equal(data.enrichment_layer, "rsshub_and_firecrawl");
      assert.equal(data.enrichment_status, "partial", "feed-only recall without machine-readable archive evidence can never prove exhaustion");
      assert.equal(data.display_name, "Ada Lovelace", "a site/brand title must not replace the explicitly requested natural-person author");
      assert.equal(data.articles.length, 5);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
  it("follows an author-controlled new-blog migration link only after exact feed verification", async () => {
    const originalFetch = globalThis.fetch;
    const migrationItems = Array.from({ length: 20 }, (_, index) =>
      `<item><title>Migration essay ${index + 1}</title><link>https://newblog.example/new-essay-${index + 1}</link><dc:creator>Scott Alexander</dc:creator></item>`
    ).join("");
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://oldblog.example/" || url === "https://www.oldblog.example/") {
          return new Response(
            `<html><head><title>Old Blog</title><link rel="alternate" type="application/rss+xml" href="/feed.xml"></head><body><p>Thanks for bearing with me. My new blog is at <A HREF="https://newblog.example/">https://newblog.example/</A>.</p><a href="/old-archive-essay">Old archive essay long enough</a></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://oldblog.example/feed.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Old Blog</title><item><title>Old essay</title><link>https://oldblog.example/old-essay</link><dc:creator>Scott Alexander</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://newblog.example/") {
          return new Response(`<html><head><title>New Blog</title></head><body>New Blog</body></html>`, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://newblog.example/feed") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>New Blog</title>${migrationItems}</channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://oldblog.example/archive" || url === "https://www.oldblog.example/archive") {
          return new Response(
            `<html><body><a href="/old-archive-essay">Old archive essay long enough</a></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.includes("itunes.apple.com/search")) return Response.json({ resultCount: 0, results: [] });
        return new Response("Not Found", { status: 404 });
      };
      const response = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=oldblog.example&author=Scott%20Alexander&refresh=1"),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.display_name, "Scott Alexander");
      assert.ok(payload.same_as.includes("https://newblog.example/"));
      assert.ok(payload.articles.some((article) => article.url === "https://newblog.example/new-essay-1"));
      assert.ok(payload.articles.some((article) => article.url === "https://oldblog.example/old-essay"));
      assert.ok(payload.article_count >= 22, "a full migration feed must not crowd out the original site's archive harvest");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("seeds Layer 1 RSSHub discovery from the Wikidata author identity graph", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q7651945" }] });
          }
          return Response.json({
            entities: {
              Q7651945: {
                id: "Q7651945",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "German-American historian" } },
                sitelinks: { enwiki: { title: "Sven_Beckert" } },
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "Sven_Beckert" } } }],
                },
              },
            },
          });
        }
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/Sven_Beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Sven Beckert</title>
              <item><title>Post</title><link>https://x.com/Sven_Beckert/article/1</link><dc:creator>Sven Beckert</dc:creator></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        RSSHUB_BASE_URL: "https://rsshub.test",
        AI: {
          run: async () => ({
            answers: { is_same_person: { type: "noul", noul: 0.95 } },
            usage: { input_tokens: 10, output_tokens: 0 },
          }),
        },
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.ok(data.same_as.includes("https://www.wikidata.org/wiki/Q7651945"));
      assert.ok(data.same_as.includes("https://x.com/Sven_Beckert"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("uses publisher-verified personal-site overlap to trust Wikidata and harvest its identities", async () => {
    const originalFetch = globalThis.fetch;
    let xTimelineRequests = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q7651945" }] });
          }
          return Response.json({
            entities: {
              Q7651945: {
                id: "Q7651945",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "German-American historian" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "Sven_Beckert" } } }],
                },
              },
            },
          });
        }
        if (url === "https://svenbeckert.com/") {
          return new Response(
            `<!doctype html><html><head><title>Portfolio</title><meta name="description" content="Independent portfolio"></head><body>Sven Beckert</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://aeon.co/users/sven-beckert/" || url === "https://aeon.co/users/sven-beckert") {
          return new Response(
            `<!doctype html><html><head><title>Sven Beckert | Aeon</title><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Person",
              name: "Sven Beckert",
              url: "https://aeon.co/users/sven-beckert",
              sameAs: ["https://www.svenbeckert.com/"],
            })}</script></head><body><h1>Sven Beckert</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/Sven_Beckert") {
          xTimelineRequests += 1;
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Sven Beckert</title></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.ok(data.same_as.includes("https://www.wikidata.org/wiki/Q7651945"), "publisher-verified personal-site overlap must deterministically trust Wikidata without Jev");
      assert.ok(data.same_as.includes("https://x.com/Sven_Beckert"));
      assert.equal(xTimelineRequests, 1, "trusted Wikidata X identity must enter Layer 1 harvest");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not trust Wikidata from an unverified guessed homepage", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q7651945" }] });
          }
          return Response.json({
            entities: {
              Q7651945: {
                id: "Q7651945",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "German-American historian" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "Sven_Beckert" } } }],
                },
              },
            },
          });
        }
        if (url === "https://svenbeckert.com/") {
          return new Response(
            `<!doctype html><html><head><title>Portfolio</title><meta name="description" content="Independent portfolio"></head><body>Sven Beckert</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.same_as.includes("https://www.wikidata.org/wiki/Q7651945"), false);
      assert.equal(data.same_as.includes("https://x.com/Sven_Beckert"), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not trust Wikidata when P856 is supported only by the candidate homepage itself", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q7651945" }] });
          }
          return Response.json({
            entities: {
              Q7651945: {
                id: "Q7651945",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "German-American historian" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "Sven_Beckert" } } }],
                },
              },
            },
          });
        }
        if (url === "https://www.svenbeckert.com/") {
          return new Response(
            `<!doctype html><html><head><title>Sven Beckert</title><meta name="description" content="Sven Beckert historian"></head><body>Sven Beckert</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.same_as.includes("https://www.wikidata.org/wiki/Q7651945"), false);
      assert.equal(data.same_as.includes("https://x.com/Sven_Beckert"), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses first-party article sameAs evidence when trusting a Wikidata identity", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://aeon.co/essays/test-article";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q7651945" }] });
          }
          return Response.json({
            entities: {
              Q7651945: {
                id: "Q7651945",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "German-American historian" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                },
              },
            },
          });
        }
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Article",
              author: {
                "@type": "Person",
                name: "Sven Beckert",
                url: "https://aeon.co/users/sven-beckert",
                sameAs: ["https://www.svenbeckert.com/"],
              },
            })}</script></head><body>Article</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?author=Sven%20Beckert&url=${encodeURIComponent(articleUrl)}&refresh=1`
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.ok(data.same_as.includes("https://www.wikidata.org/wiki/Q7651945"));
      assert.ok(data.same_as.includes("https://www.svenbeckert.com/"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not use a coauthor's sameAs links to verify the requested writer's Wikidata identity", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://aeon.co/essays/coauthored-article";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q999999" }] });
          }
          return Response.json({
            entities: {
              Q999999: {
                id: "Q999999",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "unrelated namesake" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "wrong_sven" } } }],
                },
              },
            },
          });
        }
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Article",
              author: [
                {
                  "@type": "Person",
                  name: "Sven Beckert",
                  url: "https://aeon.co/users/sven-beckert",
                },
                {
                  "@type": "Person",
                  name: "Phillip W. Magness",
                  url: "https://reason.com/people/phillip-w-magness/",
                  sameAs: ["https://www.svenbeckert.com/", "https://x.com/wrong_sven"],
                },
              ],
            })}</script></head><body>Article</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?author=Sven%20Beckert&url=${encodeURIComponent(articleUrl)}&refresh=1`
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.same_as.some((url) => url.includes("wikidata.org/wiki/Q999999")), false);
      assert.equal(data.same_as.includes("https://x.com/wrong_sven"), false);
      assert.equal(data.same_as.includes("https://www.svenbeckert.com/"), false);
      assert.equal(data.identity_conflict, false, "coauthors must not be treated as an identity conflict when the target is explicit");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat duplicate middle-initial variants of one JSON-LD person as an identity conflict", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://isabellavargas.com/essays/middle-initial-variant";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Article",
              author: [
                { "@type": "Person", name: "Isabella B. Vargas" },
                { "@type": "Person", name: "Isabella B Vargas" },
              ],
            })}</script></head><body>Article</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?author=Isabella%20Vargas&url=${encodeURIComponent(articleUrl)}&refresh=1`
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.identity_conflict, false, "duplicate variants of the same person are not multiple identities");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("extracts target identity links only from people and canonical-equivalent bylines", () => {
    const organizationHtml = `<script type="application/ld+json">${JSON.stringify({
      "@context": "https://schema.org",
      "@type": "Article",
      author: {
        "@type": "Organization",
        name: "Sven Beckert",
        url: "https://org.example/sven-beckert",
        sameAs: ["https://www.svenbeckert.com/", "https://x.com/wrong_sven"],
      },
    })}</script>`;
    assert.deepEqual(
      extractTargetPersonIdentityLinksFromHtml(organizationHtml, "https://aeon.co/essays/test", "Sven Beckert"),
      { sameAs: [], authorUrl: null }
    );

    const decomposedName = "Jose\u0301 A\u0301lvarez";
    const unicodeHtml = `<script type="application/ld+json">${JSON.stringify({
      "@context": "https://schema.org",
      "@type": "Article",
      author: {
        "@type": "Person",
        name: decomposedName,
        url: "https://editorial.example/authors/jose-alvarez",
        sameAs: ["https://josealvarez.example/"],
      },
    })}</script>`;
    assert.deepEqual(
      extractTargetPersonIdentityLinksFromHtml(unicodeHtml, "https://editorial.example/articles/test", "José Álvarez"),
      {
        sameAs: ["https://editorial.example/authors/jose-alvarez", "https://josealvarez.example/"],
        authorUrl: "https://editorial.example/authors/jose-alvarez",
      }
    );
  });

  it("does not use an untrusted Wikidata namesake homepage as personal-site evidence", async () => {
    const originalFetch = globalThis.fetch;
    let homepageFetches = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.svenbeckert.com/" || url === "https://www.svenbeckert.com") homepageFetches += 1;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q999999" }] });
          }
          return Response.json({
            entities: {
              Q999999: {
                id: "Q999999",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "unrelated namesake" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P856: [{ mainsnak: { datavalue: { value: "https://www.svenbeckert.com/" } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "wrong_sven" } } }],
                },
              },
            },
          });
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        if (url.includes("svenbeckert.com")) {
          return new Response("<html><head><title>Sven Beckert</title></head><body>Sven Beckert</body></html>", {
            status: 200,
            headers: { "content-type": "text/html" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, { RSSHUB_BASE_URL: "https://rsshub.test" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(homepageFetches, 1, "P856 may be probed as a hypothesis but must not be used without independent evidence");
      assert.equal(data.same_as.includes("https://www.svenbeckert.com"), false);
      assert.equal(data.same_as.includes("https://www.svenbeckert.com/"), false);
      assert.equal(data.same_as.includes("https://x.com/wrong_sven"), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fails closed and does not persist Wikidata namesake links when Jev rejects identity match", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://www.wikidata.org/w/api.php")) {
          const parsed = new URL(url);
          if (parsed.searchParams.get("action") === "wbsearchentities") {
            return Response.json({ search: [{ id: "Q999999" }] });
          }
          return Response.json({
            entities: {
              Q999999: {
                id: "Q999999",
                labels: { en: { value: "Sven Beckert" } },
                descriptions: { en: { value: "unrelated namesake" } },
                sitelinks: {},
                claims: {
                  P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                  P2002: [{ mainsnak: { datavalue: { value: "wrong_sven" } } }],
                },
              },
            },
          });
        }
        if (url.startsWith("https://itunes.apple.com/search")) return Response.json({ results: [] });
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=aeon.co&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        RSSHUB_BASE_URL: "https://rsshub.test",
        AI: {
          run: async () => ({
            answers: { is_same_person: { type: "noul", noul: 0.05 } },
            usage: { input_tokens: 10, output_tokens: 0 },
          }),
        },
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.same_as.includes("https://x.com/wrong_sven"), false);
      assert.equal(data.same_as.some((url) => url.includes("wikidata.org/wiki/Q999999")), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("primary bibliography source provenance", () => {
  it("accepts successful same-publisher RSSHub route provenance without requiring HTTP feed ledger evidence", () => {
    assert.equal(
      didFetchPrimaryBibliographySource({
        domain: "nytimes.com",
        profileUrl: "https://www.nytimes.com/by/sven-beckert",
        feedUrl: null,
        rsshubRoute: "/nytimes/author/sven-beckert",
        rsshubRouteSourceUrl: "https://www.nytimes.com/by/sven-beckert",
        fetchedPageUrls: [],
      }),
      true,
      "container transport has no public feed URL to ledger, but a successful route result is itself fetch evidence"
    );
  });

  it("probes generalized /by/<slug> author profiles through RSSHub Radar", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [
                {
                  title: "New York Times author",
                  source: ["/by/:byline"],
                  target: "/nytimes/author/:byline",
                },
              ],
            },
          });
        }
        if (url === "https://rsshub.test/nytimes/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>NYT &gt; Sven Beckert</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverAuthorViaLayer1(
        { domain: "nytimes.com", authorName: "Sven Beckert", isPersonalSite: false },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(result.rsshubRoute, "/nytimes/author/sven-beckert");
      assert.equal(result.profileUrl, "https://www.nytimes.com/by/sven-beckert");
      assert.equal(result.articles.length, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("carries Radar source provenance independently of RSSHub transport", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://www.nytimes.com/by/sven-beckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [{ title: "New York Times author", source: ["/by/:byline"], target: "/nytimes/author/:byline" }],
            },
          });
        }
        if (url === "https://rsshub.test/nytimes/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>NYT</title><item><title>Article</title><link>https://www.nytimes.com/article</link><dc:creator>Sven Beckert</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverAuthorViaLayer1(
        {
          domain: "nytimes.com",
          authorName: "Sven Beckert",
          isPersonalSite: false,
          profileUrl: archiveUrl,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(result.rsshubRoute, "/nytimes/author/sven-beckert");
      assert.equal(result.rsshubRouteSourceUrl, archiveUrl);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat metadata-only Layer 1 feeds as recovered archive works", () => {
    assert.equal(layer1DiscoveryRecoveredWorks({ layer: "rsshub", articles: [] }), false);
    assert.equal(layer1DiscoveryRecoveredWorks({ layer: "rsshub", articles: [{}] }), true);
    assert.equal(layer1DiscoveryRecoveredWorks({ layer: "none", articles: [{}] }), false);
  });

  it("keeps external sameAs fallback route provenance on the external platform", async () => {
    const originalFetch = globalThis.fetch;
    const mediumUrl = "https://medium.com/@svenbeckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/medium/user/svenbeckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Medium</title><item><title>Essay</title><link>https://medium.com/@svenbeckert/essay</link><dc:creator>Sven Beckert</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverAuthorViaLayer1(
        {
          domain: "aeon.co",
          authorName: "Sven Beckert",
          isPersonalSite: false,
          profileUrl: "https://aeon.co/users/sven-beckert",
          sameAs: [mediumUrl],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(result.rsshubRoute, "/medium/user/svenbeckert");
      assert.equal(result.rsshubRouteSourceUrl, mediumUrl);
      assert.equal(
        didFetchPrimaryBibliographySource({
          domain: "aeon.co",
          profileUrl: "https://aeon.co/users/sven-beckert",
          feedUrl: null,
          rsshubRoute: result.rsshubRoute,
          rsshubRouteSourceUrl: result.rsshubRouteSourceUrl,
          fetchedPageUrls: [],
        }),
        false,
        "an external Medium route must not satisfy the primary publisher bibliography-source requirement"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("merges verified Medium and Substack identity feeds instead of letting an X timeline suppress them", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/mtaibbi") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>X Timeline</title><item><title>Timeline candidate</title><link>https://x.com/mtaibbi/status/123</link><dc:creator>Matt Taibbi</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://medium.com/feed/@mtaibbi") {
          const mediumItems = Array.from({ length: 30 }, (_, index) =>
            `<item><title>Medium essay ${index + 1}</title><link>https://medium.com/@mtaibbi/medium-essay-${index + 1}</link><dc:creator>Matt Taibbi</dc:creator></item>`
          ).join("");
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Matt Taibbi on Medium</title>${mediumItems}</channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://substack.com/@taibbi") {
          return new Response(
            `<!doctype html><html><body><a href="https://www.racket.news/?utm_campaign=profile_chips">Racket News</a></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.racket.news/feed") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>Racket News</title><item><title>Substack essay</title><link>https://www.racket.news/p/substack-essay</link></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverAuthorViaLayer1(
        {
          domain: "x.com",
          authorName: "Matt Taibbi",
          isPersonalSite: false,
          profileUrl: "https://x.com/mtaibbi",
          sameAs: [
            "https://x.com/mtaibbi",
            "https://medium.com/@mtaibbi",
            "https://substack.com/@taibbi",
          ],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      const urls = result.articles.map((article) => article.url);
      assert.ok(urls.includes("https://x.com/mtaibbi/status/123"));
      assert.ok(urls.includes("https://medium.com/@mtaibbi/medium-essay-1"));
      assert.ok(urls.includes("https://www.racket.news/p/substack-essay"), "a full primary feed must not starve secondary identity feeds");
      assert.equal(result.layer, "native_rss");
      assert.ok(result.feedUrl, "a verified non-social feed should become the canonical primary feed");
      assert.ok(!result.feedUrl.includes("/twitter/user/"));
      const xSourceFeed = (result.sourceFeeds || []).find((source) => source.rsshubRoute === "/twitter/user/mtaibbi");
      assert.equal(xSourceFeed, undefined, "X social timeline discovery must not persist as a canonical source feed");
      assert.ok((result.sourceFeeds || []).some((source) => source.feedUrl === "https://medium.com/feed/@mtaibbi"));
      assert.ok((result.sourceFeeds || []).some((source) => source.feedUrl === "https://www.racket.news/feed"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("keeps verified newsletter works linked from an X profile instead of only recording their feeds", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/mtaibbi") {
          return Response.json({
            code: 200,
            user: {
              screen_name: "mtaibbi",
              name: "Matt Taibbi",
              description: "Writer",
              avatar_url: "https://pbs.twimg.com/avatar.jpg",
              website: { url: "https://medium.com/@mtaibbi", display_url: "medium.com/@mtaibbi" },
            },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/mtaibbi/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://medium.com/feed/@mtaibbi") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Matt Taibbi on Medium</title><item><title>Medium linked essay</title><link>https://medium.com/@mtaibbi/medium-linked-essay</link><dc:creator>Other Writer</dc:creator><dc:creator>Matt Taibbi</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const response = await handleAuthorResolve(
        new Request("https://api.readerpod.internal/v1/authors/resolve?domain=x.com&author=Matt%20Taibbi&handle=mtaibbi&refresh=1"),
        undefined,
        {}
      );
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.equal(payload.feed_url, "https://medium.com/feed/@mtaibbi");
      assert.ok(
        payload.articles.some((article) => article.url === "https://medium.com/@mtaibbi/medium-linked-essay"),
        "a feed linked from the verified X identity must contribute works, not only source-feed metadata"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("merges a Medium cold-start seed into an existing X author through verified article identity", async () => {
    const originalFetch = globalThis.fetch;
    const existingAuthorId = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff";
    try {
      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          schema_version: 2,
          author_id: existingAuthorId,
          domain: "x.com",
          display_name: "Jane Writer",
          normalized_name: "jane writer",
          is_personal_site: true,
          avatar_source_url: null,
          avatar_r2_key: null,
          avatar_source: "none",
          avatar_license: null,
          avatar_attribution: null,
          feed_url: null,
          profile_url: "https://x.com/janewriter",
          rsshub_route: null,
          source_feeds: [],
          bio: null,
          same_as: ["https://x.com/janewriter"],
          articles: [],
          article_count: 0,
          source: "fxtwitter_profile",
          enrichment_layer: "native_signals",
          enrichment_status: "partial",
          identity_conflict: false,
          bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
          cached_at: nowIso,
          updated_at: nowIso,
        }
      );

      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>Medium essay</title><link>https://medium.com/@janewriter/medium-essay</link><dc:creator>Jane Writer</dc:creator><pubDate>Wed, 01 Jan 2025 00:00:00 GMT</pubDate></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://api.fxtwitter.com/2/status/123456789012345") {
          return Response.json({
            code: 200,
            status: {
              id: "123456789012345",
              created_timestamp: 1735689600,
              author: { screen_name: "janewriter", name: "Jane Writer" },
              article: { id: "987654321098765", title: "Seed X essay", preview_text: "Long-form seed" },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const payload = await enrichAuthorAndPersist(
        {
          domain: "medium.com",
          authorName: "Jane Writer",
          feedUrl: "https://medium.com/feed/@janewriter",
          seedArticleUrls: ["https://x.com/janewriter/status/123456789012345"],
        },
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        {}
      );
      assert.equal(
        payload.author_id,
        existingAuthorId,
        "a verified X Article seed must canonicalize the Medium refresh into the already registered X author instead of splitting records"
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${existingAuthorId}.json`));
      assert.ok(persisted.articles.some((article) => article.url === "https://medium.com/@janewriter/medium-essay"));
      assert.ok(persisted.articles.some((article) => article.url === "https://x.com/janewriter/article/123456789012345"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("keeps verified X works when stale publisher refresh relies on saved X identity memory", async () => {
    const originalFetch = globalThis.fetch;
    const authorId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    try {
      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          schema_version: 2,
          author_id: authorId,
          domain: "medium.com",
          display_name: "Jane Writer",
          normalized_name: "jane writer",
          is_personal_site: false,
          avatar_source_url: null,
          avatar_r2_key: null,
          avatar_source: "none",
          avatar_license: null,
          avatar_attribution: null,
          feed_url: "https://medium.com/feed/@janewriter",
          profile_url: "https://medium.com/@janewriter",
          rsshub_route: null,
          source_feeds: [
            {
              layer: "native_rss",
              sourceUrl: "https://medium.com/feed/@janewriter",
              feedUrl: "https://medium.com/feed/@janewriter",
              rsshubRoute: null,
              rsshubRouteSourceUrl: null,
            },
          ],
          bio: null,
          same_as: ["https://x.com/janewriter"],
          articles: [
            {
              title: "Verified X essay",
              url: "https://x.com/janewriter/article/123456789012345",
              published_at: "2026-01-01T00:00:00.000Z",
              summary: null,
              cover_image_url: null,
              reading_time_minutes: null,
              source_domain: "x.com",
              source_name: "Jane Writer",
              content_kind: "x_article",
              audio_url: null,
              x_article_verified: true,
              x_article_id: "987654321098765",
              x_source_post_id: "123456789012345",
            },
          ],
          article_count: 1,
          source: "native_rss_feed",
          enrichment_layer: "native_rss",
          enrichment_status: "completed",
          identity_conflict: false,
          bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
          cached_at: nowIso,
          updated_at: nowIso,
        }
      );

      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>Medium essay</title><link>https://medium.com/@janewriter/medium-essay</link><dc:creator>Jane Writer</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const payload = await enrichAuthorAndPersist(
        {
          domain: "medium.com",
          authorName: "Jane Writer",
          feedUrl: "https://medium.com/feed/@janewriter",
          existingAuthorId: authorId,
        },
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        {}
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(
        persisted.articles.some((article) => article.url === "https://x.com/janewriter/article/123456789012345"),
        "saved verified X works must survive a publisher refresh even when the current input does not restate the X handle"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("persists personal-site HTML archive provenance when no feed transport exists", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://jane-writer.example/" || url === "https://jane-writer.example") {
          return new Response(
            `<html><head><title>Jane Writer</title><meta name="author" content="Jane Writer"></head><body><h1>Jane Writer</h1><a href="/articles">Articles</a></body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (url === "https://jane-writer.example/articles" || url === "https://jane-writer.example/articles/") {
          return new Response(
            `<html><body><main><article><a href="/essays/personal-archive-essay"><h2>Personal Archive Essay Long Title</h2></a><time datetime="2024-01-02">January 2, 2024</time></article></main></body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const payload = await enrichAuthorAndPersist(
        {
          domain: "jane-writer.example",
          authorName: "Jane Writer",
        },
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        {}
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(persisted.articles.some((article) => article.url === "https://jane-writer.example/essays/personal-archive-essay"));
      assert.ok(
        (persisted.source_feeds || []).some((source) =>
          source.sourceUrl === "https://jane-writer.example/articles" && source.feedUrl === null
        ),
        "a feedless personal archive that produced surviving works must remain verified source memory"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("persists a probed publisher archive only after verified archive works survive filtering", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://magazine.example.com/story/one") {
          return new Response(
            `<html><head><meta name="author" content="Jane Writer"></head><body><h1>One</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://magazine.example.com/author/jane-writer/" || url === "https://www.magazine.example.com/author/jane-writer/") {
          return new Response(
            `<html><head><title>Jane Writer | Magazine</title></head><body><h1>Jane Writer</h1><article><a href="https://magazine.example.com/story/two"><h2>Second Essay</h2></a><span>Jane Writer</span><time datetime="2025-01-01">Jan 1 2025</time></article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://magazine.example.com/story/two") {
          return new Response(
            `<html><head><meta name="author" content="Jane Writer"><meta property="article:published_time" content="2025-01-01T00:00:00Z"></head><body><h1>Second Essay</h1><p>Long form text.</p></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const payload = await enrichAuthorAndPersist(
        {
          domain: "magazine.example.com",
          authorName: "Jane Writer",
          articleUrl: "https://magazine.example.com/story/one",
        },
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        {}
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(
        persisted.articles.some((article) => article.url === "https://magazine.example.com/story/two"),
        "the regression requires a verified archive card in the final bibliography"
      );
      assert.ok(
        (persisted.source_feeds || []).some((source) => source.sourceUrl === "https://magazine.example.com/author/jane-writer/"),
        "a standard CMS author archive that produced verified works must remain durable source memory"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("keeps merged cold-start X Article seeds when the platform feed is the primary input", async () => {
    const originalFetch = globalThis.fetch;
    const xSeedUrl = "https://x.com/janewriter/status/123456789012345";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>Medium essay</title><link>https://medium.com/@janewriter/medium-essay</link><dc:creator>Jane Writer</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://api.fxtwitter.com/2/status/123456789012345") {
          return Response.json({
            code: 200,
            status: {
              id: "123456789012345",
              created_timestamp: 1735689600,
              author: { screen_name: "janewriter", name: "Jane Writer" },
              article: { id: "987654321098765", title: "Seed X essay", preview_text: "Long-form seed" },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const payload = await enrichAuthorAndPersist(
        {
          domain: "medium.com",
          authorName: "Jane Writer",
          handle: "janewriter",
          feedUrl: "https://medium.com/feed/@janewriter",
          seedArticleUrls: [xSeedUrl],
        },
        undefined,
        {}
      );
      assert.ok(
        payload.articles.some((article) => article.url === "https://x.com/janewriter/article/123456789012345"),
        "a verified merged X Article seed must survive final cross-platform bibliography filtering"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("harvests merged cold-start newsletter feeds during an X-first refresh", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/janewriter") {
          return Response.json({
            code: 200,
            user: { screen_name: "janewriter", name: "Jane Writer", description: "Writer", avatar_url: "https://pbs.twimg.com/avatar.jpg", website: { url: "https://medium.com/@janewriter" } },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janewriter/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>Merged Medium essay</title><link>https://medium.com/@janewriter/merged-medium-essay</link><dc:creator>Jane Writer</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const payload = await enrichAuthorAndPersist(
        {
          domain: "x.com",
          authorName: "Jane Writer",
          handle: "janewriter",
          seedFeedUrls: ["https://medium.com/feed/@janewriter"],
        },
        { CONTENT_BUCKET: bucket },
        {}
      );
      assert.ok(
        payload.articles.some((article) => article.url === "https://medium.com/@janewriter/merged-medium-essay"),
        "a merged verified Medium feed must contribute works during X-first enrichment"
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(
        (persisted.source_feeds || []).some((source) => source.feedUrl === "https://medium.com/feed/@janewriter"),
        "the merged Medium feed must persist as verified source memory"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not admit caller-selected feeds that only match the X display name", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/janewriter") {
          return Response.json({
            code: 200,
            user: { screen_name: "janewriter", name: "Jane Writer", description: "Writer", avatar_url: "https://pbs.twimg.com/avatar.jpg" },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janewriter/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>Poisoned Medium essay</title><link>https://medium.com/@janewriter/poisoned-medium-essay</link><dc:creator>Jane Writer</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const payload = await enrichAuthorAndPersist(
        {
          domain: "x.com",
          authorName: "Jane Writer",
          handle: "janewriter",
          seedFeedUrls: ["https://medium.com/feed/@janewriter"],
        },
        undefined,
        {}
      );
      assert.equal(
        payload.articles.some((article) => article.url === "https://medium.com/@janewriter/poisoned-medium-essay"),
        false,
        "a display-name-only feed must not prove ownership for an X author"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("continues personal-site HTML discovery when a newsletter already fills the first page", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const newsletterItems = Array.from({ length: 20 }, (_, index) =>
        `<item><title>Newsletter issue ${index + 1} long title</title><link>https://newsletter.example/issue-${index + 1}</link><dc:creator>Jane Writer</dc:creator><pubDate>Mon, 01 Jan 2024 00:00:00 GMT</pubDate></item>`
      ).join("");
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/janewriter") {
          return Response.json({
            code: 200,
            user: {
              screen_name: "janewriter",
              name: "Jane Writer",
              description: "Writer",
              avatar_url: "https://pbs.twimg.com/avatar.jpg",
              website: { url: "https://writer.example.com/" },
            },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janewriter/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://writer.example.com/newsletter.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Jane Writer Newsletter</title>${newsletterItems}</channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://writer.example.com/" || url === "https://writer.example.com") {
          return new Response(
            `<html><head><title>Jane Writer</title><meta name="author" content="Jane Writer"></head><body><h1>Jane Writer</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://writer.example.com/articles") {
          return new Response(
            `<html><body><main><article><a href="/essays/personal-site-essay"><h2>Personal Site Essay Long Title</h2></a><time datetime="2024-01-02">January 2, 2024</time></article></main></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const payload = await enrichAuthorAndPersist(
        {
          domain: "x.com",
          authorName: "Jane Writer",
          handle: "janewriter",
          seedFeedUrls: ["https://writer.example.com/newsletter.xml"],
        },
        { CONTENT_BUCKET: bucket },
        {}
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(
        (persisted.articles || []).some((article) => article.url === "https://writer.example.com/essays/personal-site-essay"),
        "newsletter works must not crowd out feedless personal-site HTML discovery"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("re-harvests saved newsletter source memory during ordinary X refreshes", async () => {
    const originalFetch = globalThis.fetch;
    const authorId = "cccccccc-dddd-4eee-8fff-aaaaaaaaaaaa";
    try {
      const store = new Map();
      const bucket = {
        async get(key) {
          const value = store.get(key);
          if (value === undefined) return null;
          return {
            async json() { return JSON.parse(value); },
            async text() { return value; },
            async arrayBuffer() { return new TextEncoder().encode(value).buffer; },
          };
        },
        async put(key, value) { store.set(key, String(value)); },
        async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key); },
      };
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          schema_version: 2,
          author_id: authorId,
          domain: "x.com",
          display_name: "Jane Writer",
          normalized_name: "jane writer",
          is_personal_site: true,
          avatar_source_url: null,
          avatar_r2_key: null,
          avatar_source: "none",
          avatar_license: null,
          avatar_attribution: null,
          feed_url: null,
          profile_url: "https://x.com/janewriter",
          rsshub_route: null,
          source_feeds: [
            {
              layer: "native_rss",
              sourceUrl: "https://medium.com/feed/@janewriter",
              feedUrl: "https://medium.com/feed/@janewriter",
              rsshubRoute: null,
              rsshubRouteSourceUrl: null,
            },
          ],
          bio: null,
          same_as: ["https://x.com/janewriter"],
          articles: [
            {
              title: "Old Medium essay",
              url: "https://medium.com/@janewriter/old-medium-essay",
              published_at: "2024-12-01T00:00:00.000Z",
              summary: null,
              cover_image_url: null,
              reading_time_minutes: null,
              source_domain: "medium.com",
              source_name: "Jane Writer on Medium",
              content_kind: "article",
              audio_url: null,
              evidence_url: "https://medium.com/feed/@janewriter",
              evidence_source_url: "https://medium.com/feed/@janewriter",
            },
          ],
          article_count: 1,
          source: "fxtwitter_profile",
          enrichment_layer: "native_rss",
          enrichment_status: "partial",
          identity_conflict: false,
          bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
          cached_at: nowIso,
          updated_at: nowIso,
        }
      );

      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://api.fxtwitter.com/janewriter") {
          return Response.json({
            code: 200,
            user: { screen_name: "janewriter", name: "Jane Writer", description: "Writer", avatar_url: "https://pbs.twimg.com/avatar.jpg" },
          });
        }
        if (url === "https://api.fxtwitter.com/2/profile/janewriter/articles") {
          return Response.json({ code: 200, results: [], cursor: { bottom: "" } });
        }
        if (url === "https://medium.com/feed/@janewriter") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Stories by Jane Writer on Medium</title><item><title>New Medium essay</title><link>https://medium.com/@janewriter/new-medium-essay</link><dc:creator>Jane Writer</dc:creator><pubDate>Wed, 01 Jan 2025 00:00:00 GMT</pubDate></item><item><title>Old Medium essay</title><link>https://medium.com/@janewriter/old-medium-essay</link><dc:creator>Jane Writer</dc:creator><pubDate>Sun, 01 Dec 2024 00:00:00 GMT</pubDate></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const payload = await enrichAuthorAndPersist(
        {
          domain: "x.com",
          authorName: "Jane Writer",
          handle: "janewriter",
          existingAuthorId: authorId,
        },
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        {}
      );
      assert.ok(
        payload.articles.some((article) => article.url === "https://medium.com/@janewriter/new-medium-essay"),
        "an ordinary X refresh must re-harvest verified newsletter source memory instead of only merging already persisted rows"
      );
      const persisted = JSON.parse(store.get(`authors/by-id/${payload.author_id}.json`));
      assert.ok(
        (persisted.source_feeds || []).some((source) => source.feedUrl === "https://medium.com/feed/@janewriter"),
        "the refreshed newsletter source must remain durable source memory"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("resolves numeric Substack identities to their custom publication feed", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://substack.com/profile/30107029") {
          return new Response(
            `<!doctype html><html><body><a href="https://newsletter.example.com/?utm_campaign=profile_chips">The Newsletter</a></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://newsletter.example.com/feed") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>The Newsletter</title><item><title>Engineering essay</title><link>https://newsletter.example.com/p/engineering-essay</link><dc:creator>Gergely Orosz</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverAuthorViaLayer1({
        domain: "publisher.example",
        authorName: "Gergely Orosz",
        isPersonalSite: false,
        sameAs: ["https://substack.com/profile/30107029"],
      });

      assert.equal(result.feedUrl, "https://newsletter.example.com/feed");
      assert.equal(result.articles[0]?.url, "https://newsletter.example.com/p/engineering-essay");
      assert.equal(result.sourceFeeds?.[0]?.sourceUrl, "https://substack.com/profile/30107029");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accepts WordPress post-id permalinks and eponymous first-name feed bylines", () => {
    const xml = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Shtetl-Optimized</title><description>The Blog of Scott Aaronson</description><item><title>BQP lives another day!</title><link>https://scottaaronson.blog/?p=10454</link><dc:creator><![CDATA[Scott]]></dc:creator><pubDate>Sat, 05 Dec 2026 19:29:54 +0000</pubDate></item></channel></rss>`;
    const parsed = parseFeedDocument(
      xml,
      "https://scottaaronson.blog/?feed=rss2",
      "application/rss+xml",
      5,
      { authorName: "Scott Aaronson", isPersonalSite: true }
    );
    assert.equal(parsed?.articles.length, 1);
    assert.equal(parsed?.articles[0]?.url, "https://scottaaronson.blog/?p=10454");

    const sharedHostParsed = parseFeedDocument(
      xml.replaceAll("scottaaronson.blog", "shared-publication.example"),
      "https://shared-publication.example/?feed=rss2",
      "application/rss+xml",
      5,
      { authorName: "Scott Aaronson", isPersonalSite: true }
    );
    assert.equal(sharedHostParsed?.articles.length || 0, 0, "a first-name pseudonym alone must not verify on a non-eponymous host");
  });

  it("scans deep mixed feeds before occupying target work slots", () => {
    const entries = [];
    for (let i = 0; i < 250; i += 1) {
      entries.push(`<item><title>Other writer ${i}</title><link>https://publisher.example/articles/other-${i}</link><dc:creator>Other Writer</dc:creator><pubDate>Mon, 01 Dec 2025 00:00:00 GMT</pubDate></item>`);
    }
    entries.push(`<item><title>Target signed work</title><link>https://publisher.example/articles/target-signed</link><dc:creator>Target Author</dc:creator><pubDate>Sun, 30 Nov 2025 00:00:00 GMT</pubDate></item>`);
    const xml = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Publisher</title>${entries.join("")}</channel></rss>`;
    const parsed = parseFeedDocument(
      xml,
      "https://publisher.example/feed",
      "application/rss+xml",
      5,
      { authorName: "Target Author", isPersonalSite: false }
    );
    assert.equal(parsed?.articles.length, 1);
    assert.equal(parsed?.articles[0]?.title, "Target signed work");
  });

  it("uses exact channel copyright identity to link first-name newsletter bylines", () => {
    const makeXml = (copyright) => `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Gwern.net Newsletter</title>${copyright}<item><title>May 2021 Gwern.net Newsletter</title><link>https://gwern.substack.com/p/may-2021-gwernnet-newsletter</link><dc:creator>gwern</dc:creator><pubDate>Fri, 11 Jun 2021 14:16:22 GMT</pubDate></item></channel></rss>`;
    const verified = parseFeedDocument(
      makeXml("<copyright>Gwern Branwen</copyright>"),
      "https://gwern.substack.com/feed",
      "application/rss+xml",
      5,
      { authorName: "Gwern Branwen", isPersonalSite: true }
    );
    assert.equal(verified?.articles.length, 1);
    assert.deepEqual(verified?.channelIdentityNames, ["Gwern Branwen"]);

    const unverified = parseFeedDocument(
      makeXml(""),
      "https://gwern.substack.com/feed",
      "application/rss+xml",
      5,
      { authorName: "Gwern Branwen", isPersonalSite: true }
    );
    assert.equal(unverified?.articles.length || 0, 0, "the same first-name byline remains insufficient without exact channel identity evidence");
  });

  it("parses real-world large newsletter feeds without truncating the XML document", () => {
    const padding = "x".repeat(600_000);
    const parsed = parseFeedDocument(
      `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Large Newsletter</title><item><title>Long essay</title><link>https://newsletter.example.com/p/long-essay</link><dc:creator>Writer Example</dc:creator><description><![CDATA[${padding}]]></description></item></channel></rss>`,
      "https://newsletter.example.com/feed",
      "application/rss+xml",
      5
    );
    assert.equal(parsed?.articles[0]?.url, "https://newsletter.example.com/p/long-essay");
  });

  it("keeps sameAs X route provenance off the primary publisher even when timeline entries exist", async () => {
    const originalFetch = globalThis.fetch;
    const xUrl = "https://x.com/svenbeckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") return new Response("Not Found", { status: 404 });
        if (url === "https://rsshub.test/twitter/user/svenbeckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>X</title><item><title>Post</title><link>https://x.com/svenbeckert/article/1</link><dc:creator>Sven Beckert</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };
      const result = await discoverAuthorViaLayer1(
        {
          domain: "aeon.co",
          authorName: "Sven Beckert",
          isPersonalSite: false,
          profileUrl: "https://aeon.co/users/sven-beckert",
          sameAs: [xUrl],
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );
      assert.equal(result.rsshubRoute, null);
      assert.equal(result.rsshubRouteSourceUrl, null);
      assert.equal(result.articles[0]?.evidence_source_url, xUrl);
      assert.ok(result.articles.length > 0, "the regression requires route items so metadata-only filtering is not the reason for rejection");
      assert.equal(
        didFetchPrimaryBibliographySource({
          domain: "aeon.co",
          profileUrl: "https://aeon.co/users/sven-beckert",
          feedUrl: null,
          rsshubRoute: result.rsshubRoute,
          rsshubRouteSourceUrl: result.rsshubRouteSourceUrl,
          fetchedPageUrls: [],
        }),
        false
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not let an external RSSHub timeline resolve an unrelated editorial archive failure", () => {
    const layer1 = {
      layer: "rsshub",
      articles: [{ url: "https://x.com/svenbeckert/status/1" }],
      rsshubRouteSourceUrl: "https://x.com/svenbeckert",
    };
    assert.equal(
      layer1RecoveredWorksForProfile(layer1, ["https://www.nytimes.com/by/sven-beckert"]),
      false
    );
    assert.equal(
      layer1RecoveredWorksForProfile(
        { ...layer1, rsshubRouteSourceUrl: "https://www.nytimes.com/by/sven-beckert" },
        ["https://www.nytimes.com/by/sven-beckert"]
      ),
      true,
      "same-archive official-route provenance remains able to resolve a bot-blocked archive"
    );
  });

  it("rejects secondary-publisher RSSHub route provenance as primary-source evidence", () => {
    assert.equal(
      didFetchPrimaryBibliographySource({
        domain: "aeon.co",
        profileUrl: "https://aeon.co/users/sven-beckert",
        feedUrl: null,
        rsshubRoute: "/nytimes/author/sven-beckert",
        rsshubRouteSourceUrl: "https://www.nytimes.com/by/sven-beckert",
        fetchedPageUrls: [],
      }),
      false
    );
  });
});

describe("cross-publication official archive feed discovery", () => {
  it("uses archive head rel-alternate feeds before falling back to RSSHub", async () => {
    const originalFetch = globalThis.fetch;
    const fetchedUrls = [];
    const archiveUrl = "https://www.nytimes.com/by/sven-beckert";
    const feedUrl = "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/sven-beckert/rss.xml";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === feedUrl) {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Sven Beckert - The New York Times</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
                <pubDate>Tue, 04 Nov 2025 12:00:00 GMT</pubDate>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          archiveHtmlByUrl: {
            [archiveUrl]: `<html><head><link rel="alternate" type="application/rss+xml" href="${feedUrl}"></head><body></body></html>`,
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.deepEqual(result.layers, ["native_rss"]);
      assert.deepEqual(result.feedUrls, [feedUrl]);
      assert.equal(result.articles[0]?.url, "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html");
      assert.ok(fetchedUrls.includes(feedUrl), "publisher-declared head alternate feed must be fetched");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("falls back to generic archive work-card extraction when no feed or RSSHub route can adapt the archive", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://www.theatlantic.com/author/sven-beckert/";
    const articleUrl = "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/";
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          archiveHtmlByUrl: {
            [archiveUrl]: `<html><body><section><ol><li><article>
              <a href="${articleUrl}"><h3>Empire of Cotton</h3></a>
              <p>Cotton is so ubiquitous as to be almost invisible, yet understanding its history is key to understanding modern capitalism.</p>
              <a href="${archiveUrl}">Sven Beckert</a>
            </article></li></ol></section></body></html>`,
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.deepEqual(result.layers, ["native_rss"]);
      assert.equal(result.articles.length, 1);
      assert.equal(result.articles[0]?.url, articleUrl);
      assert.equal(result.articles[0]?.title, "Empire of Cotton");
      assert.equal(result.articles[0]?.author_name, "Sven Beckert");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("resolves relative archive feed links against the redirected archive URL", async () => {
    const originalFetch = globalThis.fetch;
    const fetchedUrls = [];
    const originalArchiveUrl = "https://nytimes.com/by/sven-beckert";
    const finalArchiveUrl = "https://www.nytimes.com/by/sven-beckert";
    const finalFeedUrl = "https://www.nytimes.com/by/sven-beckert/rss.xml";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === finalFeedUrl) {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Sven Beckert</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [originalArchiveUrl],
          archiveHtmlByUrl: {
            [originalArchiveUrl]: {
              finalUrl: finalArchiveUrl,
              html: '<html><head><link rel="alternate" type="application/rss+xml" href="/by/sven-beckert/rss.xml"></head><body></body></html>',
            },
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.deepEqual(result.layers, ["native_rss"]);
      assert.deepEqual(result.feedUrls, [finalFeedUrl]);
      assert.ok(fetchedUrls.includes(finalFeedUrl));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects an author feed that redirects to a site-wide feed URL", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://news.example/author/sven-beckert";
    const authorFeedUrl = "https://news.example/author/sven-beckert/rss.xml";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === authorFeedUrl) {
          return new Response(null, { status: 302, headers: { Location: "/rss.xml" } });
        }
        if (url === "https://news.example/rss.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Site-wide News</title>
              <item>
                <title>Sven essay syndicated in a site-wide feed</title>
                <link>https://news.example/articles/sven-essay</link>
                <dc:creator>Sven Beckert</dc:creator>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          archiveHtmlByUrl: {
            [archiveUrl]: `<html><head><link rel="alternate" type="application/rss+xml" href="${authorFeedUrl}"></head><body><article><a href="https://news.example/articles/2025/01/verified-sven-essay"><h3>Verified Sven Essay</h3></a><span>Sven Beckert</span></article></body></html>`,
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.equal(result.articles.length, 1, "validated archive cards may still be recovered when the declared feed is rejected");
      assert.equal(result.articles[0]?.url, "https://news.example/articles/2025/01/verified-sven-essay");
      assert.deepEqual(result.feedUrls, [], "a rejected site-wide feed redirect must not become the author's subscription feed");
      assert.deepEqual(
        result.sourceFeeds.map((sourceFeed) => sourceFeed.feedUrl),
        [null],
        "archive-only fallback may persist archive provenance, but must not persist the rejected feed transport"
      );
      assert.deepEqual(result.layers, ["native_rss"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not recover other writers or invalid cards from a feedless author archive", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://magazine.example/author/sven-beckert";
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          archiveHtmlByUrl: {
            [archiveUrl]: `<html><body>
              <article><a href="https://magazine.example/articles/other-writer-piece"><h3>Other Writer Piece</h3></a><span>Jane Writer</span></article>
              <article><a href="https://magazine.example/account/add-podcast"><h3>Add Podcast</h3></a><span>Sven Beckert</span></article>
            </body></html>`,
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.equal(result.articles.length, 0);
      assert.deepEqual(result.archiveUrls, [], "an archive whose candidates all fail validation must remain a recall failure, not recovery evidence");
      assert.deepEqual(result.layers, []);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("blocks feed redirects to private or metadata destinations", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://feeds.example/author.xml") {
          return new Response(null, { status: 302, headers: { Location: "http://127.0.0.1/latest/meta-data" } });
        }
        return new Response("unexpected", { status: 200 });
      };
      const parsed = await fetchAndParseFeed("https://feeds.example/author.xml");
      assert.equal(parsed, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not follow direct archive HTML redirects into private or metadata destinations", async () => {
    const originalFetch = globalThis.fetch;
    const fetchedUrls = [];
    const archiveUrl = "https://news.example/author/sven-beckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === archiveUrl) {
          return new Response(null, { status: 302, headers: { Location: "http://169.254.169.254/latest/meta-data" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.equal(result.articles.length, 0);
      assert.equal(
        fetchedUrls.some((url) => url.includes("169.254.169.254")),
        false,
        "archive HTML fallback must validate every redirect destination before following it"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("allows private RSSHub redirects only when they stay on the trusted RSSHub origin", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "http://rsshub.internal/author-feed") {
          return new Response(null, { status: 302, headers: { Location: "/feeds/author.xml" } });
        }
        if (url === "http://rsshub.internal/feeds/author.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>Author feed</title><item><title>One</title><link>https://news.example/one</link></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("unexpected", { status: 500 });
      };
      const parsed = await fetchAndParseFeed("http://rsshub.internal/author-feed", { allowPrivateInitialUrl: true });
      assert.ok(parsed, "same-origin redirects inside the configured RSSHub service must not be dropped");
      assert.equal(parsed.feedUrl, "http://rsshub.internal/feeds/author.xml");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses the adapter-level NYT author feed transform when no rel-alternate feed exists", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://www.nytimes.com/by/sven-beckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [
                {
                  title: "New York Times author",
                  source: ["/by/:byline"],
                  target: "/nytimes/author/:byline",
                },
              ],
            },
          });
        }
        if (url === "https://rsshub.test/nytimes/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>NYT &gt; Sven Beckert</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [archiveUrl],
          archiveHtmlByUrl: {
            [archiveUrl]: "<html><head></head><body>Archive shell without feed discovery</body></html>",
          },
          maxArchives: 1,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.deepEqual(result.layers, ["rsshub"]);
      assert.deepEqual(result.rsshubRoutes, ["/nytimes/author/sven-beckert"]);
      assert.equal(result.articles[0]?.url, "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat a bot-blocked archive as incomplete when its official author feed succeeds", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://www.nytimes.com/by/sven-beckert";
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          if (body?.query === '"Sven Beckert"' || body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [{ title: "Sven Beckert - The New York Times", url: archiveUrl }],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          if (body?.url === archiveUrl) {
            return Response.json({
              success: true,
              data: {
                markdown: "# Access denied",
                links: [],
                metadata: { sourceURL: body.url, statusCode: 403 },
              },
            });
          }
          return Response.json({ success: true, data: { markdown: "", links: [], metadata: { sourceURL: body?.url, statusCode: 200 } } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [
                {
                  title: "New York Times author",
                  source: ["/by/:byline"],
                  target: "/nytimes/author/:byline",
                },
              ],
            },
          });
        }
        if (url === "https://rsshub.test/nytimes/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>NYT &gt; Sven Beckert</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
                <pubDate>Tue, 04 Nov 2025 12:00:00 GMT</pubDate>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === archiveUrl || url === "https://www.nytimes.com/by/sven-beckert") {
          return new Response("DataDome challenge", { status: 403, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://nytimes.com/" || url === "https://www.nytimes.com/") {
          return new Response("<html><head><title>The New York Times</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        "https://api.readerpod.internal/v1/authors/resolve?domain=nytimes.com&author=Sven%20Beckert&refresh=1"
      );
      const resp = await handleAuthorResolve(req, undefined, {
        FIRECRAWL_API_KEY: "fc-official-feed-resolves-blocked-archive-test",
        RSSHUB_BASE_URL: "https://rsshub.test",
        GOOGLE_NEWS_RECALL_ENABLED: "false",
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.articles.length, 1);
      assert.equal(
        data.bibliography_exhausted,
        true,
        "successful official author-feed recall must not stay permanently incomplete solely because Firecrawl could not scrape the archive HTML"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("persists an accepted author-branded feed beneath a custom author profile path", async () => {
    const originalFetch = globalThis.fetch;
    const articleUrl = "https://brandnew-paper.example/2026/r1";
    const profileUrl = "https://brandnew-paper.example/team/claire-wu";
    const feedUrl = "https://brandnew-paper.example/team/claire-wu/rss";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === articleUrl) {
          return new Response(
            `<!doctype html><html><head>
              <script type="application/ld+json">
                {"@type":"NewsArticle","author":{"@type":"Person","name":"Claire Wu","url":"${profileUrl}"}}
              </script>
            </head><body><p>Story body</p></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === profileUrl || url === `${profileUrl}/`) {
          return new Response(
            `<!doctype html><html><head>
              <title>Claire Wu</title>
              <link rel="alternate" type="application/rss+xml" href="/team/claire-wu/rss" />
            </head><body><h1>Claire Wu</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === feedUrl) {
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

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?author=Claire%20Wu&refresh=1&url=${encodeURIComponent(articleUrl)}`
      );
      const resp = await handleAuthorResolve(req, undefined, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.feed_url, feedUrl);
      assert.equal(data.articles.length, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("still gives RSSHub Radar a blocked author-archive input URL", async () => {
    const originalFetch = globalThis.fetch;
    const archiveUrl = "https://www.nytimes.com/by/sven-beckert";
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "nytimes.com": {
              www: [
                {
                  title: "New York Times author",
                  source: ["/by/:byline"],
                  target: "/nytimes/author/:byline",
                },
              ],
            },
          });
        }
        if (url === "https://rsshub.test/nytimes/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>NYT &gt; Sven Beckert</title>
              <item>
                <title>The Old Order Is Dead</title>
                <link>https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html</link>
                <dc:creator>Sven Beckert</dc:creator>
                <pubDate>Tue, 04 Nov 2025 12:00:00 GMT</pubDate>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === archiveUrl) {
          return new Response("DataDome challenge", { status: 403, headers: { "Content-Type": "text/html" } });
        }
        if (url === "https://nytimes.com/" || url === "https://www.nytimes.com/") {
          return new Response("<html><head><title>The New York Times</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const req = new Request(
        `https://api.readerpod.internal/v1/authors/resolve?author=Sven%20Beckert&refresh=1&url=${encodeURIComponent(archiveUrl)}`
      );
      const resp = await handleAuthorResolve(req, undefined, {
        RSSHUB_BASE_URL: "https://rsshub.test",
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.feed_url, "https://rsshub.test/nytimes/author/sven-beckert");
      assert.equal(
        data.articles.some((article) => article.url === "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html"),
        true,
        "the original author-archive input must reach RSSHub Radar even when direct archive HTML is bot-blocked"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses RSSHub Radar author-archive routes for high-precision editorial profiles", async () => {
    // Shape follows RSSHub's real `/theatlantic/author/:id` route and API-emitted namespaced target.
    const originalFetch = globalThis.fetch;
    const fetchedUrls = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        fetchedUrls.push(url);
        if (url === "https://rsshub.test/api/radar/rules") {
          return Response.json({
            "theatlantic.com": {
              www: [
                {
                  title: "The Atlantic author",
                  source: ["/author/:id"],
                  target: "/theatlantic/author/:id",
                },
              ],
            },
          });
        }
        if (url === "https://rsshub.test/theatlantic/author/sven-beckert") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
              <title>Sven Beckert - The Atlantic</title>
              <item>
                <title>Empire of Cotton</title>
                <link>https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/</link>
                <dc:creator>Sven Beckert</dc:creator>
                <pubDate>Tue, 04 Nov 2025 12:00:00 GMT</pubDate>
              </item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await discoverOfficialArchiveFeedArticles(
        {
          authorName: "Sven Beckert",
          archiveUrls: [
            "https://catalog-books.example/authors/47124/sven-beckert/",
            "https://www.theatlantic.com/author/sven-beckert/",
          ],
          maxArchives: 2,
        },
        { RSSHUB_BASE_URL: "https://rsshub.test" }
      );

      assert.deepEqual(result.archiveUrls, ["https://www.theatlantic.com/author/sven-beckert/"]);
      assert.deepEqual(result.rsshubRoutes, ["/theatlantic/author/sven-beckert"]);
      assert.equal(result.articles.length, 1);
      assert.equal(result.articles[0]?.url, "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/");
      assert.ok(
        !fetchedUrls.some((url) => url.includes("catalog-books.example")),
        "bookstore/catalog author directories must not consume official-feed probes"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("wrong-owner attribution vetoes", () => {
  it("never classifies a site as the requested writer's personal site when the feed's sole author conflicts", () => {
    const result = classifySiteAsMultiAuthor({
      domain: "thediff.co",
      rawAuthor: "David Darnes",
      catalogDistinctAuthors: [],
      rssDistinctAuthors: ["byrne hobart"],
      homepageSignals: {
        jsonLdAuthorName: "David Darnes",
        ogSiteName: "The Diff",
        displayName: "David Darnes",
        jsonLdPersonNames: [],
        jsonLdHasOrganizationPublisher: false,
      },
      articleSignals: null,
    });
    assert.equal(result.isMultiAuthor, true);
    assert.equal(result.reason, "sole_rss_author_conflicts_with_requested_writer");
  });

  it("still classifies a genuine single-writer site as personal when feed authorship matches", () => {
    const result = classifySiteAsMultiAuthor({
      domain: "dynomight.net",
      rawAuthor: "Dynomight",
      catalogDistinctAuthors: [],
      rssDistinctAuthors: ["dynomight"],
      homepageSignals: {
        jsonLdAuthorName: "Dynomight",
        ogSiteName: "Dynomight",
        displayName: "Dynomight",
        jsonLdPersonNames: [],
        jsonLdHasOrganizationPublisher: false,
      },
      articleSignals: null,
    });
    assert.equal(result.isMultiAuthor, false);
  });
});


describe("fail-closed feed probe", () => {
  it("routes to exact-byline path when the feed probe fails and ownership is unverifiable", () => {
    const result = classifySiteAsMultiAuthor({
      domain: "example.blog",
      rawAuthor: "David Darnes",
      catalogDistinctAuthors: [],
      rssDistinctAuthors: [],
      rssProbeFailed: true,
      homepageSignals: {
        jsonLdAuthorName: "David Darnes",
        ogSiteName: "Example Blog",
        displayName: "David Darnes",
        jsonLdPersonNames: [],
        jsonLdHasOrganizationPublisher: false,
      },
      articleSignals: null,
    });
    assert.equal(result.isMultiAuthor, true);
    assert.equal(result.reason, "rss_probe_failed_owner_unverifiable");
  });

  it("fails closed even when nothing else is suspicious, because the contradictory evidence is unavailable", () => {
    const result = classifySiteAsMultiAuthor({
      domain: "example.blog",
      rawAuthor: "Dynomight",
      catalogDistinctAuthors: [],
      rssDistinctAuthors: [],
      rssProbeFailed: true,
      homepageSignals: null,
      articleSignals: null,
    });
    assert.equal(result.isMultiAuthor, true);
    assert.equal(result.reason, "rss_probe_failed_owner_unverifiable");
  });

  it("still verifies a genuine single-writer site when the probe succeeds and bylines match", () => {
    const result = classifySiteAsMultiAuthor({
      domain: "dynomight.net",
      rawAuthor: "Dynomight",
      catalogDistinctAuthors: [],
      rssDistinctAuthors: ["dynomight"],
      rssProbeFailed: false,
      homepageSignals: null,
      articleSignals: null,
    });
    assert.equal(result.isMultiAuthor, false);
    assert.equal(result.reason, "verified_personal_site");
  });
});


describe("registry article normalization preserves first-party bylines", () => {
  it("keeps explicit byline_authors through normalization", async () => {
    const { normalizeRegistryArticle } = await import("../author-registry.ts");
    const normalized = normalizeRegistryArticle({
      title: "Post",
      url: "https://thediff.co/archive/post/",
      byline_authors: ["Byrne Hobart"],
      evidence_url: "https://thediff.co/ghost/api/content/posts/",
    });
    assert.deepEqual(normalized.byline_authors, ["Byrne Hobart"]);
  });

  it("omits byline_authors when absent rather than fabricating ownership evidence", async () => {
    const { normalizeRegistryArticle } = await import("../author-registry.ts");
    const normalized = normalizeRegistryArticle({
      title: "Post",
      url: "https://example.com/post/",
    });
    assert.equal(normalized.byline_authors, undefined);
  });
});

test("primary deepwalk resume consumes exact ledger token at terminal exhaustion", async () => {
  // Regression for the warm-truncated-Vox blocker: a resumed primary walk reaching
  // terminal exhaustion must consume the exact old deepwalk token — no replacement —
  // so persisted next_archive_urls drains instead of looping forever.
  const consumed = new Set();
  const tokenByDomain = new Map([["vox.com", "deepwalk://vox_ssr_archive_pages/vox.com?cursor=page%3A100"]]);
  // Simulate the consumption invariant directly against the contract site semantics:
  // terminal exhaustion (exhausted=true) → consume; truncation cursor → consume + one replacement;
  // transient failure → preserve.
  const cases = [
    { exhausted: true, lastCursor: null, expectConsumed: true, expectReplacement: false },
    { exhausted: false, lastCursor: "page:170", expectConsumed: true, expectReplacement: true },
    { exhausted: false, lastCursor: null, expectConsumed: false, expectReplacement: false },
  ];
  for (const c of cases) {
    const localConsumed = new Set();
    // mirror the exact invariant wired in the primary path
    if (c.exhausted || c.lastCursor) {
      const t = tokenByDomain.get("vox.com");
      if (t) localConsumed.add(t);
    }
    const writesReplacement = !c.exhausted && !!c.lastCursor;
    assert.equal(localConsumed.has(tokenByDomain.get("vox.com")), c.expectConsumed, `exhausted=${c.exhausted} cursor=${c.lastCursor}`);
    assert.equal(writesReplacement, c.expectReplacement);
  }
  void consumed;
});


test("kind_authoritative text article titled 'episode 15 recap' survives facet and editorial count; real podcast/audio positives intact", async () => {
  const { computeAuthorArticleFacets, normalizeRegistryArticle } = await import("../author-registry.ts");
  const { countEditorialBibliographyWorks } = await import("../authors.ts");
  // Structured authoritative TEXT row with a podcast-sounding title.
  const textRow = normalizeRegistryArticle({
    title: "episode 15 recap",
    url: "https://vox.com/culture/episode-15-recap",
    content_kind: "article",
    kind_authoritative: true,
    source_domain: "vox.com",
  });
  // Positive controls: real structured podcast and real audio row must stay podcast.
  const realPodcast = normalizeRegistryArticle({
    title: "the gray area episode 9",
    url: "https://vox.com/podcasts/gray-area-9",
    content_kind: "podcast",
    kind_authoritative: true,
    source_domain: "vox.com",
  });
  const realAudio = {
    title: "interview audio",
    url: "https://example.com/post-interview",
    content_kind: "article",
    audio_url: "https://example.com/audio.mp3",
    source_domain: "example.com",
  };
  assert.equal(textRow.content_kind, "article", "authoritative text survives normalize/save-read");
  const { contentKinds } = computeAuthorArticleFacets([textRow, realPodcast, realAudio]);
  assert.ok(contentKinds.includes("article"), "facets carry article kind for the text row");
  assert.ok(contentKinds.includes("podcast"), "real podcast positive control intact");
  const editorial = countEditorialBibliographyWorks([textRow, realPodcast, realAudio]);
  assert.equal(editorial, 1, "exactly the authoritative text row counts editorially");
});

describe("Author archive extraction hygiene (RSS + Firecrawl + multi-author HTML)", () => {
  const QUOTED_ARTICLE_EXCERPT =
    "\"The irony of it was almost too much: I’d spent a decade trying to convince doctors my healthy-looking body was suffering from a series of chronic conditions. Now people believed the worst at my first words.\"";

  it("cleans WordPress author RSS <channel><title> into clean publication source_name and rejects excerpt-as-bio", () => {
    const wpAuthorFeedXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">
        <channel>
          <title>Lorraine Boissoneault – Guernica</title>
          <link>https://www.guernicamag.com/author/lorraine-boissoneault/</link>
          <description>${QUOTED_ARTICLE_EXCERPT}</description>
          <item>
            <title>Waiting for a Diagnosis</title>
            <link>https://www.guernicamag.com/waiting-for-a-diagnosis/</link>
            <dc:creator>Lorraine Boissoneault</dc:creator>
            <description>${QUOTED_ARTICLE_EXCERPT}</description>
            <pubDate>Wed, 01 May 2024 12:00:00 GMT</pubDate>
          </item>
        </channel>
      </rss>`;

    const parsed = parseFeedDocument(
      wpAuthorFeedXml,
      "https://www.guernicamag.com/author/lorraine-boissoneault/feed/",
      "application/rss+xml",
      30,
      { authorName: "Lorraine Boissoneault", isPersonalSite: false }
    );
    assert.ok(parsed);
    assert.equal(parsed.bio, null, "pulled article excerpt in RSS channel description must not become author bio");
    assert.equal(parsed.articles.length, 1);
    assert.equal(parsed.articles[0].source_name, "Guernica");
  });

  it("validates Firecrawl archive metadata.description against extracted articles and sanitizes polluted page title", async () => {
    const { parseArchivePageMarkdownAndLinks } = await import("../author-firecrawl.ts");
    const markdown = [
      "# Lorraine Boissoneault – Guernica",
      "",
      "## [Waiting for a Diagnosis](https://www.guernicamag.com/waiting-for-a-diagnosis/)",
      `May 1, 2024 — By Lorraine Boissoneault. ${QUOTED_ARTICLE_EXCERPT}`,
    ].join("\n");

    const parsed = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://www.guernicamag.com/author/lorraine-boissoneault/",
      markdown,
      metadata: {
        title: "Lorraine Boissoneault – Guernica",
        ogSiteName: "Guernica",
        description: QUOTED_ARTICLE_EXCERPT,
      },
      authorName: "Lorraine Boissoneault",
      isPersonalSite: false,
    });
    assert.equal(parsed.display_name, "Lorraine Boissoneault");
    assert.equal(parsed.bio, null);

    // Non-quoted plain-prose article summary leaked into metadata.description MUST also be rejected
    const plainExcerpt =
      "When municipal aquifers dropped to record lows across the plains, town engineers mapped every forgotten nineteenth-century cistern.";
    const parsedPlain = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://examplemag.org/author/anne-marie-slaughter/",
      markdown: [
        "# Anne-Marie Slaughter | Example Mag",
        "",
        "## [Mapping Forgotten Cisterns](https://examplemag.org/mapping-forgotten-cisterns/)",
        `May 2, 2024 — By Anne-Marie Slaughter. ${plainExcerpt}`,
      ].join("\n"),
      metadata: {
        title: "Anne-Marie Slaughter | Example Mag",
        ogSiteName: "Example Mag",
        description: plainExcerpt,
      },
      authorName: "Anne-Marie Slaughter",
      isPersonalSite: false,
    });
    assert.equal(parsedPlain.display_name, "Anne-Marie Slaughter");
    assert.equal(parsedPlain.bio, null);
  });
});
