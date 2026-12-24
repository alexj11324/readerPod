import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  APPLE_LOOKUP_BATCH_SIZE,
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_ISOLATE_CACHE_TTL_MS,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  DIRECTORY_SYNC_LOCK_R2_KEY,
  DIRECTORY_SYNC_LOCK_TTL_MS,
  FAST_BOOTSTRAP_BUDGET_MS,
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
import { INDEPENDENT_BLOGS_CATALOG } from "../independent-blogs.ts";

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
    // zh-Hans items (3 Discover Verified / Apple Podcasts authoritative items + excluded/dirty items that MUST be filtered on read!)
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
      icon_url: "https://cdn.zhsys-pub.example/avatar.png",
      featured_rank: 1,
      rank: 1,
      authority_score: 91.0,
      subscriber_count: null,
      origin_source: "discover_authority",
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
      origin_source: "discover_authority",
      source_badge: "Discover Verified",
      provenance_sources: ["discover_authority"],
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
      origin_source: "discover_authority",
      source_badge: "Discover Verified",
      provenance_sources: ["discover_authority"],
      recent_posts_7d: 1,
      last_published_at: "2026-12-17T10:00:00.000Z",
      verified_at: "2026-12-20T00:00:00.000Z",
    },
    // Unranked open-list item in a stale snapshot MUST be stripped on read!
    {
      id: "zh-unranked-dump",
      title: "随机个人博客",
      subtitle: "Unranked community dump",
      feed_url: "https://random-blog.example/rss.xml",
      fallback_feed_url: null,
      site_url: "https://random-blog.example",
      site_domain: "random-blog.example",
      language: "zh-Hans",
      categories: ["popular", "writers"],
      source_kind: "writer",
      transport: "direct_rss",
      featured_rank: 4,
      rank: 4,
      authority_score: 55.0,
      subscriber_count: null,
      origin_source: "timqian_chinese_indie_blogs",
      source_badge: null,
      provenance_sources: ["timqian_chinese_indie_blogs"],
    },
    // Raw URL title item in a stale snapshot MUST be stripped on read!
    {
      id: "en-raw-url-dirty",
      title: "https://blog.fivest.one/feed",
      subtitle: "Dirty raw URL title",
      feed_url: "https://blog.fivest.one/feed",
      fallback_feed_url: null,
      site_url: "https://blog.fivest.one",
      site_domain: "blog.fivest.one",
      language: "en",
      categories: ["popular", "engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      featured_rank: 9,
      rank: 9,
      authority_score: 60.0,
      subscriber_count: null,
      origin_source: "discover_authority",
      provenance_sources: ["discover_authority"],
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
  it("GET /v1/feeds/directory enforces strict content-language isolation (#144), authoritative-only serving, >= 3 popular threshold, dirty-title defense, icon_url, and starter_packs: []", async () => {
    const snapshot = makeLiveSnapshotFixture();
    const bucket = createMemoryR2([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot]]);

    // 1. Single-language EN request -> 100% EN authoritative items, 100% EN writers, starter_packs === [], raw URL title stripped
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
    assert.equal(enBody.items.some((i) => /^https?:\/\//i.test(i.title)), false, "Raw URL title must never be served");
    assert.equal(enBody.items[0].id, "en-hn-1");
    assert.ok(
      enBody.items.every((i) => i.source_badge === null),
      "Public GET /v1/feeds/directory must set source_badge: null on every item (never leaking HN Top, Lobsters, Discover Verified, etc.)"
    );
    assert.equal(enBody.items[0].recent_posts_7d, 4);
    assert.equal(enBody.items[0].subscriber_count, 14);
    assert.equal(enBody.items[1].subscriber_count, null);
    assert.ok(Array.isArray(enBody.writers) && enBody.writers.length === 1);
    assert.ok(enBody.writers.every((w) => w.language === "en"), "EN writers must strictly contain EN only");
    assert.ok(
      enBody.writers.every((w) => w.source_badge === null),
      "Public GET /v1/feeds/directory must set source_badge: null on every writer"
    );
    assert.equal(enBody.writers[0].recent_posts_7d, 4);
    assert.deepEqual(enBody.starter_packs, [], "Starter Packs are retired and must always return [] for D6 wire compatibility");
    assert.ok(STARTER_PACK_ACCENT_TOKENS.length > 0);

    // 2. Single-language zh-Hans request -> 3 authoritative items ONLY (unranked timqian & rsshub_popular stripped!), starter_packs === []
    const zhResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(zhResp.status, 200);
    const zhBody = await zhResp.json();
    assert.equal(zhBody.items.length, 3);
    assert.ok(zhBody.items.every((i) => i.language === "zh-Hans"));
    assert.ok(zhBody.items.every((i) => i.source_badge === null), "zh-Hans items must strip internal source_badge");
    assert.equal(zhBody.items[0].recent_posts_7d, 3);
    assert.equal(zhBody.items.some((i) => i.id === "zh-unranked-dump" || i.id === "zh-rsshub-1"), false);
    assert.equal(zhBody.items[0].icon_url, "https://cdn.zhsys-pub.example/avatar.png");
    assert.ok(zhBody.writers.every((w) => w.language === "zh-Hans"));
    assert.ok(zhBody.writers.every((w) => w.source_badge === null), "zh-Hans writers must strip internal source_badge");
    assert.equal(zhBody.writers[0].id, "zh-eng-1");
    assert.deepEqual(zhBody.starter_packs, []);

    // 2b. Single-language JA has only 1 authoritative item (< 3 threshold!) -> category=popular is empty [], while category=ai-tech still serves it!
    const jaPopResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=ja&category=popular&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    const jaPopBody = await jaPopResp.json();
    assert.deepEqual(jaPopBody.items, [], "Language with < 3 authoritative items must leave popular empty");
    assert.equal(jaPopBody.available_categories.includes("popular"), false);
    assert.deepEqual(jaPopBody.starter_packs, []);

    const jaAiResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=ja&category=ai-tech&limit=30"),
      { CONTENT_BUCKET: bucket }
    );
    const jaAiBody = await jaAiResp.json();
    assert.equal(jaAiBody.items.length, 1);
    assert.equal(jaAiBody.items[0].id, "ja-hatena-1");
    assert.equal(jaAiBody.items[0].source_badge, null, "JA items must never leak Hatena IT badge");
    assert.equal(jaAiBody.items[0].recent_posts_7d, 12);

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
    assert.equal(body.items[0].source_badge, null, "Cold bootstrap responses must also strip internal source_badge");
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
    assert.equal(refreshBody.search_index_count, 0);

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

    // RSSHub helper is retired from directory rankings and always returns []
    const rsshubItems = await fetchRssHubPopularRoutes({
      RSSHUB_CONTAINER: {
        idFromName: () => ({}),
        get: () => ({
          fetch: async () => new Response("Should not be called", { status: 500 }),
        }),
      },
    });
    assert.deepEqual(rsshubItems, []);

    // filterDirectoryItems preserves strict language isolation & multi-language round-robin
    const snapshot = makeLiveSnapshotFixture();
    const onlyJa = filterDirectoryItems(snapshot.items, { langs: ["ja"] });
    assert.equal(onlyJa.length, 1);
    assert.equal(onlyJa[0].language, "ja");
  });

  it("L1 isolate memory cache (90s TTL) eliminates repeat R2 reads for v2.json & v2-domain-index.json while staying isolated per bucket/env", async () => {
    assert.equal(DIRECTORY_ISOLATE_CACHE_TTL_MS, 90_000);
    const snapshot = makeLiveSnapshotFixture();
    const domainIndexFixture = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-20T00:00:00.000Z",
      domains: {
        "cached-site.example.org": "https://cached-site.example.org/feed.xml",
      },
    };
    const searchIndexFixture = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-20T00:00:00.000Z",
      items: [
        {
          id: "reg-cached-site",
          title: "Cached Site Weekly",
          subtitle: "Curated registry metadata",
          feed_url: "https://cached-site.example.org/feed.xml",
          site_url: "https://cached-site.example.org",
          site_domain: "cached-site.example.org",
          language: "en",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "direct_rss",
        },
      ],
    };

    const getCounts = new Map();
    const baseBucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot],
      [DIRECTORY_DOMAIN_INDEX_R2_KEY, domainIndexFixture],
      [DIRECTORY_SEARCH_INDEX_R2_KEY, searchIndexFixture],
    ]);
    const trackedBucket = {
      store: baseBucket.store,
      async get(key) {
        getCounts.set(key, (getCounts.get(key) || 0) + 1);
        return baseBucket.get(key);
      },
      async put(key, value, opts) {
        return baseBucket.put(key, value, opts);
      },
    };

    const t0 = new Date("2026-12-20T01:00:00.000Z");
    const t30s = new Date("2026-12-20T01:00:30.000Z");
    const t120s = new Date("2026-12-20T01:02:00.000Z");

    // 1st GET reads R2 once
    const r1 = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: trackedBucket },
      { now: t0 }
    );
    assert.equal(r1.status, 200);
    assert.equal(getCounts.get(DIRECTORY_LIVE_SNAPSHOT_R2_KEY), 1);

    // 2nd & 3rd GET within 90s hit L1 isolate cache (ZERO additional R2 gets!)
    const r2 = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans"),
      { CONTENT_BUCKET: trackedBucket },
      { now: t30s }
    );
    assert.equal(r2.status, 200);
    assert.equal(getCounts.get(DIRECTORY_LIVE_SNAPSHOT_R2_KEY), 1);

    // POST /v1/feeds/resolve reuses cached snapshot and caches v2-domain-index.json on first read
    const res1 = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "cached-site.example.org" }),
      }),
      { CONTENT_BUCKET: trackedBucket },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }), now: t30s }
    );
    assert.equal(res1.status, 200);
    assert.equal(getCounts.get(DIRECTORY_LIVE_SNAPSHOT_R2_KEY), 1, "resolve must reuse L1 cached v2.json");
    assert.equal(getCounts.get(DIRECTORY_DOMAIN_INDEX_R2_KEY), 1);
    assert.equal(getCounts.get(DIRECTORY_SEARCH_INDEX_R2_KEY), 1);

    const res2 = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "cached-site.example.org" }),
      }),
      { CONTENT_BUCKET: trackedBucket },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }), now: t30s }
    );
    assert.equal(res2.status, 200);
    assert.equal(getCounts.get(DIRECTORY_DOMAIN_INDEX_R2_KEY), 1, "2nd resolve within 90s must hit L1 domain index cache");
    assert.equal(getCounts.get(DIRECTORY_SEARCH_INDEX_R2_KEY), 1, "2nd resolve within 90s must hit L1 search index cache");

    // After 90s TTL expiry, next request re-reads R2 cleanly
    const r3 = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: trackedBucket },
      { now: t120s }
    );
    assert.equal(r3.status, 200);
    assert.equal(getCounts.get(DIRECTORY_LIVE_SNAPSHOT_R2_KEY), 2);

    // Staging overlay uses PROD_PUBLIC_CONTENT_BUCKET identity so per-request wrapped CONTENT_BUCKET still hits L1
    let prodOverlayGets = 0;
    const prodReadOnlyBucket = {
      async get(key) {
        prodOverlayGets += 1;
        return baseBucket.get(key);
      },
      async put() {},
    };
    const wrapPerRequestStagingEnv = () => ({
      READERPOD_ENVIRONMENT: "staging",
      CONTENT_BUCKET: {
        async get(key) {
          return prodReadOnlyBucket.get(key);
        },
        async put() {},
      },
      PROD_PUBLIC_CONTENT_BUCKET: prodReadOnlyBucket,
    });
    await handleFeedDirectoryGet(
      new Request("https://staging-api.getreaderpod.app/v1/feeds/directory?langs=en"),
      wrapPerRequestStagingEnv(),
      { now: t0 }
    );
    await handleFeedDirectoryGet(
      new Request("https://staging-api.getreaderpod.app/v1/feeds/directory?langs=en"),
      wrapPerRequestStagingEnv(),
      { now: t30s }
    );
    assert.equal(prodOverlayGets, 1, "Staging per-request overlay wrapper must still hit L1 cache via PROD_PUBLIC_CONTENT_BUCKET identity");
  });

  it("stale snapshot (age >= 6h) returns immediately (< 50ms) and triggers single-flight SWR via ctx.waitUntil guarded by sync-lock.json (5m TTL)", async () => {
    assert.equal(DIRECTORY_SYNC_LOCK_R2_KEY, "feeds/directory-live/sync-lock.json");
    assert.equal(DIRECTORY_SYNC_LOCK_TTL_MS, 5 * 60 * 1000);

    const staleSnapshot = makeLiveSnapshotFixture();
    // Snapshot is 7 hours old (>= 6h threshold)
    const nowStale = new Date(
      Date.parse(staleSnapshot.realtime_synced_at) + DIRECTORY_REALTIME_REFRESH_MS + 60 * 60 * 1000
    );
    const bucket = createMemoryR2([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, staleSnapshot]]);

    const waitUntilPromises = [];
    const mockCtx = {
      waitUntil(promise) {
        waitUntilPromises.push(promise);
      },
    };

    let slowFetchStarted = false;
    let releaseSlowFetch;
    const slowFetchGate = new Promise((resolve) => {
      releaseSlowFetch = resolve;
    });
    let appleCalls = 0;

    const slowFetch = async (input) => {
      const url = String(input);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        slowFetchStarted = true;
        appleCalls += 1;
        await slowFetchGate;
        return Response.json({
          feed: { results: [{ id: "909", name: "SWR Refreshed Show", artistName: "Host", url: "https://podcasts.apple.com/us/podcast/swr/id909" }] },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [{ collectionId: 909, collectionName: "SWR Refreshed Show", artistName: "Host", feedUrl: "https://feeds.example.org/swr-refreshed.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const startMs = Date.now();
    const resp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: slowFetch, ctx: mockCtx, now: nowStale }
    );
    const elapsedMs = Date.now() - startMs;

    assert.equal(resp.status, 200);
    assert.ok(elapsedMs < 50, `Stale snapshot must return immediately (< 50ms), took ${elapsedMs}ms`);
    const body = await resp.json();
    assert.equal(body.items[0].id, "en-hn-1", "Must immediately serve stale snapshot items");
    assert.equal(waitUntilPromises.length, 1, "Must schedule background SWR via ctx.waitUntil");

    // Second concurrent stale request in the same isolate must NOT start a duplicate SWR
    await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: slowFetch, ctx: mockCtx, now: nowStale }
    );
    assert.equal(waitUntilPromises.length, 1, "Single-flight must deduplicate concurrent SWR refreshes");

    // Let background SWR complete and verify lock + snapshot update
    releaseSlowFetch();
    await Promise.all(waitUntilPromises);
    assert.equal(slowFetchStarted, true);
    assert.equal(appleCalls, 1);

    // When another isolate holds an active 5m sync-lock.json lease, SWR must skip fetching
    const lockedBucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, staleSnapshot],
      [
        DIRECTORY_SYNC_LOCK_R2_KEY,
        {
          holder_id: "other-isolate-1",
          acquired_at: new Date(nowStale.getTime() - 60_000).toISOString(),
          expires_at: new Date(nowStale.getTime() + 4 * 60_000).toISOString(),
          mode: "realtime",
        },
      ],
    ]);
    let lockedFetchCount = 0;
    const lockedWaitUntil = [];
    const lockedResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: lockedBucket },
      {
        fetchImpl: async () => {
          lockedFetchCount += 1;
          return new Response("Not Found", { status: 404 });
        },
        ctx: { waitUntil(p) { lockedWaitUntil.push(p); } },
        now: nowStale,
      }
    );
    assert.equal(lockedResp.status, 200);
    await Promise.all(lockedWaitUntil);
    assert.equal(lockedFetchCount, 0, "Active R2 sync-lock.json lease must prevent duplicate SWR sync");

    // In Staging, stale snapshot must NEVER trigger SWR writes over staging R2
    const stagingBucket = createMemoryR2([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, staleSnapshot]]);
    const stagingWaitUntil = [];
    const stagingResp = await handleFeedDirectoryGet(
      new Request("https://staging-api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: stagingBucket, READERPOD_ENVIRONMENT: "staging" },
      {
        fetchImpl: async () => {
          throw new Error("Staging must not run SWR background fetches");
        },
        ctx: { waitUntil(p) { stagingWaitUntil.push(p); } },
        now: nowStale,
      }
    );
    assert.equal(stagingResp.status, 200);
    assert.equal(stagingWaitUntil.length, 0, "Staging must never trigger background SWR shadow writes");
  });

  it("cold fast_bootstrap skips GitHub registries & Django, enforces single-flight & 2.2s hard budget, defers R2 writes into ctx.waitUntil, and NEVER writes shadow snapshots in staging", async () => {
    assert.equal(FAST_BOOTSTRAP_BUDGET_MS, 2_200);
    assert.ok(APPLE_LOOKUP_BATCH_SIZE <= 15);

    const requestedUrls = [];
    let djangoContainerCalled = false;
    let putCallsBeforeReturn = 0;
    const baseBucket = createMemoryR2();
    const trackedBucket = {
      store: baseBucket.store,
      async get(key) {
        return baseBucket.get(key);
      },
      async put(key, value, opts) {
        putCallsBeforeReturn += 1;
        return baseBucket.put(key, value, opts);
      },
    };
    const fakeDjango = {
      idFromName: () => ({}),
      get: () => ({
        fetch: async () => {
          djangoContainerCalled = true;
          return Response.json({ sources: [], writers: [] });
        },
      }),
    };

    const waitUntilPromises = [];
    const mockCtx = {
      waitUntil(promise) {
        waitUntilPromises.push(promise);
      },
    };

    let releaseApple;
    const appleGate = new Promise((resolve) => {
      releaseApple = resolve;
    });

    const mockFetch = async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        await appleGate;
        return Response.json({
          feed: { results: [{ id: "601", name: "SingleFlight Pod", artistName: "Host", url: "https://podcasts.apple.com/us/podcast/sf/id601" }] },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [{ collectionId: 601, collectionName: "SingleFlight Pod", artistName: "Host", feedUrl: "https://feeds.example.org/sf-pod.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const env = {
      CONTENT_BUCKET: trackedBucket,
      DJANGO_BACKEND: fakeDjango,
      BACKEND_ORIGIN: "https://django-internal.example",
      WORKER_SHARED_SECRET: "sec",
    };

    // Launch two concurrent cold-start requests for the same langs -> single-flight deduplicated!
    const p1 = handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=podcasts"),
      env,
      { fetchImpl: mockFetch, ctx: mockCtx }
    );
    const p2 = handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en&category=popular"),
      env,
      { fetchImpl: mockFetch, ctx: mockCtx }
    );
    // Let requests enter single-flight, then release upstream
    setTimeout(() => releaseApple(), 10);
    const [resp1, resp2] = await Promise.all([p1, p2]);

    assert.equal(resp1.status, 200);
    assert.equal(resp2.status, 200);
    assert.equal(putCallsBeforeReturn, 0, "JSON.stringify + R2 put must be deferred into ctx.waitUntil, never blocking response");
    assert.equal(djangoContainerCalled, false, "fast_bootstrap must NEVER wake DjangoBackendContainer");
    assert.equal(
      requestedUrls.some((u) => u.includes("raw.githubusercontent.com")),
      false,
      "fast_bootstrap must NEVER fetch the 12 GitHub registries"
    );
    assert.equal(
      requestedUrls.some((u) => u.includes("directory-authority")),
      false,
      "fast_bootstrap must NEVER call Django directory-authority inline"
    );
    assert.equal(
      requestedUrls.filter((u) => u.includes("rss.applemarketingtools.com")).length,
      1,
      "Concurrent cold requests must deduplicate via single-flight inFlightBootstrapPromise"
    );

    await Promise.all(waitUntilPromises);
    assert.ok(trackedBucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY));

    // Hard overall budget proof: hanging upstream does NOT block past bootstrapBudgetMs, fast source still returned!
    const budgetBucket = createMemoryR2();
    const budgetStart = Date.now();
    const budgetResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=ja"),
      { CONTENT_BUCKET: budgetBucket },
      {
        bootstrapBudgetMs: 120,
        fetchImpl: async (input) => {
          const url = String(input);
          if (url.includes("zenn.dev/feed")) {
            return new Response(
              `<?xml version="1.0"?><rss version="2.0"><channel><title>Zenn Fast</title><link>https://zenn.dev</link><item><title>Fast Post</title><link>https://zenn.dev/a/1</link><pubDate>Sat, 19 Dec 2026 10:00:00 GMT</pubDate></item></channel></rss>`,
              { status: 200, headers: { "Content-Type": "application/rss+xml" } }
            );
          }
          // Simulate hanging upstream that never resolves
          return new Promise(() => {});
        },
      }
    );
    const budgetElapsed = Date.now() - budgetStart;
    assert.equal(budgetResp.status, 200);
    assert.ok(budgetElapsed < 500, `Hard bootstrap budget must bound hanging upstreams, took ${budgetElapsed}ms`);
    const budgetBody = await budgetResp.json();
    assert.ok(
      budgetBody.items.some((i) => i.feed_url === "https://zenn.dev/feed"),
      "Partial results from fast sources must still be returned when slower sources hit the hard deadline"
    );

    // Staging protection: fast_bootstrap in staging MUST NEVER write feeds/directory-live/v2.json!
    const stagingBucket = createMemoryR2();
    const stagingWaitUntil = [];
    const stagingResp = await handleFeedDirectoryGet(
      new Request("https://staging-api.getreaderpod.app/v1/feeds/directory?langs=ja"),
      { CONTENT_BUCKET: stagingBucket, READERPOD_ENVIRONMENT: "staging" },
      {
        ctx: { waitUntil(p) { stagingWaitUntil.push(p); } },
        fetchImpl: async (input) => {
          const url = String(input);
          if (url.includes("zenn.dev/feed")) {
            return new Response(
              `<?xml version="1.0"?><rss version="2.0"><channel><title>Zenn Staging</title><link>https://zenn.dev</link><item><title>Post</title><link>https://zenn.dev/a/1</link><pubDate>Sat, 19 Dec 2026 10:00:00 GMT</pubDate></item></channel></rss>`,
              { status: 200, headers: { "Content-Type": "application/rss+xml" } }
            );
          }
          return new Response("Not Found", { status: 404 });
        },
      }
    );
    assert.equal(stagingResp.status, 200);
    const stagingBody = await stagingResp.json();
    assert.equal(stagingBody.items.length, 1);
    await Promise.all(stagingWaitUntil);
    assert.equal(
      stagingBucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY),
      false,
      "Staging must NEVER write a partial fast_bootstrap snapshot over feeds/directory-live/v2.json"
    );
  });

  it("POST /v1/feeds/resolve uses bounded streaming reads (<= 1 MiB) and cancels oversized upstream response streams", async () => {
    const bucket = createMemoryR2();
    let chunksPulled = 0;
    let streamCancelled = false;
    const htmlHead = new TextEncoder().encode(
      `<!doctype html><html><head><title>Stream Bounded</title><link rel="alternate" type="application/rss+xml" href="/rss.xml" /></head><body>`
    );
    const filler = new Uint8Array(128 * 1024).fill(97); // 128 KiB chunks
    const hugeStream = new ReadableStream({
      pull(controller) {
        if (chunksPulled === 0) {
          chunksPulled += 1;
          controller.enqueue(htmlHead);
          return;
        }
        chunksPulled += 1;
        // Would emit 32 MiB if unbounded
        if (chunksPulled > 256) {
          controller.close();
          return;
        }
        controller.enqueue(filler);
      },
      cancel() {
        streamCancelled = true;
      },
    });

    const resp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "https://huge.example.org/" }),
      }),
      { CONTENT_BUCKET: bucket },
      {
        fetchImpl: async () =>
          new Response(hugeStream, { status: 200, headers: { "Content-Type": "text/html" } }),
      }
    );
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.ok(
      data.candidates.some(
        (c) => c.feed_url === "https://huge.example.org/rss.xml" && c.discovered_via === "html_alternate"
      )
    );
    assert.equal(streamCancelled, true, "Oversized upstream stream must be cancelled at 1 MiB cap");
    assert.ok(chunksPulled <= 12, `Must stop reading near 1 MiB cap, pulled ${chunksPulled} chunks`);
  });

  it("POST /v1/feeds/resolve integrates multi-language v2-search-index.json + RSSHub Radar keyword search while bounding & deduplicating candidates", async () => {
    const snapshot = makeLiveSnapshotFixture();
    const searchIndexFixture = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-22T00:00:00.000Z",
      items: [
        {
          id: "reg-sspai-main",
          title: "少数派",
          subtitle: "高效工作，品质生活",
          feed_url: "https://sspai.com/feed",
          site_url: "https://sspai.com",
          site_domain: "sspai.com",
          language: "zh-Hans",
          categories: ["ai-tech", "design"],
          source_kind: "feed",
          transport: "direct_rss",
        },
        {
          id: "reg-sspai-note",
          title: "数字效率周刊",
          subtitle: "每周精选来自少数派与社区的工具技巧",
          feed_url: "https://eff-weekly.example.org/rss.xml",
          site_url: "https://eff-weekly.example.org",
          site_domain: "eff-weekly.example.org",
          language: "zh-Hans",
          categories: ["ai-tech"],
          source_kind: "feed",
          transport: "direct_rss",
        },
        {
          id: "reg-dirty-title",
          title: "https://sspai.com/dirty-feed",
          subtitle: "Dirty raw URL title must be skipped",
          feed_url: "https://sspai.com/dirty-feed",
          site_url: "https://sspai.com",
          site_domain: "sspai.com",
          language: "zh-Hans",
          categories: [],
          source_kind: "feed",
          transport: "direct_rss",
        },
        {
          id: "reg-unsafe-ssrf",
          title: "少数派内部测试",
          subtitle: "Loopback feed must be skipped",
          feed_url: "http://127.0.0.1:9000/sspai.xml",
          site_url: "http://127.0.0.1:9000",
          site_domain: "127.0.0.1",
          language: "zh-Hans",
          categories: [],
          source_kind: "feed",
          transport: "direct_rss",
        },
        {
          id: "reg-multi-token-en",
          title: "Distributed Systems Digest",
          subtitle: "Weekly essays on storage and consensus",
          feed_url: "https://dist-digest.example.org/atom.xml",
          site_url: "https://dist-digest.example.org",
          site_domain: "dist-digest.example.org",
          language: "en",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "direct_rss",
        },
        {
          id: "reg-multi-token-fr",
          title: "Distributed Systems Digest",
          subtitle: "Notes francophones sur les systèmes distribués",
          feed_url: "https://dist-digest.example.fr/atom.xml",
          site_url: "https://dist-digest.example.fr",
          site_domain: "dist-digest.example.fr",
          language: "fr",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "direct_rss",
        },
      ],
    };
    const domainIndexFixture = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-22T00:00:00.000Z",
      domains: {
        "sspai.com": "https://sspai.com/feed",
        "sspai-mirror.example.org": "https://sspai-mirror.example.org/feed.xml",
      },
    };
    const radarCacheFixture = {
      base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
      cached_at: Date.now(),
      rules: {
        "sspai.com": {
          _name: "少数派",
          ".": [
            { title: "首页", source: ["/"], target: "/sspai/index" },
            { title: "Matrix", source: ["/matrix"], target: "/sspai/matrix" },
            { title: "作者动态", source: ["/u/:id/updates"], target: "/sspai/author/:id" },
          ],
        },
      },
    };

    const bucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot],
      [DIRECTORY_SEARCH_INDEX_R2_KEY, searchIndexFixture],
      [DIRECTORY_DOMAIN_INDEX_R2_KEY, domainIndexFixture],
      [RADAR_CACHE_R2_KEY, radarCacheFixture],
    ]);
    const fakeContainer = {
      idFromName: () => ({}),
      get: () => ({ fetch: async () => new Response("unused", { status: 404 }) }),
    };

    // 1. CJK keyword "少数派" with RSSHub enabled -> returns searchIndex match + static Radar routes, excludes parameterized /sspai/author/:id
    const cjkResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "少数派", langs: ["zh-Hans"] }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer }
    );
    assert.equal(cjkResp.status, 200);
    const cjkData = await cjkResp.json();
    assert.equal(cjkData.query_kind, "keyword");
    assert.equal(cjkData.candidates[0]?.feed_url, "https://sspai.com/feed");
    assert.equal(cjkData.candidates[0]?.title, "少数派");
    assert.equal(cjkData.candidates[0]?.discovered_via, "directory_registry");
    assert.ok(
      cjkData.candidates.some(
        (c) => c.feed_url === "rsshub://sspai/index" && c.discovered_via === "rsshub_radar"
      ),
      "Must include static Radar route rsshub://sspai/index"
    );
    assert.ok(
      cjkData.candidates.some(
        (c) => c.feed_url === "rsshub://sspai/matrix" && c.discovered_via === "rsshub_radar"
      ),
      "Must include static Radar route rsshub://sspai/matrix"
    );
    assert.equal(
      cjkData.candidates.some((c) => c.feed_url.includes("/author/")),
      false,
      "Parameterized Radar route /sspai/author/:id must be excluded"
    );
    assert.equal(
      cjkData.candidates.some((c) => c.id === "reg-dirty-title" || c.id === "reg-unsafe-ssrf"),
      false,
      "Dirty titles and unsafe loopback URLs must be skipped"
    );

    // 2. Latin keyword "sspai" with RSSHub enabled -> returns https://sspai.com/feed with real title "少数派" (NOT bare domain) + static Radar routes
    const latinResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "sspai", langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer }
    );
    assert.equal(latinResp.status, 200);
    const latinData = await latinResp.json();
    assert.equal(latinData.query_kind, "keyword");
    const sspaiMatches = latinData.candidates.filter((c) => c.feed_url === "https://sspai.com/feed");
    assert.equal(sspaiMatches.length, 1, "Canonical feed URL must be deduplicated across searchIndex and domainIndex");
    assert.equal(sspaiMatches[0].title, "少数派", "Must return clean title '少数派' rather than bare domain 'sspai.com'");
    assert.equal(sspaiMatches[0].discovered_via, "directory_registry");
    assert.ok(
      latinData.candidates.some(
        (c) => c.feed_url === "rsshub://sspai/index" && c.discovered_via === "rsshub_radar"
      )
    );
    assert.ok(
      latinData.candidates.some(
        (c) => c.feed_url === "rsshub://sspai/matrix" && c.discovered_via === "rsshub_radar"
      )
    );
    assert.ok(
      latinData.candidates.some(
        (c) => c.feed_url === "https://sspai-mirror.example.org/feed.xml" && c.discovered_via === "domain_index"
      ),
      "Distinct domainIndex fallback entry must still be returned"
    );

    // 3. URL/domain lookup "sspai.com" hits v2-search-index.json BEFORE v2-domain-index.json for clean title & subtitle
    const domainResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "sspai.com" }),
      }),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }) }
    );
    assert.equal(domainResp.status, 200);
    const domainData = await domainResp.json();
    assert.equal(domainData.query_kind, "url");
    assert.equal(domainData.candidates[0]?.feed_url, "https://sspai.com/feed");
    assert.equal(domainData.candidates[0]?.title, "少数派");
    assert.equal(domainData.candidates[0]?.subtitle, "高效工作，品质生活");
    assert.equal(domainData.candidates[0]?.discovered_via, "directory_registry");
    assert.equal(
      domainData.candidates.filter((c) => c.feed_url === "https://sspai.com/feed").length,
      1,
      "URL lookup must not emit duplicate bare-domain candidate from domainIndex"
    );

    // 4. When rsshubEnabled is false (no RSSHUB_BASE_URL & no RSSHUB_CONTAINER), "少数派" skips Radar cleanly and still returns https://sspai.com/feed
    const noRssHubResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "少数派", langs: ["zh-Hans"] }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(noRssHubResp.status, 200);
    const noRssHubData = await noRssHubResp.json();
    assert.ok(
      noRssHubData.candidates.some(
        (c) =>
          c.feed_url === "https://sspai.com/feed" &&
          c.title === "少数派" &&
          c.discovered_via === "directory_registry"
      )
    );
    assert.equal(
      noRssHubData.candidates.some((c) => c.discovered_via === "rsshub_radar"),
      false,
      "Radar rules must be skipped when RSSHub transport is disabled"
    );

    // 5. Multi-token whitespace query ranks preferred language ahead of other languages
    const multiTokResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "distributed consensus", langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    const multiTokData = await multiTokResp.json();
    assert.equal(multiTokData.candidates[0]?.id, "reg-multi-token-en");

    const langPrefResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "Distributed Systems Digest", langs: ["fr", "en"] }),
      }),
      { CONTENT_BUCKET: bucket }
    );
    const langPrefData = await langPrefResp.json();
    assert.deepEqual(
      langPrefData.candidates.map((c) => c.id),
      ["reg-multi-token-fr", "reg-multi-token-en"]
    );

    // 6. Total keyword candidates remain strictly bounded at <= 30 even with large searchIndex + Radar + domainIndex
    const largeSearchIndex = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-22T00:00:00.000Z",
      items: Array.from({ length: 45 }, (_, idx) => ({
        id: `reg-bulk-${idx}`,
        title: `少数派 Bulk ${idx}`,
        subtitle: "Bulk entry",
        feed_url: `https://bulk-${idx}.example.org/feed.xml`,
        site_url: `https://bulk-${idx}.example.org`,
        site_domain: `bulk-${idx}.example.org`,
        language: "zh-Hans",
        categories: ["ai-tech"],
        source_kind: "feed",
        transport: "direct_rss",
      })),
    };
    const bulkBucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot],
      [DIRECTORY_SEARCH_INDEX_R2_KEY, largeSearchIndex],
      [DIRECTORY_DOMAIN_INDEX_R2_KEY, domainIndexFixture],
      [RADAR_CACHE_R2_KEY, radarCacheFixture],
    ]);
    const boundedResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "少数派", langs: ["zh-Hans"] }),
      }),
      { CONTENT_BUCKET: bulkBucket, RSSHUB_CONTAINER: fakeContainer }
    );
    const boundedData = await boundedResp.json();
    assert.equal(boundedData.candidates.length, 30, "Keyword candidates must stay bounded at <= 30");
    assert.ok(
      boundedData.candidates.some((c) => c.feed_url === "rsshub://sspai/index"),
      "High-volume searchIndex matches must not starve static Radar routes"
    );
  });

  it("POST /v1/feeds/directory/refresh populates v2-search-index.json in R2, reports search_index_count, and keeps unranked registries out of GET /v1/feeds/directory", async () => {
    const bucket = createMemoryR2();
    const mockFetch = async (input) => {
      const u = String(input);
      if (u.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: {
            results: [
              {
                id: "515",
                name: "Refresh Chart Podcast",
                artistName: "Host",
                url: "https://podcasts.apple.com/us/podcast/refresh/id515",
              },
            ],
          },
        });
      }
      if (u.includes("itunes.apple.com/lookup") && u.includes("country=us")) {
        return Response.json({
          results: [
            {
              collectionId: 515,
              collectionName: "Refresh Chart Podcast",
              artistName: "Host",
              feedUrl: "https://feeds.example.org/refresh-chart.xml",
            },
          ],
        });
      }
      if (u.includes("timqian/chinese-independent-blogs")) {
        return new Response(
          "Introduction, Address, RSS feed, tags\n少数派, https://sspai.com, https://sspai.com/feed, Tech\n",
          { status: 200, headers: { "Content-Type": "text/csv; charset=utf-8" } }
        );
      }
      return new Response("Not Found", { status: 404 });
    };

    const refreshResp = await handleFeedDirectoryRefreshPost(
      new Request("https://api.getreaderpod.app/v1/feeds/directory/refresh", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ mode: "full", probe_batch_size: 0 }),
      }),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: mockFetch, now: new Date("2026-12-22T02:00:00.000Z") }
    );
    assert.equal(refreshResp.status, 200);
    const refreshBody = await refreshResp.json();
    assert.equal(refreshBody.ok, true);
    assert.ok(refreshBody.item_count >= 1);
    const expectedSearchIndexCount = 1 + INDEPENDENT_BLOGS_CATALOG.blogs.length;
    assert.equal(refreshBody.search_index_count, expectedSearchIndexCount);
    assert.ok(bucket.store.has(DIRECTORY_SEARCH_INDEX_R2_KEY), "refresh must persist v2-search-index.json in R2");

    const storedSearchIndex = JSON.parse(bucket.store.get(DIRECTORY_SEARCH_INDEX_R2_KEY));
    assert.equal(storedSearchIndex.items.length, expectedSearchIndexCount);
    assert.equal(storedSearchIndex.items[0].title, "少数派");
    assert.equal(storedSearchIndex.items[0].feed_url, "https://sspai.com/feed");

    // GET /v1/feeds/directory excludes unranked registry item AND hides internal source_badge
    const dirResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory"),
      { CONTENT_BUCKET: bucket },
      { now: new Date("2026-12-22T02:00:10.000Z") }
    );
    assert.equal(dirResp.status, 200);
    const dirBody = await dirResp.json();
    assert.equal(
      dirBody.items.some((i) => i.feed_url === "https://sspai.com/feed"),
      false,
      "Unranked registry entry must stay excluded from GET /v1/feeds/directory items"
    );
    assert.equal(
      dirBody.writers.some((w) => w.feed_url === "https://sspai.com/feed"),
      false,
      "Unranked registry entry must stay excluded from GET /v1/feeds/directory writers"
    );
    assert.ok(dirBody.items.every((i) => i.source_badge === null));

    // POST /v1/feeds/resolve immediately serves it from the warm L1 searchIndex cache
    const resolveResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "少数派", langs: ["zh-Hans"] }),
      }),
      { CONTENT_BUCKET: bucket },
      { now: new Date("2026-12-22T02:00:10.000Z") }
    );
    assert.equal(resolveResp.status, 200);
    const resolveBody = await resolveResp.json();
    assert.equal(resolveBody.candidates[0]?.feed_url, "https://sspai.com/feed");
    assert.equal(resolveBody.candidates[0]?.title, "少数派");
    assert.equal(resolveBody.candidates[0]?.discovered_via, "directory_registry");
  });
});

it("directory entries expire at the cache boundary, on clock rollback and independently across buckets", async () => {
  const t0 = Date.parse("2026-12-20T01:00:00.000Z");
  for (const age of [-1, 0, 1, 89_999, 90_000, 90_001, 120_000]) {
    const counts = [0, 0];
    const buckets = counts.map((_, index) => {
      const base = createMemoryR2([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, makeLiveSnapshotFixture()]]);
      return { async get(key) {
        if (key === DIRECTORY_LIVE_SNAPSHOT_R2_KEY) counts[index]++;
        return base.get(key);
      } };
    });
    for (const [index, offset, lang] of [[0, 0, "en"], [1, 0, "en"], [0, age, "zh-Hans"], [1, 1, "fr"]]) {
      const response = await handleFeedDirectoryGet(
        new Request("https://example.org/v1/feeds/directory?langs=" + lang),
        { CONTENT_BUCKET: buckets[index] }, { now: new Date(t0 + offset) },
      );
      assert.equal(response.status, 200);
    }
    assert.deepEqual(counts, [age < 0 || age >= 90_000 ? 2 : 1, 1], "age " + age);
  }
});

it("POST /v1/feeds/resolve omits container-unsupported social Radar routes on RSSHUB_CONTAINER while keeping HTTP RSSHUB_BASE_URL routes", async () => {
  const bucket = createMemoryR2([
    [
      RADAR_CACHE_R2_KEY,
      {
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: {
          "x.com": {
            _name: "Twitter",
            ".": [
              { title: "Twitter User", source: ["/:id"], target: "/twitter/user/:id" },
            ],
          },
          "facebook.com": {
            _name: "Facebook",
            www: [
              { title: "Facebook Page", source: ["/:page"], target: "/facebook/page/:page" },
            ],
          },
          "sspai.com": {
            _name: "少数派",
            ".": [
              { title: "首页", source: ["/"], target: "/sspai/index" },
            ],
          },
        },
      },
    ],
  ]);

  const fakeContainer = {
    idFromName: () => ({}),
    get: () => ({ fetch: async () => new Response("unused", { status: 200 }) }),
  };

  const urlResp = await handleFeedResolvePost(
    new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ input: "https://x.com/paulg" }),
    }),
    { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer, RSSHUB_BASE_URL: "" },
    { fetchImpl: async () => new Response("Not Found", { status: 404 }) }
  );
  assert.equal(urlResp.status, 200);
  const urlData = await urlResp.json();
  assert.equal(
    urlData.candidates.some((c) => c.feed_url.startsWith("rsshub://twitter/")),
    false,
    "RssHubContainer resolve must omit rsshub://twitter/* Radar candidates"
  );

  const kwResp = await handleFeedResolvePost(
    new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ input: "Twitter" }),
    }),
    { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer, RSSHUB_BASE_URL: "" }
  );
  assert.equal(kwResp.status, 200);
  const kwData = await kwResp.json();
  assert.equal(
    kwData.candidates.some((c) => c.feed_url.startsWith("rsshub://twitter/")),
    false,
    "RssHubContainer keyword resolve must omit rsshub://twitter/* Radar candidates"
  );

  // Non-social container Radar candidates still resolve normally.
  const sspaiKwResp = await handleFeedResolvePost(
    new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ input: "sspai" }),
    }),
    { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer, RSSHUB_BASE_URL: "" }
  );
  assert.equal(sspaiKwResp.status, 200);
  const sspaiKwData = await sspaiKwResp.json();
  assert.ok(sspaiKwData.candidates.some((c) => c.feed_url === "rsshub://sspai/index"));

  // HTTP RSSHUB_BASE_URL preserves social Radar candidates.
  const httpBucket = createMemoryR2([
    [
      RADAR_CACHE_R2_KEY,
      {
        base_url: "https://rsshub.custom.internal",
        cached_at: Date.now(),
        rules: JSON.parse(JSON.stringify(bucket.store.get(RADAR_CACHE_R2_KEY))).rules,
      },
    ],
  ]);
  const httpUrlResp = await handleFeedResolvePost(
    new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ input: "https://x.com/paulg" }),
    }),
    { CONTENT_BUCKET: httpBucket, RSSHUB_BASE_URL: "https://rsshub.custom.internal" },
    { fetchImpl: async () => new Response("Not Found", { status: 404 }) }
  );
  assert.equal(httpUrlResp.status, 200);
  const httpUrlData = await httpUrlResp.json();
  assert.ok(httpUrlData.candidates.some((c) => c.feed_url === "rsshub://twitter/user/paulg"));
});
