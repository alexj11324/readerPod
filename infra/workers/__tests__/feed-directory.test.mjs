import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  APPLE_PODCASTS_CACHE_KEY_PREFIX,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  PREFERRED_DIRECTORY_CATEGORIES,
  RSSHUB_POPULAR_ROUTES_CACHE_R2_KEY,
  STARTER_PACK_ACCENT_TOKENS,
  fetchAppleTopPodcasts,
  fetchRssHubPopularRoutes,
  filterDirectoryItems,
  getFeedDirectoryDocument,
  handleFeedDirectoryGet,
  handleFeedResolvePost,
  hydrateStarterPacks,
  normalizeCategorySlug,
  normalizeLanguageCode,
} from "../feed-directory.ts";
import {
  RADAR_CACHE_R2_KEY,
  RSSHUB_CONTAINER_CACHE_SOURCE,
} from "../author-rsshub.ts";

function createMemoryR2(entries = []) {
  const store = new Map(entries);
  return {
    store,
    async get(key) {
      const value = store.get(key);
      if (value === undefined) return null;
      return {
        async json() {
          return typeof value === "string" ? JSON.parse(value) : value;
        },
      };
    },
    async put(key, value) {
      store.set(key, value);
    },
  };
}

describe("Multi-Language Feed Directory (GET /v1/feeds/directory) & Resolver (POST /v1/feeds/resolve)", () => {
  it("GET /v1/feeds/directory supports category=popular + legacy category=trending alias, canonical category order, and honest rsshub_enabled", async () => {
    const doc = getFeedDirectoryDocument();
    assert.equal(doc.contract_version, FEED_DIRECTORY_CONTRACT_VERSION);
    assert.ok(doc.items.length >= 150 && doc.items.length <= 200, `Expected 150-200 items, got ${doc.items.length}`);
    assert.ok(doc.route_builders.length >= 6 && doc.route_builders.length <= 8);

    // Primary category=popular without RSSHUB binding -> rsshub_enabled: false
    const respPopular = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans,en&category=popular&limit=30"),
      {}
    );
    assert.equal(respPopular.status, 200);
    const bodyPopular = await respPopular.json();
    assert.equal(bodyPopular.contract_version, 1);
    assert.equal(bodyPopular.capabilities.rsshub_enabled, false);
    assert.ok(bodyPopular.available_languages.length >= 11);
    assert.deepEqual(
      bodyPopular.available_categories.slice(0, PREFERRED_DIRECTORY_CATEGORIES.length),
      [...PREFERRED_DIRECTORY_CATEGORIES]
    );
    assert.ok(bodyPopular.items.length > 0 && bodyPopular.items.length <= 30);

    for (const item of bodyPopular.items) {
      assert.ok(item.language === "zh-Hans" || item.language === "en");
      assert.ok(item.categories.includes("popular"), `Expected popular category on ${item.id}`);
      assert.equal(item.subscriber_count, null, `subscriber_count must always be null (${item.id})`);
    }

    // sspai-index is present in popular, but NOT artificially pinned at #1
    const sspaiIndex = bodyPopular.items.findIndex((i) => i.id === "sspai-index");
    assert.ok(sspaiIndex > 0, `sspai-index should not be pinned at slot 0 (got index ${sspaiIndex})`);
    const sspai = bodyPopular.items[sspaiIndex];
    assert.equal(sspai.feed_url, "rsshub://sspai/index");
    assert.equal(sspai.fallback_feed_url, "https://sspai.com/feed");

    // Backward-compatible legacy alias: category=trending returns exact same list as category=popular
    assert.equal(normalizeCategorySlug("trending"), "popular");
    assert.equal(normalizeCategorySlug("tech"), "ai-tech");
    assert.equal(normalizeCategorySlug("channels"), "channels-video");
    const respLegacyTrending = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans,en&category=trending&limit=30"),
      {}
    );
    assert.equal(respLegacyTrending.status, 200);
    const bodyLegacyTrending = await respLegacyTrending.json();
    assert.deepEqual(
      bodyLegacyTrending.items.map((i) => i.id),
      bodyPopular.items.map((i) => i.id)
    );

    // With RSSHUB_CONTAINER binding -> rsshub_enabled: true + search query filtering
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };
    const respWithRssHub = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=all&q=sspai"),
      { RSSHUB_CONTAINER: fakeContainer }
    );
    assert.equal(respWithRssHub.status, 200);
    const bodyWithRssHub = await respWithRssHub.json();
    assert.equal(bodyWithRssHub.capabilities.rsshub_enabled, true);
    assert.ok(bodyWithRssHub.items.some((i) => i.id === "sspai-index"));
    assert.ok(bodyWithRssHub.items.some((i) => i.id === "sspai-matrix"));
  });

  it("filterDirectoryItems interleaves multi-language buckets fairly in round-robin order", async () => {
    const doc = getFeedDirectoryDocument();

    const zhEn = filterDirectoryItems(doc.items, {
      langs: ["zh-Hans", "en"],
      category: "popular",
      limit: 10,
    });
    assert.equal(zhEn.length, 10);
    // Strict alternating round-robin across top 6 slots (no single language hogging slots 1-5)
    assert.deepEqual(
      zhEn.slice(0, 6).map((i) => i.language),
      ["zh-Hans", "en", "zh-Hans", "en", "zh-Hans", "en"]
    );

    const enJaZh = filterDirectoryItems(doc.items, {
      langs: ["en", "ja", "zh-Hans"],
      category: "popular",
      limit: 9,
    });
    assert.deepEqual(
      enJaZh.slice(0, 6).map((i) => i.language),
      ["en", "ja", "zh-Hans", "en", "ja", "zh-Hans"]
    );

    // HTTP endpoint preserves the same round-robin fairness
    const resp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en,zh-Hans&category=popular&limit=8"),
      {}
    );
    assert.equal(resp.status, 200);
    const body = await resp.json();
    assert.deepEqual(
      body.items.slice(0, 6).map((i) => i.language),
      ["en", "zh-Hans", "en", "zh-Hans", "en", "zh-Hans"]
    );
  });

  it("fetchAppleTopPodcasts resolves live Apple Charts + iTunes lookup, filters unsafe URLs, caches 6h in R2, and falls back gracefully on upstream errors", async () => {
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT["zh-Hans"], "cn");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT["zh-Hant"], "tw");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT.en, "us");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT.ja, "jp");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT.pt, "br");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT.ar, "sa");

    const bucket = createMemoryR2();
    const fetchedUrls = [];
    const mockFetch = async (input) => {
      const url = String(input);
      fetchedUrls.push(url);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/15/podcasts.json")) {
        return Response.json({
          feed: {
            results: [
              {
                id: "1200361736",
                name: "The Daily",
                artistName: "The New York Times",
                url: "https://podcasts.apple.com/us/podcast/the-daily/id1200361736",
                genres: [{ name: "News" }],
              },
              {
                id: "9999999999",
                name: "Unsafe SSRF Show",
                artistName: "Bad Host",
                url: "https://podcasts.apple.com/us/podcast/bad/id9999999999",
              },
              {
                id: "1516093382",
                name: "Search Engine",
                artistName: "PJ Vogt",
                url: "https://podcasts.apple.com/us/podcast/search-engine/id1516093382",
                genres: [{ name: "Society & Culture" }],
              },
              {
                id: "1600000003",
                name: "Third Chart Show",
                artistName: "Indie Network",
                url: "https://podcasts.apple.com/us/podcast/third/id1600000003",
                genres: [{ name: "Technology" }],
              },
            ],
          },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          resultCount: 4,
          results: [
            {
              collectionId: 1200361736,
              collectionName: "The Daily",
              artistName: "The New York Times",
              feedUrl: "https://feeds.simplecast.com/Sl5CSM3S",
              collectionViewUrl: "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?uo=4",
              primaryGenreName: "Daily News",
            },
            {
              collectionId: 9999999999,
              collectionName: "Unsafe SSRF Show",
              artistName: "Bad Host",
              feedUrl: "http://127.0.0.1:8080/internal-rss.xml",
              collectionViewUrl: "https://podcasts.apple.com/us/podcast/bad/id9999999999",
            },
            {
              collectionId: 1516093382,
              collectionName: "Search Engine",
              artistName: "PJ Vogt",
              feedUrl: "https://feeds.megaphone.fm/search-engine",
              collectionViewUrl: "https://podcasts.apple.com/us/podcast/search-engine/id1516093382?uo=4",
              primaryGenreName: "Society & Culture",
            },
            {
              collectionId: 1600000003,
              collectionName: "Third Chart Show",
              artistName: "Indie Network",
              feedUrl: "https://feeds.example.org/third-chart-show.xml",
              collectionViewUrl: "https://podcasts.apple.com/us/podcast/third/id1600000003?uo=4",
              primaryGenreName: "Technology",
            },
          ],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    // 1. Cold fetch resolves genuine RSS URLs, drops SSRF 127.0.0.1 URL, writes 6h R2 cache
    const liveItems = await fetchAppleTopPodcasts({ CONTENT_BUCKET: bucket }, ["us"], mockFetch);
    assert.equal(liveItems.length, 3);
    assert.equal(liveItems[0].id, "apple-podcast-us-1200361736");
    assert.equal(liveItems[0].feed_url, "https://feeds.simplecast.com/Sl5CSM3S");
    assert.equal(liveItems[0].origin_source, "apple_podcasts_top");
    assert.equal(liveItems[0].subscriber_count, null);
    assert.deepEqual(liveItems[0].categories, ["podcasts", "popular"]);
    assert.deepEqual(liveItems[1].categories, ["podcasts", "popular"]);
    assert.deepEqual(liveItems[2].categories, ["podcasts"]);
    assert.equal(
      liveItems.some((i) => i.feed_url.includes("127.0.0.1")),
      false,
      "Unsafe private feedUrl must be stripped by isSafePublicHttpUrl"
    );
    assert.ok(bucket.store.has(`${APPLE_PODCASTS_CACHE_KEY_PREFIX}us.json`));
    assert.equal(fetchedUrls.length, 2);

    // 2. Warm 6h R2 cache serves category=podcasts AND injects top 2 into category=popular with ZERO network calls
    const failingFetch = async () => {
      throw new Error("Should not hit network while R2 cache is warm");
    };
    const podcastsResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=podcasts&limit=30"),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: failingFetch }
    );
    assert.equal(podcastsResp.status, 200);
    const podcastsBody = await podcastsResp.json();
    assert.ok(podcastsBody.items.some((i) => i.id === "apple-podcast-us-1200361736"));
    assert.ok(podcastsBody.items.some((i) => i.id === "apple-podcast-us-1600000003"));
    assert.ok(podcastsBody.items.some((i) => i.id === "acquired-podcast"));

    const popularResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: failingFetch }
    );
    assert.equal(popularResp.status, 200);
    const popularBody = await popularResp.json();
    assert.ok(popularBody.items.some((i) => i.id === "apple-podcast-us-1200361736"));
    assert.ok(popularBody.items.some((i) => i.id === "apple-podcast-us-1516093382"));
    assert.equal(
      popularBody.items.some((i) => i.id === "apple-podcast-us-1600000003"),
      false,
      "Only top 2 live Apple Podcasts should be injected into popular"
    );

    // 3. Upstream failure / timeout falls back cleanly to bundled curated podcasts without failing
    const errorFetch = async () => new Response("Upstream 503", { status: 503 });
    const fallbackResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en,zh-Hans&category=podcasts&limit=20"),
      {},
      { fetchImpl: errorFetch }
    );
    assert.equal(fallbackResp.status, 200);
    const fallbackBody = await fallbackResp.json();
    assert.ok(fallbackBody.items.some((i) => i.id === "acquired-podcast"));
    assert.ok(fallbackBody.items.some((i) => i.id === "storyfm-podcast"));
  });

  it("fetchRssHubPopularRoutes caches live RSSHub catalog for 24h in R2 and skips config-gated routes", async () => {
    const bucket = createMemoryR2();
    let containerCalls = 0;
    const mockContainer = {
      idFromName: () => ({}),
      get: () => ({
        fetch: async (req) => {
          containerCalls += 1;
          const url = new URL(req.url);
          if (url.pathname === "/api/category/popular") {
            return Response.json({
              hackernews: {
                name: "Hacker News",
                url: "news.ycombinator.com",
                lang: "en",
                categories: ["programming", "popular"],
                routes: {
                  "/best": {
                    name: "Best Links",
                    example: "/hackernews/best",
                    description: "Top voted stories on Hacker News",
                    features: { requireConfig: false },
                  },
                },
              },
              gated: {
                name: "Private API",
                url: "private.example.com",
                lang: "en",
                routes: {
                  "/secret": {
                    name: "Secret",
                    example: "/gated/secret",
                    features: { requireConfig: [{ name: "API_TOKEN" }] },
                  },
                },
              },
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      }),
    };

    const first = await fetchRssHubPopularRoutes({
      CONTENT_BUCKET: bucket,
      RSSHUB_CONTAINER: mockContainer,
    });
    assert.equal(containerCalls, 1);
    assert.equal(first.length, 1);
    assert.equal(first[0].feed_url, "rsshub://hackernews/best");
    assert.equal(first[0].origin_source, "rsshub");
    assert.equal(first[0].subscriber_count, null);
    assert.ok(bucket.store.has(RSSHUB_POPULAR_ROUTES_CACHE_R2_KEY));

    // Second call hits 24h R2 cache without waking RssHubContainer
    const second = await fetchRssHubPopularRoutes({
      CONTENT_BUCKET: bucket,
      RSSHUB_CONTAINER: mockContainer,
    });
    assert.equal(containerCalls, 1);
    assert.deepEqual(second, first);
  });

  it("POST /v1/feeds/resolve classifies rsshub://, URLs (native HTML + Radar + protocol), and keywords accurately", async () => {
    // 1. rsshub:// direct
    const rsshubResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://sspai/index" }),
      }),
      {}
    );
    assert.equal(rsshubResp.status, 200);
    const rsshubData = await rsshubResp.json();
    assert.equal(rsshubData.contract_version, 1);
    assert.equal(rsshubData.query_kind, "rsshub");
    assert.equal(rsshubData.candidates[0]?.feed_url, "rsshub://sspai/index");
    assert.equal(rsshubData.candidates[0]?.fallback_feed_url, "https://sspai.com/feed");

    // Disallowed rsshub:// admin path -> 422
    const badRssHub = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://api/namespace" }),
      }),
      {}
    );
    assert.equal(badRssHub.status, 422);

    // 2. URL with HTML <link rel="alternate"> + R2-cached Radar rule
    const bucket = createMemoryR2([
      [
        RADAR_CACHE_R2_KEY,
        {
          base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
          cached_at: Date.now(),
          rules: {
            "blog.example.org": {
              _name: "Example Blog",
              ".": [{ title: "All Posts", source: ["/"], target: "/example-blog/all" }],
            },
          },
        },
      ],
    ]);
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response(
        `<!doctype html><html><head><title>Example Blog</title><link rel="alternate" type="application/rss+xml" href="/feed.xml" /></head><body>Hello</body></html>`,
        { status: 200, headers: { "Content-Type": "text/html" } }
      );
    try {
      const urlResp = await handleFeedResolvePost(
        new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ input: "blog.example.org" }),
        }),
        { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer }
      );
      assert.equal(urlResp.status, 200);
      const urlData = await urlResp.json();
      assert.equal(urlData.query_kind, "url");
      assert.ok(urlData.candidates.some((c) => c.feed_url === "https://blog.example.org/feed.xml" && c.discovered_via === "html_alternate"));
      assert.ok(urlData.candidates.some((c) => c.feed_url === "rsshub://example-blog/all" && c.discovered_via === "rsshub_radar"));
    } finally {
      globalThis.fetch = originalFetch;
    }

    // SSRF URL blocked
    const ssrfResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "http://127.0.0.1:8080/feed" }),
      }),
      {}
    );
    assert.equal(ssrfResp.status, 422);

    // 3. Keyword query surfaces SSOT items & matching route builders
    const kwResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "youtube", langs: ["en"] }),
      }),
      {}
    );
    assert.equal(kwResp.status, 200);
    const kwData = await kwResp.json();
    assert.equal(kwData.query_kind, "keyword");
    assert.ok(kwData.candidates.some((c) => c.feed_url.startsWith("rsshub://youtube/")));
    assert.ok(kwData.route_builders.some((b) => b.id === "youtube-handle"));
  });

  it("normalizes BCP-47 language codes generically (parity with Swift) and fails closed on unknown RSSHub namespace site_url", async () => {
    assert.equal(normalizeLanguageCode("zh-Hans-CN"), "zh-Hans");
    assert.equal(normalizeLanguageCode("zh_CN"), "zh-Hans");
    assert.equal(normalizeLanguageCode("cmn"), "zh-Hans");
    assert.equal(normalizeLanguageCode("cmn-Hant-TW"), "zh-Hant");
    assert.equal(normalizeLanguageCode("zh-Hant-HK"), "zh-Hant");
    assert.equal(normalizeLanguageCode("en-US"), "en");
    assert.equal(normalizeLanguageCode("it-IT"), "it");
    assert.equal(normalizeLanguageCode("nl-NL"), "nl");
    assert.equal(normalizeLanguageCode("all"), "all");
    assert.equal(normalizeLanguageCode("*"), "all");

    const unknownResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://unknown-custom-ns/latest" }),
      }),
      {}
    );
    assert.equal(unknownResp.status, 200);
    const unknownData = await unknownResp.json();
    assert.equal(unknownData.query_kind, "rsshub");
    assert.equal(unknownData.candidates[0]?.site_url, "", "Must fail closed rather than fabricating https://<ns>.com/");
    assert.equal(unknownData.candidates[0]?.site_domain, "unknown-custom-ns");
  });

  it("curated starter_packs enforce SSOT referential integrity, zero fabricated counts, language ordering, and backward-compatible GET /v1/feeds/directory contract", async () => {
    const doc = getFeedDirectoryDocument();
    assert.ok(Array.isArray(doc.starter_packs), "shared/feed-directory-v1.json must define starter_packs");
    assert.ok(
      doc.starter_packs.length >= 6 && doc.starter_packs.length <= 8,
      `Expected 6-8 curated starter packs, got ${doc.starter_packs.length}`
    );

    const requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"];
    const allowedTokens = new Set(STARTER_PACK_ACCENT_TOKENS);
    const itemsById = new Map(doc.items.map((item) => [item.id, item]));
    const seenPackIds = new Set();
    const seenPackSlugs = new Set();

    for (const pack of doc.starter_packs) {
      assert.ok(pack.id && !seenPackIds.has(pack.id), `Duplicate or empty pack id: ${pack.id}`);
      seenPackIds.add(pack.id);
      assert.ok(pack.slug && !seenPackSlugs.has(pack.slug), `Duplicate or empty pack slug: ${pack.slug}`);
      seenPackSlugs.add(pack.slug);
      assert.equal(pack.icon.includes("sparkles"), false, `Pack ${pack.id} must not use sparkles icon`);
      assert.ok(allowedTokens.has(pack.accent_token), `Pack ${pack.id} uses unknown accent_token: ${pack.accent_token}`);
      assert.equal(pack.accent_token.includes("#"), false, `Pack ${pack.id} accent_token must not contain raw hex`);

      for (const loc of requiredLocales) {
        assert.equal(typeof pack.title[loc], "string", `Pack ${pack.id} missing title.${loc}`);
        assert.ok(pack.title[loc].trim().length > 0, `Pack ${pack.id} empty title.${loc}`);
        assert.equal(typeof pack.subtitle[loc], "string", `Pack ${pack.id} missing subtitle.${loc}`);
        assert.ok(pack.subtitle[loc].trim().length > 0, `Pack ${pack.id} empty subtitle.${loc}`);
      }

      assert.ok(Array.isArray(pack.item_ids) && pack.item_ids.length >= 5, `Pack ${pack.id} must reference >= 5 items`);
      const seenItemIds = new Set();
      const seenFeedUrls = new Set();
      const actualLanguages = new Set();

      for (const itemId of pack.item_ids) {
        assert.equal(seenItemIds.has(itemId), false, `Duplicate item_id ${itemId} in pack ${pack.id}`);
        seenItemIds.add(itemId);
        const item = itemsById.get(itemId);
        assert.ok(item, `Dangling item_id '${itemId}' in starter pack '${pack.id}'`);
        assert.equal(item.subscriber_count, null, `Starter pack item '${itemId}' must not fabricate subscriber_count`);
        const urlKey = item.feed_url.toLowerCase();
        assert.equal(seenFeedUrls.has(urlKey), false, `Duplicate feed_url '${item.feed_url}' in pack ${pack.id}`);
        seenFeedUrls.add(urlKey);
        if (item.transport === "rsshub") {
          assert.ok(item.fallback_feed_url, `RSSHub item '${itemId}' in pack ${pack.id} must have direct fallback_feed_url`);
        }
        actualLanguages.add(item.language);
      }

      assert.deepEqual(
        [...new Set(pack.languages)].sort(),
        [...actualLanguages].sort(),
        `Pack ${pack.id} declared languages must match its items' actual languages`
      );
    }

    // Direct hydrateStarterPacks prioritizes matching languages cleanly
    const zhOrdered = hydrateStarterPacks(doc.starter_packs, doc.items, { langs: ["zh-Hans"] });
    assert.equal(zhOrdered.length, doc.starter_packs.length);
    assert.equal(zhOrdered[0].id, "chinese-tech-indie");
    assert.equal(zhOrdered[0].items.length, zhOrdered[0].item_ids.length);

    const koOrdered = hydrateStarterPacks(doc.starter_packs, doc.items, { langs: ["ko"] });
    assert.equal(koOrdered[0].id, "east-asian-tech-engineering");

    // HTTP GET /v1/feeds/directory returns hydrated starter_packs alongside all existing fields
    const respZh = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans&category=popular&limit=20"),
      {}
    );
    assert.equal(respZh.status, 200);
    const bodyZh = await respZh.json();
    assert.equal(bodyZh.contract_version, 1);
    assert.ok(Array.isArray(bodyZh.items));
    assert.ok(Array.isArray(bodyZh.route_builders));
    assert.ok(Array.isArray(bodyZh.starter_packs));
    assert.equal(bodyZh.starter_packs.length, doc.starter_packs.length);
    assert.equal(bodyZh.starter_packs[0].id, "chinese-tech-indie");
    assert.equal(bodyZh.starter_packs[0].items.length, bodyZh.starter_packs[0].item_ids.length);
    for (const pack of bodyZh.starter_packs) {
      assert.equal(pack.items.length, pack.item_ids.length);
      assert.deepEqual(
        pack.items.map((i) => i.id),
        pack.item_ids
      );
    }

    // Query filtering also narrows starter_packs cleanly
    const respQuery = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=all&q=podcast"),
      {}
    );
    assert.equal(respQuery.status, 200);
    const bodyQuery = await respQuery.json();
    assert.ok(bodyQuery.starter_packs.some((p) => p.id === "essential-podcasts"));
  });
});
