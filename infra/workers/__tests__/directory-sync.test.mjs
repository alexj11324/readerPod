import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  ALLOWED_MANIFEST_LICENSES,
  APPLE_LOOKUP_BATCH_SIZE,
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
  DIRECTORY_PROBE_STATE_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_REGISTRY_CACHE_R2_KEY,
  DIRECTORY_REGISTRY_REFRESH_MS,
  DISCOVER_AUTHORITY_TIMEOUT_MS,
  RSSHUB_SYNC_TIMEOUT_MS,
  STARTER_PACK_ACCENT_TOKENS,
  assembleDynamicStarterPacks,
  buildRankedDirectoryItems,
  computeDynamicAuthorityScore,
  fetchApplePodcastsChartsForStorefront,
  fetchDiscoverDirectoryAuthority,
  fetchRssHubContainerPopularRoutes,
  getFeedDirectoryConfig,
  isThirdPartyFeedProxyUrl,
  lookupDomainInIndex,
  mapWithConcurrency,
  maybeRunScheduledDirectorySync,
  parseAuthorityFeedSource,
  parseDiscoverAuthorityPayload,
  parseHnAlgoliaStories,
  parseKoreanTechBlogsMarkdown,
  parseLobstersStories,
  parseOpmlFeeds,
  parseSmallwebDomainIndex,
  parseTidingsFeedsJson,
  parseTimqianBlogsCsv,
  parseYamadashyFeedInfoList,
  runRollingLivenessProbe,
  sanitizeBareAmpersands,
  syncLiveFeedDirectory,
} from "../directory-sync.ts";
import worker from "../index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

function createMemoryR2(initial = {}) {
  const store = new Map(Object.entries(initial));
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const val = store.get(key);
      const raw = typeof val === "string" ? val : JSON.stringify(val);
      return {
        key,
        size: raw.length,
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

describe("Dynamic Authoritative Feed Directory Sync & Scoring Engine (PR 2/3)", () => {
  it("shared/feed-directory-config.json is 100% pure-structural with zero hardcoded publications/item_ids, 8 generic route_builders, 6 language-agnostic topic recipes, and compliant licenses", () => {
    const rawText = fs.readFileSync(path.join(REPO_ROOT, "shared/feed-directory-config.json"), "utf8");
    assert.equal(rawText.includes("sparkles"), false, "Config must never contain sparkles icon");
    assert.equal(rawText.includes('"item_ids"'), false, "Config must contain ZERO hardcoded item_ids");
    assert.equal(rawText.includes('"items"'), false, "Config must contain ZERO hardcoded publication items");

    const cfg = getFeedDirectoryConfig();
    assert.equal(cfg.contract_version, 1);
    assert.equal(cfg.route_builders.length, 8);
    assert.deepEqual(
      cfg.route_builders.map((b) => b.id),
      [
        "youtube-handle",
        "github-releases",
        "bilibili-space",
        "telegram-channel",
        "mastodon-account",
        "bluesky-profile",
        "reddit-subreddit",
        "substack-publication",
      ]
    );
    for (const builder of cfg.route_builders) {
      assert.ok(builder.route_template.includes("{input}"), `Missing {input} in ${builder.id}`);
      assert.equal(builder.icon.includes("sparkles"), false);
    }

    // Exact 6 purely language-agnostic Topic Starter Pack recipes (#144)
    assert.equal(cfg.starter_pack_recipes.length, 6);
    assert.deepEqual(
      cfg.starter_pack_recipes.map((r) => r.id),
      ["ai-frontier", "engineering", "deep-essays", "podcasts", "news-business", "design-culture"]
    );
    const requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"];
    const allowedTokens = new Set(STARTER_PACK_ACCENT_TOKENS);
    for (const recipe of cfg.starter_pack_recipes) {
      assert.equal(recipe.icon.includes("sparkles"), false);
      assert.ok(allowedTokens.has(recipe.accent_token), `Invalid accent_token on ${recipe.id}`);
      assert.equal(recipe.max_items, 8);
      assert.equal(recipe.max_per_domain, 1);
      assert.deepEqual(recipe.languages, [], `Recipe ${recipe.id} must be language-agnostic`);
      for (const loc of requiredLocales) {
        assert.ok(recipe.title[loc]?.trim(), `Missing title.${loc} on ${recipe.id}`);
        assert.ok(recipe.subtitle[loc]?.trim(), `Missing subtitle.${loc} on ${recipe.id}`);
      }
      // Guard against region/language-branded starter pack titles
      assert.doesNotMatch(recipe.id, /chinese|east-asian|japanese|korean|french|spanish|zh-hant/i);
    }

    // Strict license compliance: official_api | MIT | CC0-1.0 ONLY
    assert.ok(cfg.authoritative_sources_manifest.length >= 18);
    for (const src of cfg.authoritative_sources_manifest) {
      assert.ok(
        ALLOWED_MANIFEST_LICENSES.has(src.license),
        `Disallowed license '${src.license}' on manifest source ${src.id}`
      );
      assert.ok(src.refresh_hours === 6 || src.refresh_hours === 24);
    }
  });

  it("parses timqian/chinese-independent-blogs CSV (RFC-4180 quotes, .tw -> zh-Hant, proxy stripping)", () => {
    const csv = [
      "Introduction, Address, RSS feed, tags",
      '"Indie Tech, Notes", https://indie.example.cn/, https://indie.example.cn/feed.xml, 编程; 前端; 开源',
      "Taipei Essays, https://essays.example.tw/, https://essays.example.tw/atom.xml, 隨筆; 設計",
      "Proxy Feed, https://bad.example.cn/, https://rsshub.app/bad/feed, 科技",
      "Private SSRF, http://127.0.0.1/, http://127.0.0.1/feed.xml, 科技",
    ].join("\r\n");

    const parsed = parseTimqianBlogsCsv(csv);
    assert.equal(parsed.length, 2);
    assert.equal(parsed[0].title, "Indie Tech, Notes");
    assert.equal(parsed[0].language, "zh-Hans");
    assert.equal(parsed[0].source_kind, "writer");
    assert.ok(parsed[0].categories.includes("engineering"));
    assert.ok(parsed[0].categories.includes("writers"));

    assert.equal(parsed[1].title, "Taipei Essays");
    assert.equal(parsed[1].language, "zh-Hant");
    assert.ok(parsed[1].categories.includes("design"));
  });

  it("parses fuxiaoai/tidings-rss JSON and strictly strips third-party proxy hosts (rsshub.bestblogs.dev, wechat2rss.*, rsshub.app)", () => {
    assert.equal(isThirdPartyFeedProxyUrl("https://rsshub.bestblogs.dev/wechat/123"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://wechat2rss.xlab.app/feed/abc.xml"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://rsshub.app/sspai/index"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://blog.example.org/feed.xml"), false);

    const payload = {
      version: 1,
      feeds: [
        {
          title: "Direct AI Blog",
          feed_url: "https://ai.example.org/rss.xml",
          site_url: "https://ai.example.org",
          category: "Artificial Intelligence",
          language: "en",
          latest_item_at: "2026-12-18T10:00:00Z",
          description: "Artificial Intelligence 订阅源",
        },
        {
          title: "中文独立观察",
          feed_url: "https://zh.example.org/feed.xml",
          site_url: "https://zh.example.org",
          category: "设计",
          language: "zh-Hans",
          description: "关于产品与设计工艺",
        },
        {
          title: "Proxy Bestblogs",
          feed_url: "https://rsshub.bestblogs.dev/mp/123",
          site_url: "https://mp.weixin.qq.com",
          language: "zh-Hans",
        },
        {
          title: "Proxy WeChat2RSS",
          feed_url: "https://wechat2rss.example.com/feed/999.xml",
          site_url: "https://mp.weixin.qq.com",
          language: "zh-Hans",
        },
        {
          title: "Proxy Public RSSHub",
          feed_url: "https://rsshub.app/zhihu/daily",
          site_url: "https://zhihu.com",
          language: "zh-Hans",
        },
      ],
    };

    const parsed = parseTidingsFeedsJson(payload);
    assert.equal(parsed.length, 2);
    assert.equal(parsed[0].title, "Direct AI Blog");
    assert.equal(parsed[0].language, "en");
    assert.equal(parsed[0].subtitle, "Artificial Intelligence");
    assert.equal(parsed[0].last_published_at, "2026-12-18T10:00:00.000Z");
    assert.equal(parsed[1].title, "中文独立观察");
    assert.ok(parsed[1].categories.includes("design"));
  });

  it("parses yamadashy/tech-blog-rss-feed TS list while skipping commented-out dead feeds", () => {
    const tsSource = `
export const FEED_INFO_LIST = createFeedInfoList([
  // ['Dead Co', 'https://dead.example.jp/feed'], // 404 excluded
  /* ['Block Commented', 'https://block.example.jp/feed'], */
  ['Alpha Tech', 'https://tech.alpha.co.jp/feed'],
  ["Beta Engineering", "https://zenn.dev/p/beta/feed"],
]);
`;
    const parsed = parseYamadashyFeedInfoList(tsSource);
    assert.equal(parsed.length, 2);
    assert.equal(parsed[0].title, "Alpha Tech");
    assert.equal(parsed[0].feed_url, "https://tech.alpha.co.jp/feed");
    assert.equal(parsed[0].language, "ja");
    assert.ok(parsed[0].categories.includes("engineering"));
    assert.equal(parsed[1].title, "Beta Engineering");
  });

  it("sanitizes bare & and strips XXE DOCTYPE before parsing plenaryapp & tuan3w OPML files", () => {
    const rawOpml = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE opml [<!ENTITY xxe "bad">]>
<opml version="1.0">
  <body>
    <outline text="Tech & Science" title="Tech & Science">
      <outline text="R&D Journal" title="R&D Journal" description="Science & Engineering notes" xmlUrl="https://rd.example.fr/rss?cat=1&lang=fr" htmlUrl="https://rd.example.fr" type="rss" />
      <outline text="Bad Proxy" xmlUrl="https://rsshub.app/bad/route" type="rss" />
    </outline>
  </body>
</opml>`;

    const sanitized = sanitizeBareAmpersands(rawOpml);
    assert.ok(sanitized.includes("Tech &amp; Science"));
    assert.ok(sanitized.includes("cat=1&amp;lang=fr"));

    const parsed = parseOpmlFeeds(rawOpml, {
      defaultLanguage: "fr",
      sourceId: "plenaryapp_awesome_rss",
      defaultCategories: ["news"],
    });
    assert.equal(parsed.length, 1);
    assert.equal(parsed[0].title, "R&D Journal");
    assert.equal(parsed[0].feed_url, "https://rd.example.fr/rss?cat=1&lang=fr");
    assert.equal(parsed[0].language, "fr");
    assert.ok(parsed[0].categories.includes("science"));
  });

  it("parses kagisearch/smallweb domain index (multi-tenant safe) and maczniak Korean tech blog Markdown", () => {
    const smallwebTxt = [
      "# comment line",
      "https://solo.example.org/atom.xml",
      "https://alice.github.io/feed.xml",
      "https://tech.kr-company.kr/rss.xml",
      "http://127.0.0.1/bad.xml",
    ].join("\n");

    const idx = parseSmallwebDomainIndex(smallwebTxt);
    assert.equal(lookupDomainInIndex(idx, "solo.example.org"), "https://solo.example.org/atom.xml");
    assert.equal(lookupDomainInIndex(idx, "blog.solo.example.org"), "https://solo.example.org/atom.xml");
    assert.equal(lookupDomainInIndex(idx, "alice.github.io"), "https://alice.github.io/feed.xml");
    // Multi-tenant safety: another user on github.io must NEVER resolve to alice.github.io!
    assert.equal(lookupDomainInIndex(idx, "bob.github.io"), null);

    const krMd = [
      "# awesome-korean-techblog",
      "* [KR Medium Pub](https://medium.com/kr-eng) (KR Engineering)",
      "* [KR Velog](https://velog.io/@krdev) (KR Dev)",
      "* [KR Tistory](https://krdev.tistory.com/) (Tistory Blog)",
      "* [KR Indexed](https://tech.kr-company.kr/) (Indexed Blog)",
      "* [Unresolved Corp](https://no-feed-known.example.kr/) (No RSS)",
    ].join("\n");

    const parsedKr = parseKoreanTechBlogsMarkdown(krMd, idx);
    assert.equal(parsedKr.length, 4);
    assert.equal(parsedKr[0].feed_url, "https://medium.com/feed/kr-eng");
    assert.equal(parsedKr[1].feed_url, "https://v2.velog.io/rss/krdev");
    assert.equal(parsedKr[2].feed_url, "https://krdev.tistory.com/rss");
    assert.equal(parsedKr[3].feed_url, "https://tech.kr-company.kr/rss.xml");
    assert.ok(parsedKr.every((c) => c.language === "ko"));
  });

  it("parses HN Algolia, Lobsters, Journal du Hacker (object submitter_user), Hatena/Kagi/GeekNews RSS/Atom via canonical feedsmith parser, and Discover authority API", async () => {
    const hnSignals = parseHnAlgoliaStories({
      hits: [
        {
          title: "Deep dive into Rust SQLite internals",
          url: "https://systems.example.org/post/1",
          points: 340,
          created_at: "2026-12-19T12:00:00Z",
        },
        {
          title: "Second post from same blog",
          url: "https://systems.example.org/post/2",
          points: 180,
          created_at: "2026-12-19T16:00:00Z",
        },
      ],
    });
    assert.equal(hnSignals.length, 1);
    assert.equal(hnSignals[0].domain, "systems.example.org");
    assert.equal(hnSignals[0].points, 520);
    assert.equal(hnSignals[0].hits, 2);
    assert.equal(hnSignals[0].badge, "HN Top");

    const lobstersSignals = parseLobstersStories(
      [
        {
          title: "Kernel scheduling notes",
          url: "https://kernel.example.org/sched",
          score: 42,
          tags: ["linux", "rust"],
          created_at: "2026-12-19T10:00:00Z",
          submitter_user: "alice",
        },
      ],
      { sourceId: "lobsters", badge: "Lobsters", defaultLanguage: "en" }
    );
    assert.equal(lobstersSignals.length, 1);
    assert.ok(lobstersSignals[0].categories.includes("engineering"));

    const jdhSignals = parseLobstersStories(
      [
        {
          title: "Architecture Rust en production",
          url: "https://blog.example.fr/rust-prod",
          score: 12,
          tags: ["dev", "intelligence artificielle"],
          created_at: "2026-12-19T10:00:00Z",
          submitter_user: { username: "camille", karma: 500 },
        },
      ],
      { sourceId: "journalduhacker", badge: "Journal du Hacker", defaultLanguage: "fr" }
    );
    assert.equal(jdhSignals.length, 1);
    assert.equal(jdhSignals[0].language, "fr");
    assert.equal(jdhSignals[0].badge, "Journal du Hacker");

    const hatenaXml = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel>
  <title>はてなブックマーク - 人気エントリー - テクノロジー</title>
  <link>https://b.hatena.ne.jp/hotentry/it</link>
  <description>テクノロジーの人気エントリー</description>
  <item>
    <title>Production Postgres Tuning</title>
    <link>https://tech.alpha.co.jp/postgres-tuning</link>
    <pubDate>Fri, 18 Dec 2026 10:00:00 GMT</pubDate>
  </item>
</channel></rss>`;
    const parsedHatena = parseAuthorityFeedSource(hatenaXml, "https://b.hatena.ne.jp/hotentry/it.rss", {
      sourceId: "hatena_hotentry",
      badge: "Hatena IT",
      language: "ja",
      defaultCategories: ["ai-tech", "engineering"],
      registerSelfAsFeed: true,
      now: new Date("2026-12-20T00:00:00Z"),
    });
    assert.ok(parsedHatena.selfCandidate);
    assert.equal(parsedHatena.selfCandidate.recent_posts_7d, 1);
    assert.equal(parsedHatena.domainSignals.length, 1);
    assert.equal(parsedHatena.domainSignals[0].domain, "tech.alpha.co.jp");

    // Discover internal authority API parser (preserves real anonymous subscriber_count >= 2 only)
    const discoverParsed = parseDiscoverAuthorityPayload({
      generated_at: "2026-12-20T00:00:00Z",
      sources: [
        {
          feed_url: "https://science.example.org/feed.xml",
          site_url: "https://science.example.org",
          site_domain: "science.example.org",
          title: "Science Longform",
          subtitle: "Deep science reporting",
          language: "en",
          categories: ["science"],
          source_kind: "feed",
          transport: "direct_rss",
          avg_quality_score: 0.91,
          recent_posts_7d: 5,
          last_published_at: "2026-12-19T12:00:00Z",
          trend_hits_30d: 4,
          active_subscribers: 18,
          authority_score: 88,
        },
        {
          feed_url: "https://single-sub.example.org/feed.xml",
          site_url: "https://single-sub.example.org",
          site_domain: "single-sub.example.org",
          title: "Single Sub Blog",
          subtitle: "",
          language: "en",
          categories: ["engineering"],
          active_subscribers: 1,
          authority_score: 60,
        },
      ],
      writers: [
        {
          id: "11111111-1111-1111-1111-111111111111",
          name: "Dr. Elena Vance",
          domain: "elenavance.example.org",
          publication: "Vance Lab Notes",
          bio: "Computational biology essays",
          feed_url: "https://elenavance.example.org/rss.xml",
          site_url: "https://elenavance.example.org",
          language: "en",
          categories: ["writers", "science"],
          article_count: 14,
          recent_posts_30d: 3,
          last_published_at: "2026-12-18T00:00:00Z",
          authority_score: 82,
        },
      ],
    });
    assert.equal(discoverParsed.sources.length, 2);
    assert.equal(discoverParsed.sources[0].subscriber_count, 18);
    assert.equal(discoverParsed.sources[1].subscriber_count, null, "subscriber_count < 2 must be null");
    assert.equal(discoverParsed.writers.length, 1);
    assert.equal(discoverParsed.writers[0].author_id, "11111111-1111-1111-1111-111111111111");
    assert.equal(discoverParsed.writers[0].source_kind, "writer");

    // Graceful no-op when Discover backend is unavailable or secret missing
    const noOpEmpty = await fetchDiscoverDirectoryAuthority({});
    assert.deepEqual(noOpEmpty, { sources: [], writers: [] });
    const noOp503 = await fetchDiscoverDirectoryAuthority(
      { BACKEND_ORIGIN: "https://backend.example", WORKER_SHARED_SECRET: "test-sec" },
      async () => new Response("Unavailable", { status: 503 })
    );
    assert.deepEqual(noOp503, { sources: [], writers: [] });
  });

  it("fetchApplePodcastsChartsForStorefront merges Top 50 + Genre charts, resolves feedUrls via batched Lookup, and filters SSRF", async () => {
    const requestedUrls = [];
    const mockFetch = async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: {
            results: [
              { id: "1001", name: "Show One", artistName: "Host A", url: "https://podcasts.apple.com/us/podcast/show-one/id1001", genres: [{ name: "Technology" }] },
              { id: "1002", name: "Unsafe SSRF", artistName: "Bad", url: "https://podcasts.apple.com/us/podcast/bad/id1002" },
            ],
          },
        });
      }
      if (url.includes("itunes.apple.com/us/rss/toppodcasts/limit=25/genre=1318/json")) {
        return Response.json({
          feed: {
            entry: [
              {
                id: { label: "https://podcasts.apple.com/us/podcast/tech-show/id1003", attributes: { "im:id": "1003" } },
                "im:name": { label: "Tech Genre #1" },
                "im:artist": { label: "Tech Network" },
                category: { attributes: { label: "Technology" } },
              },
            ],
          },
        });
      }
      if (url.includes("itunes.apple.com/lookup")) {
        return Response.json({
          results: [
            { collectionId: 1001, collectionName: "Show One", artistName: "Host A", feedUrl: "https://feeds.example.org/show-one.xml", primaryGenreName: "Technology" },
            { collectionId: 1002, collectionName: "Unsafe SSRF", artistName: "Bad", feedUrl: "http://127.0.0.1:8080/internal.xml" },
            { collectionId: 1003, collectionName: "Tech Genre #1", artistName: "Tech Network", feedUrl: "https://feeds.example.org/tech-genre.xml", primaryGenreName: "Technology" },
          ],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const items = await fetchApplePodcastsChartsForStorefront("us", { fetchImpl: mockFetch, includeGenres: true });
    assert.equal(items.length, 2);
    assert.equal(items[0].source_badge, "Apple Podcasts #1");
    assert.equal(items[0].subscriber_count, null);
    assert.ok(items.some((i) => i.feed_url === "https://feeds.example.org/tech-genre.xml" && i.categories.includes("ai-tech")));
    assert.equal(items.some((i) => i.feed_url.includes("127.0.0.1")), false);
    assert.ok(requestedUrls.some((u) => u.includes("genre=1318")));
  });

  it("fetchRssHubContainerPopularRoutes uses real /api/category/{popular,programming,new-media} + /api/namespace fallback (NEVER dead /api/routes!) and explicitly stops container", async () => {
    const calledPaths = [];
    let stopCalled = false;
    const mockContainer = {
      idFromName: () => ({}),
      get: () => ({
        fetch: async (req) => {
          const u = new URL(req.url);
          calledPaths.push(`${req.method} ${u.pathname}`);
          if (req.method === "POST" && u.pathname === "/__internal/stop") {
            stopCalled = true;
            return Response.json({ stopped: true, active_requests: 0 });
          }
          if (u.pathname === "/api/category/popular") {
            return Response.json({
              github: {
                name: "GitHub",
                url: "github.com",
                lang: "en",
                categories: ["programming", "popular"],
                routes: {
                  "/trending": {
                    name: "Trending",
                    example: "/github/trending/daily/any",
                    description: "Daily trending repos",
                    features: { requireConfig: false },
                  },
                },
              },
            });
          }
          if (u.pathname === "/api/category/programming") {
            return Response.json({
              gated: {
                name: "Gated",
                url: "gated.example.com",
                lang: "en",
                routes: {
                  "/secret": { example: "/gated/secret", features: { requireConfig: [{ name: "TOKEN" }] } },
                },
              },
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      }),
    };

    const routes = await fetchRssHubContainerPopularRoutes({ RSSHUB_CONTAINER: mockContainer });
    assert.equal(routes.length, 1);
    assert.equal(routes[0].feed_url, "rsshub://github/trending/daily/any");
    assert.equal(routes[0].source_badge, "RSSHub Popular");
    assert.equal(stopCalled, true, "RssHubContainer must be stopped after background sync");
    assert.equal(
      calledPaths.some((p) => p.includes("/api/routes")),
      false,
      "Must NEVER call dead /api/routes endpoint"
    );
    assert.ok(calledPaths.includes("GET /api/category/popular"));
    assert.ok(calledPaths.includes("GET /api/category/programming"));
    assert.ok(calledPaths.includes("GET /api/category/new-media"));

    // Verify fallback to /api/namespace when all 3 category endpoints 404
    const fallbackPaths = [];
    let fallbackStopCalled = false;
    const fallbackContainer = {
      idFromName: () => ({}),
      get: () => ({
        fetch: async (req) => {
          const u = new URL(req.url);
          fallbackPaths.push(u.pathname);
          if (req.method === "POST" && u.pathname === "/__internal/stop") {
            fallbackStopCalled = true;
            return Response.json({ stopped: true });
          }
          if (u.pathname === "/api/namespace") {
            return Response.json({
              arxiv: {
                name: "arXiv",
                url: "arxiv.org",
                lang: "en",
                categories: ["journal"],
                routes: { "/cs": { name: "CS", example: "/arxiv/cs.AI" } },
              },
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      }),
    };
    const fbRoutes = await fetchRssHubContainerPopularRoutes({ RSSHUB_CONTAINER: fallbackContainer });
    assert.equal(fbRoutes.length, 1);
    assert.equal(fbRoutes[0].feed_url, "rsshub://arxiv/cs.AI");
    assert.ok(fallbackPaths.includes("/api/namespace"));
    assert.equal(fallbackStopCalled, true);
  });

  it("runRollingLivenessProbe uses If-None-Match / If-Modified-Since, counts 7d posts, ignores 429, and drops consecutive_failures >= 3", async () => {
    const now = new Date("2026-12-20T00:00:00Z");
    const sentHeaders = new Map();
    const candidates = [
      {
        title: "Fresh Feed",
        subtitle: "fresh.example.org",
        feed_url: "https://fresh.example.org/feed.xml",
        site_url: "https://fresh.example.org",
        site_domain: "fresh.example.org",
        language: "en",
        categories: ["engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
      {
        title: "Cached 304 Feed",
        subtitle: "cached.example.org",
        feed_url: "https://cached.example.org/feed.xml",
        site_url: "https://cached.example.org",
        site_domain: "cached.example.org",
        language: "en",
        categories: ["engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
      {
        title: "Dying Feed",
        subtitle: "dead.example.org",
        feed_url: "https://dead.example.org/feed.xml",
        site_url: "https://dead.example.org",
        site_domain: "dead.example.org",
        language: "en",
        categories: ["engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
      {
        title: "Rate Limited Feed",
        subtitle: "rl.example.org",
        feed_url: "https://rl.example.org/feed.xml",
        site_url: "https://rl.example.org",
        site_domain: "rl.example.org",
        language: "en",
        categories: ["engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
    ];

    const initialProbeState = {
      schema_version: 1,
      updated_at: "2026-12-19T00:00:00Z",
      entries: {
        "https://cached.example.org/feed.xml": {
          etag: '"v42"',
          last_modified: "Thu, 17 Dec 2026 00:00:00 GMT",
          last_probed_at: "2026-12-18T00:00:00Z",
          consecutive_failures: 1,
          recent_posts_7d: 2,
          last_published_at: "2026-12-18T12:00:00Z",
        },
        "https://dead.example.org/feed.xml": {
          last_probed_at: "2026-12-18T00:00:00Z",
          consecutive_failures: 2,
        },
      },
    };

    const mockFetch = async (input, init) => {
      const url = String(input);
      sentHeaders.set(url, init?.headers || {});
      if (url.includes("fresh.example.org")) {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel><title>Fresh Engineering</title><link>https://fresh.example.org</link><item><title>P1</title><link>https://fresh.example.org/1</link><pubDate>Sat, 19 Dec 2026 10:00:00 GMT</pubDate></item><item><title>P2</title><link>https://fresh.example.org/2</link><pubDate>Fri, 18 Dec 2026 10:00:00 GMT</pubDate></item></channel></rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml", ETag: '"fresh-1"' } }
        );
      }
      if (url.includes("cached.example.org")) {
        return new Response(null, { status: 304, headers: { ETag: '"v42"' } });
      }
      if (url.includes("dead.example.org")) {
        return new Response("Gone", { status: 410 });
      }
      if (url.includes("rl.example.org")) {
        return new Response("Too Many Requests", { status: 429 });
      }
      return new Response("Not Found", { status: 404 });
    };

    const probeResult = await runRollingLivenessProbe(candidates, initialProbeState, {
      batchSize: 10,
      fetchImpl: mockFetch,
      now,
    });
    assert.equal(probeResult.probedCount, 4);
    assert.equal(sentHeaders.get("https://cached.example.org/feed.xml")["If-None-Match"], '"v42"');
    assert.equal(
      sentHeaders.get("https://cached.example.org/feed.xml")["If-Modified-Since"],
      "Thu, 17 Dec 2026 00:00:00 GMT"
    );
    assert.equal(probeResult.probeState.entries["https://cached.example.org/feed.xml"].consecutive_failures, 0);
    assert.equal(probeResult.probeState.entries["https://fresh.example.org/feed.xml"].recent_posts_7d, 2);
    assert.equal(probeResult.probeState.entries["https://dead.example.org/feed.xml"].consecutive_failures, 3);
    assert.equal(probeResult.probeState.entries["https://rl.example.org/feed.xml"].consecutive_failures, 0);

    const ranked = buildRankedDirectoryItems(candidates, probeResult.probeState, now);
    assert.equal(ranked.droppedDeadCount, 1);
    assert.equal(ranked.items.some((i) => i.site_domain === "dead.example.org"), false);
    assert.equal(ranked.items.find((i) => i.site_domain === "fresh.example.org")?.recent_posts_7d, 2);
    assert.ok(ranked.items.some((i) => i.site_domain === "rl.example.org"));
  });

  it("computeDynamicAuthorityScore & assembleDynamicStarterPacks enforce fair ranking, 1 per domain, strict language isolation, and omit packs with < 3 live items", () => {
    const now = new Date("2026-12-20T00:00:00Z");
    const highScore = computeDynamicAuthorityScore(
      {
        bestChartRank: 1,
        trendPoints: 0,
        trendHits: 0,
        trendSourcesCount: 0,
        dbAuthorityScore: null,
        avgQualityScore: null,
        provenanceCount: 2,
        isOfficialAggregator: false,
        hasRssHubPopular: false,
        hasPopularRssHubTag: false,
        recentPosts7d: 4,
        lastPublishedAt: "2026-12-19T00:00:00Z",
        subscriberCount: 16,
        consecutiveFailures: 0,
      },
      now
    );
    const staleScore = computeDynamicAuthorityScore(
      {
        bestChartRank: null,
        trendPoints: 0,
        trendHits: 0,
        trendSourcesCount: 0,
        dbAuthorityScore: null,
        avgQualityScore: null,
        provenanceCount: 1,
        isOfficialAggregator: false,
        hasRssHubPopular: false,
        hasPopularRssHubTag: false,
        recentPosts7d: 0,
        lastPublishedAt: "2024-01-01T00:00:00Z",
        subscriberCount: null,
        consecutiveFailures: 1,
      },
      now
    );
    assert.ok(highScore > staleScore && highScore <= 100 && staleScore >= 0);

    const cfg = getFeedDirectoryConfig();
    const liveItems = [
      // 4 EN ai-tech items, two on the SAME registrable domain (dup-pub.example) to verify max_per_domain=1
      { id: "en-ai-1", title: "EN AI 1", subtitle: "s", feed_url: "https://dup-pub.example/ai-1.xml", fallback_feed_url: null, site_url: "https://dup-pub.example", site_domain: "dup-pub.example", language: "en", categories: ["ai-tech", "popular"], source_kind: "feed", transport: "direct_rss", featured_rank: 1, rank: 1, authority_score: 92, subscriber_count: null, provenance_sources: ["hn_algolia"] },
      { id: "en-ai-2", title: "EN AI 2 Same Domain", subtitle: "s", feed_url: "https://blog.dup-pub.example/ai-2.xml", fallback_feed_url: null, site_url: "https://blog.dup-pub.example", site_domain: "blog.dup-pub.example", language: "en", categories: ["ai-tech"], source_kind: "feed", transport: "direct_rss", featured_rank: 2, rank: 2, authority_score: 90, subscriber_count: null, provenance_sources: ["hn_algolia"] },
      { id: "en-ai-3", title: "EN AI 3", subtitle: "s", feed_url: "https://two-pub.example/rss.xml", fallback_feed_url: null, site_url: "https://two-pub.example", site_domain: "two-pub.example", language: "en", categories: ["ai-tech"], source_kind: "feed", transport: "direct_rss", featured_rank: 3, rank: 3, authority_score: 85, subscriber_count: null, provenance_sources: ["discover_authority"] },
      { id: "en-ai-4", title: "EN AI 4", subtitle: "s", feed_url: "https://three-pub.example/rss.xml", fallback_feed_url: null, site_url: "https://three-pub.example", site_domain: "three-pub.example", language: "en", categories: ["ai-tech"], source_kind: "feed", transport: "direct_rss", featured_rank: 4, rank: 4, authority_score: 80, subscriber_count: null, provenance_sources: ["lobsters"] },
      // 3 EN Apple Podcasts all with site_domain=podcasts.apple.com (multi-tenant safe!)
      { id: "en-pod-1", title: "Pod 1", subtitle: "s", feed_url: "https://feeds.simplecast.com/p1", fallback_feed_url: null, site_url: "https://podcasts.apple.com/us/podcast/p1/id1", site_domain: "podcasts.apple.com", language: "en", categories: ["podcasts"], source_kind: "podcast", transport: "direct_rss", featured_rank: 1, rank: 1, authority_score: 88, subscriber_count: null, provenance_sources: ["apple_podcasts_top"] },
      { id: "en-pod-2", title: "Pod 2", subtitle: "s", feed_url: "https://feeds.megaphone.fm/p2", fallback_feed_url: null, site_url: "https://podcasts.apple.com/us/podcast/p2/id2", site_domain: "podcasts.apple.com", language: "en", categories: ["podcasts"], source_kind: "podcast", transport: "direct_rss", featured_rank: 2, rank: 2, authority_score: 84, subscriber_count: null, provenance_sources: ["apple_podcasts_top"] },
      { id: "en-pod-3", title: "Pod 3", subtitle: "s", feed_url: "https://feeds.transistor.fm/p3", fallback_feed_url: null, site_url: "https://podcasts.apple.com/us/podcast/p3/id3", site_domain: "podcasts.apple.com", language: "en", categories: ["podcasts"], source_kind: "podcast", transport: "direct_rss", featured_rank: 3, rank: 3, authority_score: 79, subscriber_count: null, provenance_sources: ["apple_podcasts_top"] },
      // Only 2 zh-Hans ai-tech items (< 3 minimum!) -> must OMIT ai-frontier for zh-Hans, NEVER backfill EN!
      { id: "zh-ai-1", title: "中文 AI 1", subtitle: "s", feed_url: "https://zh1-ai.example/rss.xml", fallback_feed_url: null, site_url: "https://zh1-ai.example", site_domain: "zh1-ai.example", language: "zh-Hans", categories: ["ai-tech"], source_kind: "feed", transport: "direct_rss", featured_rank: 1, rank: 1, authority_score: 86, subscriber_count: null, provenance_sources: ["tidings_rss"] },
      { id: "zh-ai-2", title: "中文 AI 2", subtitle: "s", feed_url: "https://zh2-ai.example/rss.xml", fallback_feed_url: null, site_url: "https://zh2-ai.example", site_domain: "zh2-ai.example", language: "zh-Hans", categories: ["ai-tech"], source_kind: "feed", transport: "direct_rss", featured_rank: 2, rank: 2, authority_score: 82, subscriber_count: null, provenance_sources: ["tidings_rss"] },
      // 3 zh-Hans deep-essays items -> MUST assemble deep-essays 100% in zh-Hans!
      { id: "zh-w-1", title: "中文作者 1", subtitle: "s", feed_url: "https://zhw1-pub.example/rss.xml", fallback_feed_url: null, site_url: "https://zhw1-pub.example", site_domain: "zhw1-pub.example", language: "zh-Hans", categories: ["writers", "culture"], source_kind: "writer", transport: "direct_rss", featured_rank: 1, rank: 1, authority_score: 85, subscriber_count: null, provenance_sources: ["timqian_chinese_indie_blogs"] },
      { id: "zh-w-2", title: "中文作者 2", subtitle: "s", feed_url: "https://zhw2-pub.example/rss.xml", fallback_feed_url: null, site_url: "https://zhw2-pub.example", site_domain: "zhw2-pub.example", language: "zh-Hans", categories: ["writers", "science"], source_kind: "writer", transport: "direct_rss", featured_rank: 2, rank: 2, authority_score: 81, subscriber_count: null, provenance_sources: ["timqian_chinese_indie_blogs"] },
      { id: "zh-w-3", title: "中文作者 3", subtitle: "s", feed_url: "https://zhw3-pub.example/rss.xml", fallback_feed_url: null, site_url: "https://zhw3-pub.example", site_domain: "zhw3-pub.example", language: "zh-Hans", categories: ["writers", "culture"], source_kind: "writer", transport: "direct_rss", featured_rank: 3, rank: 3, authority_score: 77, subscriber_count: null, provenance_sources: ["timqian_chinese_indie_blogs"] },
    ];

    // EN-only request: 100% EN items, max 1 per domain (en-ai-2 skipped!), podcasts has all 3 distinct Apple shows
    const enPacks = assembleDynamicStarterPacks(cfg.starter_pack_recipes, liveItems, { langs: ["en"] });
    const enAiPack = enPacks.find((p) => p.id === "ai-frontier");
    assert.ok(enAiPack);
    assert.deepEqual(enAiPack.item_ids, ["en-ai-1", "en-ai-3", "en-ai-4"]);
    assert.deepEqual(enAiPack.languages, ["en"]);
    assert.ok(enAiPack.items.every((i) => i.language === "en"));

    const enPodPack = enPacks.find((p) => p.id === "podcasts");
    assert.ok(enPodPack);
    assert.equal(enPodPack.items.length, 3);

    // zh-Hans-only request: deep-essays assembled 100% zh-Hans; ai-frontier OMITTED (< 3 items, zero EN backfill!)
    const zhPacks = assembleDynamicStarterPacks(cfg.starter_pack_recipes, liveItems, { langs: ["zh-Hans"] });
    assert.equal(zhPacks.some((p) => p.id === "ai-frontier"), false, "Must omit pack with < 3 live items instead of backfilling EN");
    assert.equal(zhPacks.some((p) => p.id === "podcasts"), false);
    const zhEssays = zhPacks.find((p) => p.id === "deep-essays");
    assert.ok(zhEssays);
    assert.deepEqual(zhEssays.languages, ["zh-Hans"]);
    assert.ok(zhEssays.items.every((i) => i.language === "zh-Hans"));
  });

  it("syncLiveFeedDirectory writes atomic R2 snapshots, maybeRunScheduledDirectorySync honors 6h/24h timestamps, and POST /v1/feeds/directory/refresh fails closed without X-Worker-Secret", async () => {
    const bucket = createMemoryR2();
    const now0 = new Date("2026-12-20T00:15:00Z");

    const mockFetch = async (input) => {
      const url = String(input);
      if (url.includes("kagisearch/smallweb")) {
        return new Response("https://smallweb-hero.example.org/atom.xml\nhttps://other.example.org/rss.xml\n", {
          status: 200,
          headers: { ETag: '"sw-1"' },
        });
      }
      if (url.includes("hn.algolia.com")) {
        return Response.json({
          hits: [
            { title: "AI compilers in Rust", url: "https://smallweb-hero.example.org/post-1", points: 420, created_at: "2026-12-19T18:00:00Z" },
          ],
        });
      }
      if (url.includes("timqian/chinese-independent-blogs")) {
        return new Response(
          "Introduction, Address, RSS feed, tags\n独立博客一, https://cn1.example.org, https://cn1.example.org/rss.xml, 编程\n独立博客二, https://cn2.example.org, https://cn2.example.org/rss.xml, 随笔\n独立博客三, https://cn3.example.org, https://cn3.example.org/rss.xml, 科学\n",
          { status: 200, headers: { ETag: '"tq-1"' } }
        );
      }
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: { results: [{ id: "501", name: "Top US Pod", artistName: "Host US", url: "https://podcasts.apple.com/us/podcast/top/id501" }] },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [{ collectionId: 501, collectionName: "Top US Pod", artistName: "Host US", feedUrl: "https://feeds.example.org/top-us.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const result = await syncLiveFeedDirectory(
      { CONTENT_BUCKET: bucket },
      { mode: "full", fetchImpl: mockFetch, now: now0, probeBatchSize: 0, maxDomainDiscoveryProbes: 0, storefronts: ["us"] }
    );

    assert.equal(result.snapshot.schema_version, DIRECTORY_LIVE_SCHEMA_VERSION);
    assert.ok(result.snapshot.items.length >= 5);
    assert.ok(bucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY));
    assert.ok(bucket.store.has(DIRECTORY_DOMAIN_INDEX_R2_KEY));
    assert.ok(bucket.store.has(DIRECTORY_PROBE_STATE_R2_KEY));
    assert.ok(bucket.store.has(DIRECTORY_REGISTRY_CACHE_R2_KEY));

    const hnBoosted = result.snapshot.items.find((i) => i.site_domain === "smallweb-hero.example.org");
    assert.ok(hnBoosted, "HN story domain must resolve via kagisearch/smallweb index");
    assert.equal(hnBoosted.source_badge, "HN Top");
    assert.ok(hnBoosted.provenance_sources?.includes("hn_algolia"));

    // Timestamp gating: 1h later -> fresh no-op
    const freshCheck = await maybeRunScheduledDirectorySync(
      { CONTENT_BUCKET: bucket },
      new Date(now0.getTime() + 60 * 60 * 1000),
      { fetchImpl: async () => { throw new Error("Should not fetch when fresh"); } }
    );
    assert.equal(freshCheck.ran, false);
    assert.equal(freshCheck.reason, "fresh");

    // 7h later -> runs realtime sync (reuses 24h registry cache!)
    const realtimeCheck = await maybeRunScheduledDirectorySync(
      { CONTENT_BUCKET: bucket },
      new Date(now0.getTime() + DIRECTORY_REALTIME_REFRESH_MS + 60_000),
      { fetchImpl: mockFetch }
    );
    assert.equal(realtimeCheck.ran, true);
    assert.equal(realtimeCheck.mode, "realtime");

    // 25h later -> runs full sync
    const fullCheck = await maybeRunScheduledDirectorySync(
      { CONTENT_BUCKET: bucket },
      new Date(now0.getTime() + DIRECTORY_REGISTRY_REFRESH_MS + 60_000),
      { fetchImpl: mockFetch }
    );
    assert.equal(fullCheck.ran, true);
    assert.equal(fullCheck.mode, "full");

    // POST /v1/feeds/directory/refresh fails closed (401) without valid X-Worker-Secret
    const unauthResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/feeds/directory/refresh", { method: "POST" }),
      { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "secret-xyz" },
      { waitUntil() {} }
    );
    assert.equal(unauthResp.status, 401);

    const wrongSecretResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/feeds/directory/refresh", {
        method: "POST",
        headers: { "X-Worker-Secret": "wrong-secret" },
      }),
      { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "secret-xyz" },
      { waitUntil() {} }
    );
    assert.equal(wrongSecretResp.status, 401);
  });

  it("mapWithConcurrency and syncLiveFeedDirectory strictly bound active outbound fetches <= 5 across registries, Apple, live sources, and probes", async () => {
    assert.equal(DIRECTORY_MAX_OUTBOUND_CONCURRENCY, 5);

    // 1. Standalone mapWithConcurrency bounds active work <= 5 and preserves order
    let activePool = 0;
    let maxActivePool = 0;
    const inputs = Array.from({ length: 20 }, (_, i) => i + 1);
    const settled = await mapWithConcurrency(inputs, 5, async (n) => {
      activePool += 1;
      maxActivePool = Math.max(maxActivePool, activePool);
      await new Promise((resolve) => setTimeout(resolve, 8));
      activePool -= 1;
      return n * 2;
    });
    assert.ok(maxActivePool <= 5 && maxActivePool >= 2, `Expected peak concurrency in [2..5], got ${maxActivePool}`);
    assert.deepEqual(
      settled.map((r) => (r.status === "fulfilled" ? r.value : -1)),
      inputs.map((n) => n * 2)
    );

    // 2. Full syncLiveFeedDirectory across 7 storefronts + 12 registries + live sources + probes NEVER exceeds 5 active outbound fetches
    let syncActive = 0;
    let syncMaxActive = 0;
    let totalFetches = 0;
    const bucket = createMemoryR2();
    const boundedFetch = async (input) => {
      const url = String(input);
      syncActive += 1;
      totalFetches += 1;
      syncMaxActive = Math.max(syncMaxActive, syncActive);
      try {
        await new Promise((resolve) => setTimeout(resolve, 6));
        if (url.includes("zenn.dev/feed")) {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>Zenn</title><link>https://zenn.dev</link><item><title>P</title><link>https://zenn.dev/a/1</link><pubDate>Sat, 19 Dec 2026 10:00:00 GMT</pubDate></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      } finally {
        syncActive -= 1;
      }
    };

    await syncLiveFeedDirectory(
      { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example", WORKER_SHARED_SECRET: "sec" },
      { mode: "full", fetchImpl: boundedFetch, probeBatchSize: 10, maxDomainDiscoveryProbes: 0 }
    );
    assert.ok(totalFetches >= 20, `Expected >= 20 outbound fetches in full sync, got ${totalFetches}`);
    assert.ok(
      syncMaxActive <= 5,
      `syncLiveFeedDirectory must NEVER exceed 5 simultaneous outbound fetches, peaked at ${syncMaxActive}`
    );

    // 3. runRollingLivenessProbe also bounds active probes <= 5
    let probeActive = 0;
    let probeMaxActive = 0;
    const probeCandidates = Array.from({ length: 14 }, (_, i) => ({
      title: `Feed ${i}`,
      subtitle: `f${i}.example.org`,
      feed_url: `https://f${i}.example.org/rss.xml`,
      site_url: `https://f${i}.example.org`,
      site_domain: `f${i}.example.org`,
      language: "en",
      categories: ["engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      provenance: "tuan3w_awesome_tech_rss",
    }));
    await runRollingLivenessProbe(
      probeCandidates,
      { schema_version: 1, updated_at: "2026-12-19T00:00:00Z", entries: {} },
      {
        batchSize: 14,
        fetchImpl: async () => {
          probeActive += 1;
          probeMaxActive = Math.max(probeMaxActive, probeActive);
          try {
            await new Promise((resolve) => setTimeout(resolve, 6));
            return new Response(null, { status: 304 });
          } finally {
            probeActive -= 1;
          }
        },
      }
    );
    assert.ok(probeMaxActive <= 5, `runRollingLivenessProbe peaked at ${probeMaxActive}, must be <= 5`);
  });

  it("DISCOVER_AUTHORITY_TIMEOUT_MS >= 15_000 and fetchDiscoverDirectoryAuthority logs structured console.warn on timeout and non-200", async () => {
    assert.ok(
      DISCOVER_AUTHORITY_TIMEOUT_MS >= 15_000,
      `DISCOVER_AUTHORITY_TIMEOUT_MS must be >= 15_000ms, got ${DISCOVER_AUTHORITY_TIMEOUT_MS}`
    );

    const warnings = [];
    const origWarn = console.warn;
    console.warn = (...args) => {
      warnings.push(args.map((a) => String(a)).join(" "));
    };
    try {
      // Non-200 HTTP warning
      const httpRes = await fetchDiscoverDirectoryAuthority(
        { BACKEND_ORIGIN: "https://django.example", WORKER_SHARED_SECRET: "sec" },
        async () => new Response("Bad Gateway", { status: 502 })
      );
      assert.deepEqual(httpRes, { sources: [], writers: [] });

      // Timeout abort warning (short test timeout)
      const timeoutRes = await fetchDiscoverDirectoryAuthority(
        { BACKEND_ORIGIN: "https://django.example", WORKER_SHARED_SECRET: "sec" },
        async (_url, init) =>
          new Promise((_resolve, reject) => {
            init?.signal?.addEventListener("abort", () => {
              const err = new Error("Aborted");
              err.name = "AbortError";
              reject(err);
            });
          }),
        new Date(),
        { timeoutMs: 25 }
      );
      assert.deepEqual(timeoutRes, { sources: [], writers: [] });
    } finally {
      console.warn = origWarn;
    }

    assert.ok(
      warnings.some((w) => w.includes("directory_discover_authority_http_error") && w.includes("502")),
      `Expected structured HTTP error warning, got: ${JSON.stringify(warnings)}`
    );
    assert.ok(
      warnings.some((w) => w.includes("directory_discover_authority_timeout")),
      `Expected structured timeout warning, got: ${JSON.stringify(warnings)}`
    );
  });

  it("Apple Podcasts batches <= 15 IDs with clean headers, falls back to iTunes RSS top chart and iTunes Search exact-ID on lookup 403, and logs structured warnings", async () => {
    assert.ok(APPLE_LOOKUP_BATCH_SIZE <= 15);

    const lookupUrls = [];
    const lookupHeaders = [];
    const warnings = [];
    const origWarn = console.warn;
    console.warn = (...args) => {
      warnings.push(args.map((a) => String(a)).join(" "));
    };

    try {
      // 1. Verify batching <= 15 IDs & clean headers on 20 entries
      const twentyEntries = Array.from({ length: 20 }, (_, i) => ({
        id: String(2000 + i),
        name: `Pod ${i}`,
        artistName: `Host ${i}`,
        url: `https://podcasts.apple.com/us/podcast/pod-${i}/id${2000 + i}`,
      }));
      await fetchApplePodcastsChartsForStorefront("us", {
        includeGenres: false,
        fetchImpl: async (input, init) => {
          const url = String(input);
          if (url.includes("rss.applemarketingtools.com")) {
            return Response.json({ feed: { results: twentyEntries } });
          }
          if (url.includes("itunes.apple.com/lookup")) {
            lookupUrls.push(url);
            lookupHeaders.push(init?.headers || {});
            const idParam = new URL(url).searchParams.get("id") || "";
            const ids = idParam.split(",").filter(Boolean);
            assert.ok(ids.length <= 15, `Apple lookup batch must be <= 15 IDs, got ${ids.length}`);
            return Response.json({
              results: ids.map((id) => ({
                collectionId: Number(id),
                collectionName: `Pod ${id}`,
                artistName: "Host",
                feedUrl: `https://feeds.example.org/pod-${id}.xml`,
              })),
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      });
      assert.equal(lookupUrls.length, 2, "20 entries must split into 2 lookup batches (15 + 5)");
      assert.equal(lookupHeaders[0]["Accept"], "application/json");
      assert.ok(lookupHeaders[0]["Accept-Language"]?.includes("en-US"));
      assert.equal(
        String(lookupHeaders[0]["User-Agent"] || "").includes("ReaderPod"),
        false,
        "Apple requests must use clean standard non-bot UA"
      );

      // 2. When rss.applemarketingtools.com fails AND lookup returns 403, fallback to iTunes RSS top chart + iTunes Search exact-ID!
      const fallbackItems = await fetchApplePodcastsChartsForStorefront("us", {
        includeGenres: false,
        fetchImpl: async (input) => {
          const url = String(input);
          if (url.includes("rss.applemarketingtools.com")) {
            return new Response("Forbidden", { status: 403 });
          }
          if (url.includes("itunes.apple.com/us/rss/toppodcasts/limit=25/json")) {
            return Response.json({
              feed: {
                entry: [
                  {
                    id: { label: "https://podcasts.apple.com/us/podcast/daily/id3001", attributes: { "im:id": "3001" } },
                    "im:name": { label: "Daily Fallback Show" },
                    "im:artist": { label: "News Network" },
                    category: { attributes: { label: "News" } },
                  },
                ],
              },
            });
          }
          if (url.includes("itunes.apple.com/lookup")) {
            return new Response("Forbidden", { status: 403 });
          }
          if (url.includes("itunes.apple.com/search") && url.includes("media=podcast")) {
            return Response.json({
              results: [
                {
                  collectionId: 9999,
                  collectionName: "Wrong Show",
                  feedUrl: "https://feeds.example.org/wrong.xml",
                },
                {
                  collectionId: 3001,
                  collectionName: "Daily Fallback Show",
                  artistName: "News Network",
                  feedUrl: "https://feeds.example.org/daily-fallback.xml",
                  primaryGenreName: "News",
                },
              ],
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      });
      assert.equal(fallbackItems.length, 1);
      assert.equal(fallbackItems[0].id, "apple-podcast-us-3001");
      assert.equal(fallbackItems[0].feed_url, "https://feeds.example.org/daily-fallback.xml");
    } finally {
      console.warn = origWarn;
    }

    assert.ok(
      warnings.some((w) => w.includes("directory_apple_lookup_http_error") && w.includes("403")),
      `Expected structured 403 warning on Apple lookup, got: ${JSON.stringify(warnings)}`
    );
  });

  it("fetchRssHubContainerPopularRoutes fetches primary paths concurrently within a shared 12s budget", async () => {
    assert.ok(RSSHUB_SYNC_TIMEOUT_MS <= 12_000);
    let concurrentCalls = 0;
    let maxConcurrentCalls = 0;
    let stopCalled = false;
    const mockContainer = {
      idFromName: () => ({}),
      get: () => ({
        fetch: async (req) => {
          const u = new URL(req.url);
          if (req.method === "POST" && u.pathname === "/__internal/stop") {
            stopCalled = true;
            return Response.json({ stopped: true });
          }
          concurrentCalls += 1;
          maxConcurrentCalls = Math.max(maxConcurrentCalls, concurrentCalls);
          await new Promise((resolve) => setTimeout(resolve, 35));
          concurrentCalls -= 1;
          if (u.pathname === "/api/category/popular") {
            return Response.json({
              github: {
                name: "GitHub",
                url: "github.com",
                lang: "en",
                categories: ["popular"],
                routes: { "/trending": { name: "Trending", example: "/github/trending/daily/any" } },
              },
            });
          }
          return Response.json({});
        },
      }),
    };

    const startMs = Date.now();
    const routes = await fetchRssHubContainerPopularRoutes({ RSSHUB_CONTAINER: mockContainer });
    const elapsedMs = Date.now() - startMs;
    assert.equal(routes.length, 1);
    assert.equal(stopCalled, true);
    assert.ok(maxConcurrentCalls >= 2, `Expected concurrent RSSHub category fetches, peaked at ${maxConcurrentCalls}`);
    assert.ok(elapsedMs < 100, `Concurrent 35ms fetches should finish well under serial 105ms, took ${elapsedMs}ms`);
  });

  it("fetchTextWithTimeout uses bounded streaming reads (cancels oversized feed stream at 1 MiB cap without OOM)", async () => {
    let chunksPulled = 0;
    let streamCancelled = false;
    const filler = new Uint8Array(128 * 1024).fill(32);
    const hugeFeedStream = new ReadableStream({
      pull(controller) {
        chunksPulled += 1;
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

    const bucket = createMemoryR2();
    await syncLiveFeedDirectory(
      { CONTENT_BUCKET: bucket },
      {
        mode: "fast_bootstrap",
        langs: ["ja"],
        storefronts: [],
        fetchImpl: async (input) => {
          if (String(input).includes("zenn.dev/feed")) {
            return new Response(hugeFeedStream, {
              status: 200,
              headers: { "Content-Type": "application/rss+xml" },
            });
          }
          return new Response("Not Found", { status: 404 });
        },
      }
    );
    assert.equal(streamCancelled, true, "Oversized feed stream must be cancelled at 1 MiB cap");
    assert.ok(chunksPulled <= 12, `Must cap streaming read near 1 MiB, pulled ${chunksPulled} chunks`);
  });
});
