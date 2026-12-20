import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  PREFERRED_DIRECTORY_CATEGORIES,
  STARTER_PACK_ACCENT_TOKENS,
  fetchAppleTopPodcasts,
  fetchRssHubPopularRoutes,
  filterDirectoryItems,
  getFeedDirectoryConfig,
  handleFeedDirectoryGet,
  handleFeedDirectoryRefreshPost,
  handleFeedResolvePost,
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
      const raw = typeof value === "string" ? value : JSON.stringify(value);
      return {
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : JSON.stringify(value));
    },
  };
}

function makeLiveSnapshotFixture() {
  const config = getFeedDirectoryConfig();
  const items = [
    // English items (4 ai-tech/engineering + 3 podcasts + 1 writer)
    {
      id: "en-hn-1",
      title: "Systems Engineering Notes",
      subtitle: "Deep dives on kernels and storage",
      feed_url: "https://syseng-pub.example/atom.xml",
      fallback_feed_url: null,
      site_url: "https://syseng-pub.example",
      site_domain: "syseng-pub.example",
      language: "en",
      categories: ["popular", "engineering", "ai-tech", "writers"],
      source_kind: "writer",
      transport: "direct_rss",
      featured_rank: 1,
      rank: 1,
      authority_score: 94.2,
      subscriber_count: 14,
      origin_source: "hn_algolia",
      source_badge: "HN Top",
      provenance_sources: ["discover_authority", "hn_algolia"],
      recent_posts_7d: 4,
      last_published_at: "2026-12-19T16:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "en-ai-2",
      title: "Open Weights Research",
      subtitle: "Post-training and inference optimization",
      feed_url: "https://openweights-pub.example/rss.xml",
      fallback_feed_url: null,
      site_url: "https://openweights-pub.example",
      site_domain: "openweights-pub.example",
      language: "en",
      categories: ["popular", "ai-tech"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 2,
      rank: 2,
      authority_score: 89.5,
      subscriber_count: null,
      origin_source: "lobsters",
      source_badge: "Lobsters",
      provenance_sources: ["lobsters"],
      recent_posts_7d: 2,
      last_published_at: "2026-12-19T08:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "en-ai-3",
      title: "Compilers Weekly",
      subtitle: "LLVM and WebAssembly advances",
      feed_url: "https://compilers-pub.example/feed.xml",
      fallback_feed_url: null,
      site_url: "https://compilers-pub.example",
      site_domain: "compilers-pub.example",
      language: "en",
      categories: ["popular", "ai-tech", "engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 3,
      rank: 3,
      authority_score: 84.0,
      subscriber_count: null,
      origin_source: "discover_authority",
      source_badge: "Discover Verified",
      provenance_sources: ["discover_authority"],
      recent_posts_7d: 3,
      last_published_at: "2026-12-18T12:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "en-pod-1",
      title: "Founders & Systems",
      subtitle: "Tech Network · Technology",
      feed_url: "https://feeds.simplecast.com/founders-systems",
      fallback_feed_url: null,
      site_url: "https://podcasts.apple.com/us/podcast/founders/id101",
      site_domain: "podcasts.apple.com",
      language: "en",
      categories: ["popular", "podcasts", "ai-tech"],
      source_kind: "podcast",
      transport: "direct_rss",
      featured_rank: 4,
      rank: 4,
      authority_score: 81.0,
      subscriber_count: null,
      origin_source: "apple_podcasts_top",
      source_badge: "Apple Podcasts #1",
      provenance_sources: ["apple_podcasts_top"],
      recent_posts_7d: 1,
      last_published_at: "2026-12-18T00:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "en-pod-2",
      title: "Science Frontier Show",
      subtitle: "Lab Audio · Science",
      feed_url: "https://feeds.megaphone.fm/science-frontier",
      fallback_feed_url: null,
      site_url: "https://podcasts.apple.com/us/podcast/science-frontier/id102",
      site_domain: "podcasts.apple.com",
      language: "en",
      categories: ["podcasts", "science"],
      source_kind: "podcast",
      transport: "direct_rss",
      featured_rank: 5,
      rank: 5,
      authority_score: 77.5,
      subscriber_count: null,
      origin_source: "apple_podcasts_top",
      source_badge: "Apple Podcasts #2",
      provenance_sources: ["apple_podcasts_top"],
      recent_posts_7d: 1,
      last_published_at: "2026-12-17T00:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "en-pod-3",
      title: "Global Markets Audio",
      subtitle: "Markets Desk · Business",
      feed_url: "https://feeds.transistor.fm/global-markets",
      fallback_feed_url: null,
      site_url: "https://podcasts.apple.com/us/podcast/global-markets/id103",
      site_domain: "podcasts.apple.com",
      language: "en",
      categories: ["podcasts", "finance"],
      source_kind: "podcast",
      transport: "direct_rss",
      featured_rank: 6,
      rank: 6,
      authority_score: 74.0,
      subscriber_count: null,
      origin_source: "apple_podcasts_top",
      source_badge: "Apple Podcasts #3",
      provenance_sources: ["apple_podcasts_top"],
      recent_posts_7d: 2,
      last_published_at: "2026-12-18T00:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    // zh-Hans items (3 engineering/writers + 1 rsshub channel)
    {
      id: "zh-eng-1",
      title: "独立系统日志",
      subtitle: "分布式系统与数据库实践",
      feed_url: "https://zhsys-pub.example/atom.xml",
      fallback_feed_url: null,
      site_url: "https://zhsys-pub.example",
      site_domain: "zhsys-pub.example",
      language: "zh-Hans",
      categories: ["popular", "engineering", "writers"],
      source_kind: "writer",
      transport: "direct_rss",
      featured_rank: 1,
      rank: 1,
      authority_score: 91.0,
      subscriber_count: null,
      origin_source: "timqian_chinese_indie_blogs",
      source_badge: "Discover Verified",
      provenance_sources: ["discover_authority", "timqian_chinese_indie_blogs"],
      recent_posts_7d: 3,
      last_published_at: "2026-12-19T10:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "zh-eng-2",
      title: "前端工程周刊",
      subtitle: "现代 Web 性能与编译工具链",
      feed_url: "https://zhfe-pub.example/rss.xml",
      fallback_feed_url: null,
      site_url: "https://zhfe-pub.example",
      site_domain: "zhfe-pub.example",
      language: "zh-Hans",
      categories: ["popular", "engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 2,
      rank: 2,
      authority_score: 86.0,
      subscriber_count: null,
      origin_source: "tidings_rss",
      source_badge: null,
      provenance_sources: ["tidings_rss"],
      recent_posts_7d: 2,
      last_published_at: "2026-12-18T10:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "zh-eng-3",
      title: "开源架构实践",
      subtitle: "云原生与基础设施深度拆解",
      feed_url: "https://zhcloud-pub.example/feed.xml",
      fallback_feed_url: null,
      site_url: "https://zhcloud-pub.example",
      site_domain: "zhcloud-pub.example",
      language: "zh-Hans",
      categories: ["popular", "engineering", "ai-tech"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 3,
      rank: 3,
      authority_score: 80.5,
      subscriber_count: null,
      origin_source: "tidings_rss",
      source_badge: null,
      provenance_sources: ["tidings_rss"],
      recent_posts_7d: 1,
      last_published_at: "2026-12-17T10:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    {
      id: "zh-rsshub-1",
      title: "GitHub 每日热榜",
      subtitle: "rsshub://github/trending/daily/any",
      feed_url: "rsshub://github/trending/daily/any",
      fallback_feed_url: null,
      site_url: "https://github.com/",
      site_domain: "github.com",
      language: "zh-Hans",
      categories: ["channels-video", "engineering"],
      source_kind: "channel",
      transport: "rsshub",
      featured_rank: 4,
      rank: 4,
      authority_score: 72.0,
      subscriber_count: null,
      origin_source: "rsshub_popular",
      source_badge: "RSSHub Popular",
      provenance_sources: ["rsshub_popular"],
      recent_posts_7d: null,
      last_published_at: null,
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    // Japanese item
    {
      id: "ja-hatena-1",
      title: "はてなブックマーク IT",
      subtitle: "注目のテクノロジー記事",
      feed_url: "https://b.hatena.ne.jp/hotentry/it.rss",
      fallback_feed_url: null,
      site_url: "https://b.hatena.ne.jp/hotentry/it",
      site_domain: "b.hatena.ne.jp",
      language: "ja",
      categories: ["popular", "ai-tech", "engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 1,
      rank: 1,
      authority_score: 88.0,
      subscriber_count: null,
      origin_source: "hatena_hotentry",
      source_badge: "Hatena IT",
      provenance_sources: ["hatena_hotentry"],
      recent_posts_7d: 12,
      last_published_at: "2026-12-19T22:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
  ];

  const writers = items.filter((i) => i.source_kind === "writer");

  return {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: "2026-12-20T00:00:00.000Z",
    realtime_synced_at: "2026-12-20T00:00:00.000Z",
    registry_synced_at: "2026-12-20T00:00:00.000Z",
    items,
    writers,
    starter_packs: [],
    route_builders: config.route_builders,
  };
}

describe("Live Dynamic Feed Directory (GET /v1/feeds/directory) & Resolver (POST /v1/feeds/resolve)", () => {
  it("GET /v1/feeds/directory enforces strict content-language isolation (#144), serves live provenance fields, writers[], generated_at, and dynamic topic starter_packs", async () => {
    const snapshot = makeLiveSnapshotFixture();
    const bucket = createMemoryR2([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot]]);

    // 1. Single-language EN request -> 100% EN items, 100% EN writers, 100% EN topic starter packs
    const enResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(enResp.status, 200);
    const enBody = await enResp.json();
    assert.equal(enBody.contract_version, FEED_DIRECTORY_CONTRACT_VERSION);
    assert.equal(enBody.capabilities.rsshub_enabled, false);
    assert.equal(enBody.generated_at, "2026-12-20T00:00:00.000Z");
    assert.ok(enBody.items.length > 0);
    assert.ok(enBody.items.every((i) => i.language === "en"), "Single-language EN request must NEVER leak non-EN items");
    assert.equal(enBody.items[0].id, "en-hn-1");
    assert.equal(enBody.items[0].source_badge, "HN Top");
    assert.equal(enBody.items[0].recent_posts_7d, 4);
    assert.equal(enBody.items[0].subscriber_count, 14);
    assert.equal(enBody.items[1].subscriber_count, null);
    assert.ok(Array.isArray(enBody.writers) && enBody.writers.length === 1);
    assert.ok(enBody.writers.every((w) => w.language === "en"), "EN writers must strictly contain EN only");
    assert.ok(enBody.starter_packs.some((p) => p.id === "ai-frontier"));
    assert.ok(enBody.starter_packs.some((p) => p.id === "podcasts"));
    for (const pack of enBody.starter_packs) {
      assert.ok(pack.items.every((i) => i.language === "en"), `Starter pack ${pack.id} leaked foreign language`);
      assert.deepEqual(pack.item_ids, pack.items.map((i) => i.id));
      assert.ok(STARTER_PACK_ACCENT_TOKENS.includes(pack.accent_token));
    }

    // 2. Single-language zh-Hans request -> 100% zh-Hans items, writers, and engineering pack ONLY (podcasts omitted since 0 zh-Hans podcasts!)
    const zhResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(zhResp.status, 200);
    const zhBody = await zhResp.json();
    assert.ok(zhBody.items.length === 3);
    assert.ok(zhBody.items.every((i) => i.language === "zh-Hans"));
    assert.ok(zhBody.writers.every((w) => w.language === "zh-Hans"));
    assert.equal(zhBody.writers[0].id, "zh-eng-1");
    assert.ok(zhBody.starter_packs.some((p) => p.id === "engineering"));
    assert.equal(zhBody.starter_packs.some((p) => p.id === "podcasts"), false, "Must omit podcasts pack for zh-Hans when < 3 live zh-Hans podcasts exist");
    assert.equal(zhBody.starter_packs.some((p) => p.id === "ai-frontier"), false);
    for (const pack of zhBody.starter_packs) {
      assert.ok(pack.items.every((i) => i.language === "zh-Hans"));
    }

    // 3. Explicit legacy alias category=trending matches category=popular identically
    assert.equal(normalizeCategorySlug("trending"), "popular");
    assert.equal(normalizeCategorySlug("tech"), "ai-tech");
    assert.equal(normalizeCategorySlug("channels"), "channels-video");
    const trendingResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans,en&category=trending&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    const popularBiResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans,en&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    const trendingBody = await trendingResp.json();
    const popularBiBody = await popularBiResp.json();
    assert.deepEqual(
      trendingBody.items.map((i) => i.id),
      popularBiBody.items.map((i) => i.id)
    );
    // Bilingual opt-in interleaves zh-Hans and en fairly
    assert.deepEqual(
      popularBiBody.items.slice(0, 4).map((i) => i.language),
      ["zh-Hans", "en", "zh-Hans", "en"]
    );
    assert.ok(
      popularBiBody.available_categories.every((c) => PREFERRED_DIRECTORY_CATEGORIES.includes(c))
    );
  });

  it("GET /v1/feeds/directory cold-starts dynamically from live sources on R2 cache miss (NEVER static hardcoded fallback!) and persists via ctx.waitUntil", async () => {
    const bucket = createMemoryR2();
    const waitUntilPromises = [];
    const mockCtx = {
      waitUntil(promise) {
        waitUntilPromises.push(promise);
      },
    };
    const mockFetch = async (input) => {
      const url = String(input);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: { results: [{ id: "777", name: "Cold Bootstrap Podcast", artistName: "Live Host", url: "https://podcasts.apple.com/us/podcast/cold/id777" }] },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [{ collectionId: 777, collectionName: "Cold Bootstrap Podcast", artistName: "Live Host", feedUrl: "https://feeds.example.org/cold-bootstrap.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const resp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=podcasts"),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: mockFetch, ctx: mockCtx }
    );
    assert.equal(resp.status, 200);
    const body = await resp.json();
    assert.equal(body.items.length, 1);
    assert.equal(body.items[0].title, "Cold Bootstrap Podcast");
    assert.equal(body.items[0].source_badge, "Apple Podcasts #1");
    assert.ok(waitUntilPromises.length >= 1, "Cold bootstrap must persist R2 snapshot via ctx.waitUntil");
    await Promise.all(waitUntilPromises);
    assert.ok(bucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY));

    // When all upstreams are unreachable on cold start, returns honest empty list (ZERO static hardcoded items!)
    const emptyBucket = createMemoryR2();
    const offlineResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: emptyBucket },
      { fetchImpl: async () => new Response("Down", { status: 503 }) }
    );
    assert.equal(offlineResp.status, 200);
    const offlineBody = await offlineResp.json();
    assert.deepEqual(offlineBody.items, [], "Must NEVER fall back to static hardcoded publication lists");
    assert.equal(emptyBucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY), false, "Must not cache empty outage snapshot in R2");
  });

  it("POST /v1/feeds/resolve uses live R2 snapshot + v2-domain-index.json + protocol + Radar + HTML alternate without static JSON", async () => {
    const snapshot = makeLiveSnapshotFixture();
    const bucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot],
      [
        DIRECTORY_DOMAIN_INDEX_R2_KEY,
        {
          schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
          generated_at: "2026-12-20T00:00:00.000Z",
          domains: {
            "indieblog.example.net": "https://indieblog.example.net/feed.xml",
          },
        },
      ],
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

    // 1. Direct rsshub:// resolves cleanly from live snapshot & fails closed on unknown namespace
    const rsshubResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://github/trending/daily/any" }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(rsshubResp.status, 200);
    const rsshubData = await rsshubResp.json();
    assert.equal(rsshubData.query_kind, "rsshub");
    assert.equal(rsshubData.candidates[0]?.discovered_via, "directory_live");

    const badRssHub = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://api/namespace" }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(badRssHub.status, 422);

    const unknownNs = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://unknown-custom-ns/latest" }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    const unknownData = await unknownNs.json();
    assert.equal(unknownData.candidates[0]?.site_url, "", "Must fail closed rather than fabricating https://<ns>.com/");

    // 2. Domain resolution hits v2-domain-index.json with ZERO HTTP calls needed
    const idxResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "indieblog.example.net" }),
      }),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }) }
    );
    assert.equal(idxResp.status, 200);
    const idxData = await idxResp.json();
    assert.equal(idxData.query_kind, "url");
    assert.ok(
      idxData.candidates.some(
        (c) => c.feed_url === "https://indieblog.example.net/feed.xml" && c.discovered_via === "domain_index"
      )
    );

    // 3. URL with HTML <link rel="alternate"> + R2-cached Radar rule
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };
    const urlResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "blog.example.org" }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer },
      {
        fetchImpl: async () =>
          new Response(
            `<!doctype html><html><head><title>Example Blog</title><link rel="alternate" type="application/rss+xml" href="/feed.xml" /></head><body>Hello</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          ),
      }
    );
    assert.equal(urlResp.status, 200);
    const urlData = await urlResp.json();
    assert.ok(urlData.candidates.some((c) => c.feed_url === "https://blog.example.org/feed.xml" && c.discovered_via === "html_alternate"));
    assert.ok(urlData.candidates.some((c) => c.feed_url === "rsshub://example-blog/all" && c.discovered_via === "rsshub_radar"));

    // 4. SSRF blocked
    const ssrfResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "http://127.0.0.1:8080/feed" }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(ssrfResp.status, 422);

    // 5. Keyword search hits live R2 snapshot + domain index + generic route builders
    const kwResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "Compilers", langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(kwResp.status, 200);
    const kwData = await kwResp.json();
    assert.equal(kwData.query_kind, "keyword");
    assert.ok(kwData.candidates.some((c) => c.id === "en-ai-3" && c.discovered_via === "directory_live"));

    const builderKw = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "bluesky", langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    const builderData = await builderKw.json();
    assert.ok(builderData.route_builders.some((b) => b.id === "bluesky-profile"));
  });

  it("handles POST /v1/feeds/directory/refresh, language normalization parity, and fair Apple/RSSHub helpers", async () => {
    assert.equal(normalizeLanguageCode("zh-Hans-CN"), "zh-Hans");
    assert.equal(normalizeLanguageCode("zh_CN"), "zh-Hans");
    assert.equal(normalizeLanguageCode("cmn-Hant-TW"), "zh-Hant");
    assert.equal(normalizeLanguageCode("en-US"), "en");
    assert.equal(normalizeLanguageCode("all"), "all");
    assert.equal(LANGUAGE_TO_APPLE_STOREFRONT["zh-Hans"], "cn");

    const bucket = createMemoryR2();
    const refreshResp = await handleFeedDirectoryRefreshPost(
      new Request("https://api.getreaderpod.app/v1/feeds/directory/refresh", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ mode: "fast_bootstrap", probe_batch_size: 0 }),
      }),
      { CONTENT_BUCKET: bucket },
      {
        fetchImpl: async (input) => {
          const u = String(input);
          if (u.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
            return Response.json({
              feed: { results: [{ id: "888", name: "Live Show", artistName: "Host", url: "https://podcasts.apple.com/us/podcast/live/id888" }] },
            });
          }
          if (u.includes("itunes.apple.com/lookup") && u.includes("country=us")) {
            return Response.json({
              results: [{ collectionId: 888, collectionName: "Live Show", artistName: "Host", feedUrl: "https://feeds.example.org/live-show.xml" }],
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      }
    );
    assert.equal(refreshResp.status, 200);
    const refreshBody = await refreshResp.json();
    assert.equal(refreshBody.ok, true);
    assert.equal(refreshBody.item_count, 1);

    // Fair ranking verification: Apple Podcasts #1 gets featured_rank 1 (NOT old 6 + chartRank = 7!)
    const pods = await fetchAppleTopPodcasts({}, ["us"], async (input) => {
      const u = String(input);
      if (u.includes("rss.applemarketingtools.com")) {
        return Response.json({
          feed: { results: [{ id: "901", name: "Fair Rank Pod", artistName: "A", url: "https://podcasts.apple.com/us/podcast/a/id901" }] },
        });
      }
      if (u.includes("itunes.apple.com/lookup")) {
        return Response.json({
          results: [{ collectionId: 901, collectionName: "Fair Rank Pod", artistName: "A", feedUrl: "https://feeds.example.org/fair-pod.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    });
    assert.equal(pods.length, 1);
    assert.equal(pods[0].featured_rank, 1, "Must rank fairly at 1 with ZERO artificial 6 + chartRank penalty");

    // RSSHub helper uses fair rank 1 (NOT old 20 + i!)
    const rsshubItems = await fetchRssHubPopularRoutes({
      RSSHUB_CONTAINER: {
        idFromName: () => ({}),
        get: () => ({
          fetch: async (req) => {
            const p = new URL(req.url).pathname;
            if (req.method === "POST" && p === "/__internal/stop") return Response.json({ stopped: true });
            if (p === "/api/category/popular") {
              return Response.json({
                hackernews: {
                  name: "Hacker News",
                  url: "news.ycombinator.com",
                  lang: "en",
                  categories: ["popular"],
                  routes: { "/best": { name: "Best", example: "/hackernews/best" } },
                },
              });
            }
            return new Response("Not Found", { status: 404 });
          },
        }),
      },
    });
    assert.equal(rsshubItems.length, 1);
    assert.equal(rsshubItems[0].featured_rank, 1, "Must rank fairly at 1 with ZERO artificial 20 + i penalty");

    // filterDirectoryItems preserves strict language isolation & multi-language round-robin
    const snapshot = makeLiveSnapshotFixture();
    const onlyJa = filterDirectoryItems(snapshot.items, { langs: ["ja"] });
    assert.equal(onlyJa.length, 1);
    assert.equal(onlyJa[0].language, "ja");
  });
});
