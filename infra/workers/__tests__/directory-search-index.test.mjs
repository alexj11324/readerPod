import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  MAX_DOMAIN_INDEX_ENTRIES,
  MAX_SEARCH_INDEX_ENTRIES,
  buildSearchIndexSnapshot,
  readLiveDomainIndex,
  readLiveSearchIndex,
  syncLiveFeedDirectory,
} from "../directory-sync.ts";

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

describe("Multi-language Search Index & Domain Index Priority Sync", () => {
  it("buildSearchIndexSnapshot deduplicates, filters dirty/unsafe/proxy entries, produces deterministic IDs, and caps at MAX_SEARCH_INDEX_ENTRIES", () => {
    const nowIso = "2026-12-22T00:00:00.000Z";
    const candidates = [
      // Dirty title first for same feed_url must NOT block clean duplicate below
      {
        title: "https://sspai.com/feed",
        subtitle: "dirty",
        feed_url: "https://sspai.com/feed",
        site_url: "https://sspai.com",
        site_domain: "sspai.com",
        language: "zh-Hans",
        categories: ["ai-tech"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      {
        title: "少数派",
        subtitle: "<b>数字工具</b>、效率方法与生活方式",
        feed_url: "https://sspai.com/feed?ref=rss&b=2&a=1",
        site_url: "https://sspai.com",
        site_domain: "sspai.com",
        language: "zh_CN",
        categories: ["popular", "ai-tech", "科技", "design"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      // Duplicate canonical feed URL (reordered params + trailing slash + tracking query)
      {
        title: "少数派 Duplicate",
        subtitle: "duplicate",
        feed_url: "https://SSPAI.COM/feed/?a=1&b=2&source=test",
        site_url: "https://sspai.com",
        site_domain: "sspai.com",
        language: "zh-Hans",
        categories: ["ai-tech"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "timqian_chinese_indie_blogs",
      },
      // Distinct feed on same domain gets distinct deterministic ID
      {
        title: "少数派 Matrix",
        subtitle: "社区精选",
        feed_url: "https://sspai.com/matrix/feed",
        site_url: "https://sspai.com/matrix",
        site_domain: "sspai.com",
        language: "zh-Hant",
        categories: ["culture"],
        source_kind: "writer",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      // Unsafe site_url falls back safely to feed origin
      {
        title: "Safe Feed Unsafe Site",
        subtitle: "Fallback check",
        feed_url: "https://safe-fallback.example.org/rss.xml",
        site_url: "http://127.0.0.1/evil",
        site_domain: "127.0.0.1",
        language: "all",
        categories: ["engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
      // Rejected entries: empty title, Unknown author, raw URL, SSRF, RSSHub, third-party proxies
      {
        title: "   ",
        subtitle: "empty",
        feed_url: "https://empty.example.org/feed.xml",
        site_url: "https://empty.example.org",
        site_domain: "empty.example.org",
        language: "en",
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tuan3w_awesome_tech_rss",
      },
      {
        title: "Unknown author (mystery.example.org)",
        subtitle: "dirty",
        feed_url: "https://mystery.example.org/feed.xml",
        site_url: "https://mystery.example.org",
        site_domain: "mystery.example.org",
        language: "en",
        categories: [],
        source_kind: "writer",
        transport: "direct_rss",
        provenance: "timqian_chinese_indie_blogs",
      },
      {
        title: "SSRF Loopback",
        subtitle: "unsafe",
        feed_url: "http://127.0.0.1:8080/feed.xml",
        site_url: "http://127.0.0.1:8080",
        site_domain: "127.0.0.1",
        language: "en",
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      {
        title: "Public Proxy RSSHub",
        subtitle: "proxy",
        feed_url: "https://rsshub.app/sspai/index",
        site_url: "https://sspai.com",
        site_domain: "sspai.com",
        language: "zh-Hans",
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      {
        title: "Bestblogs Proxy",
        subtitle: "proxy",
        feed_url: "https://rsshub.bestblogs.dev/mp/123",
        site_url: "https://mp.weixin.qq.com",
        site_domain: "mp.weixin.qq.com",
        language: "zh-Hans",
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      {
        title: "WeChat2RSS Proxy",
        subtitle: "proxy",
        feed_url: "https://wechat2rss.xlab.app/feed/abc.xml",
        site_url: "https://mp.weixin.qq.com",
        site_domain: "mp.weixin.qq.com",
        language: "zh-Hans",
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        provenance: "tidings_rss",
      },
      {
        title: "RSSHub Scheme",
        subtitle: "non-http",
        feed_url: "rsshub://sspai/index",
        site_url: "https://sspai.com",
        site_domain: "sspai.com",
        language: "zh-Hans",
        categories: [],
        source_kind: "feed",
        transport: "rsshub",
        provenance: "tidings_rss",
      },
    ];

    const snap1 = buildSearchIndexSnapshot(candidates, nowIso);
    const snap2 = buildSearchIndexSnapshot(candidates, nowIso);

    assert.equal(snap1.schema_version, DIRECTORY_LIVE_SCHEMA_VERSION);
    assert.equal(snap1.generated_at, nowIso);
    assert.equal(snap1.items.length, 3);
    assert.deepEqual(snap1, snap2, "buildSearchIndexSnapshot must be 100% deterministic");

    const sspai = snap1.items[0];
    assert.ok(sspai.id.startsWith("reg-"));
    assert.equal(sspai.title, "少数派");
    assert.equal(sspai.subtitle, "数字工具、效率方法与生活方式");
    assert.equal(sspai.site_domain, "sspai.com");
    assert.equal(sspai.language, "zh-Hans");
    assert.deepEqual(sspai.categories, ["ai-tech", "design"]);
    assert.equal(sspai.source_kind, "feed");
    assert.equal(sspai.transport, "direct_rss");

    const matrix = snap1.items[1];
    assert.notEqual(matrix.id, sspai.id);
    assert.equal(matrix.language, "zh-Hant");
    assert.equal(matrix.source_kind, "writer");

    const fallback = snap1.items[2];
    assert.equal(fallback.site_domain, "safe-fallback.example.org");
    assert.equal(fallback.site_url, "https://safe-fallback.example.org");
    assert.equal(fallback.language, null);

    // Cap enforcement at MAX_SEARCH_INDEX_ENTRIES (10,000)
    assert.equal(MAX_SEARCH_INDEX_ENTRIES, 10_000);
    const bulk = Array.from({ length: MAX_SEARCH_INDEX_ENTRIES + 250 }, (_, i) => ({
      title: `Blog ${i}`,
      subtitle: `Sub ${i}`,
      feed_url: `https://b-${i}.example.org/feed.xml`,
      site_url: `https://b-${i}.example.org`,
      site_domain: `b-${i}.example.org`,
      language: "en",
      categories: ["engineering"],
      source_kind: "feed",
      transport: "direct_rss",
      provenance: "tuan3w_awesome_tech_rss",
    }));
    const capped = buildSearchIndexSnapshot(bulk, nowIso);
    assert.equal(capped.items.length, MAX_SEARCH_INDEX_ENTRIES);
  });

  it("readLiveSearchIndex handles missing, invalid, wrong-schema, and valid R2 payloads safely", async () => {
    assert.deepEqual(await readLiveSearchIndex(undefined), []);
    assert.deepEqual(await readLiveSearchIndex({}), []);

    const emptyBucket = createMemoryR2();
    assert.deepEqual(await readLiveSearchIndex({ CONTENT_BUCKET: emptyBucket }), []);

    const badJsonBucket = createMemoryR2({ [DIRECTORY_SEARCH_INDEX_R2_KEY]: "{not-valid-json" });
    assert.deepEqual(await readLiveSearchIndex({ CONTENT_BUCKET: badJsonBucket }), []);

    const wrongSchemaBucket = createMemoryR2({
      [DIRECTORY_SEARCH_INDEX_R2_KEY]: { schema_version: 99, generated_at: "2026-12-22T00:00:00Z", items: [] },
    });
    assert.deepEqual(await readLiveSearchIndex({ CONTENT_BUCKET: wrongSchemaBucket }), []);

    const mixedBucket = createMemoryR2({
      [DIRECTORY_SEARCH_INDEX_R2_KEY]: {
        schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
        generated_at: "2026-12-22T00:00:00Z",
        items: [
          {
            id: "reg-sspai-com-feed-12345678",
            title: "少数派",
            subtitle: "数字工具",
            feed_url: "https://sspai.com/feed",
            site_url: "https://sspai.com",
            site_domain: "sspai.com",
            language: "zh-Hans",
            categories: ["ai-tech"],
            source_kind: "feed",
            transport: "direct_rss",
          },
          { id: "", title: "Missing ID", feed_url: "https://bad.example.org/rss", site_domain: "bad.example.org" },
          null,
        ],
      },
    });
    const loaded = await readLiveSearchIndex({ CONTENT_BUCKET: mixedBucket });
    assert.equal(loaded.length, 1);
    assert.equal(loaded[0].title, "少数派");
    assert.equal(loaded[0].feed_url, "https://sspai.com/feed");
  });

  it("syncLiveFeedDirectory prevents >20,000 smallweb entries from truncating discoverAuthority & curated multi-language registries, persists v2-search-index.json, and keeps v2.json 100% authoritative", async () => {
    const bucket = createMemoryR2();
    const now0 = new Date("2026-12-22T01:00:00.000Z");

    // Generate 22,500 synthetic smallweb entries (> MAX_DOMAIN_INDEX_ENTRIES = 20,000),
    // including a Korean blog at line 21,500 so Korean markdown resolution against full smallweb is also proven!
    const smallwebLines = [];
    for (let i = 0; i < MAX_DOMAIN_INDEX_ENTRIES + 2_500; i += 1) {
      if (i === MAX_DOMAIN_INDEX_ENTRIES + 1_500) {
        smallwebLines.push("https://kr-late.example.kr/rss.xml");
      } else {
        smallwebLines.push(`https://sw-${i}.example.net/atom.xml`);
      }
    }
    const hugeSmallwebTxt = smallwebLines.join("\n");

    const mockFetch = async (input) => {
      const url = String(input);
      if (url.includes("kagisearch/smallweb")) {
        return new Response(hugeSmallwebTxt, { status: 200, headers: { ETag: '"sw-huge"' } });
      }
      if (url.includes("tidings-rss")) {
        return Response.json(
          {
            version: 1,
            feeds: [
              {
                title: "少数派",
                feed_url: "https://sspai.com/feed",
                site_url: "https://sspai.com",
                category: "科技",
                language: "zh-Hans",
                description: "数字工具、效率方法与生活方式",
              },
              {
                title: "Proxy Must Drop",
                feed_url: "https://rsshub.app/sspai/index",
                site_url: "https://sspai.com",
                language: "zh-Hans",
              },
            ],
          },
          { status: 200, headers: { ETag: '"tidings-1"' } }
        );
      }
      if (url.includes("timqian/chinese-independent-blogs")) {
        return new Response(
          [
            "Introduction, Address, RSS feed, tags",
            "中文独立开发者博客, https://cn-indie.example.cn/, https://cn-indie.example.cn/rss.xml, 编程; 开源",
          ].join("\n"),
          { status: 200, headers: { ETag: '"tq-1"' } }
        );
      }
      if (url.includes("yamadashy/tech-blog-rss-feed")) {
        return new Response(
          `export const FEED_INFO_LIST = createFeedInfoList([['日本語テックブログ', 'https://tech.jp-example.jp/feed']]);`,
          { status: 200, headers: { ETag: '"ym-1"' } }
        );
      }
      if (url.includes("plenaryapp/awesome-rss-feeds") && url.includes("France")) {
        return new Response(
          `<?xml version="1.0" encoding="UTF-8"?><opml version="1.0"><body><outline text="Tech"><outline text="Le Tech Journal" xmlUrl="https://tech.example.fr/rss.xml" htmlUrl="https://tech.example.fr" description="Actualités tech" type="rss" /></outline></body></opml>`,
          { status: 200 }
        );
      }
      if (url.includes("tuan3w/awesome-tech-rss")) {
        return new Response(
          `<?xml version="1.0" encoding="UTF-8"?><opml version="1.0"><body><outline text="Engineering"><outline text="Systems Engineering Notes" xmlUrl="https://syseng.example.dev/atom.xml" htmlUrl="https://syseng.example.dev" description="Distributed systems deep dives" type="rss" /></outline></body></opml>`,
          { status: 200, headers: { ETag: '"tuan-1"' } }
        );
      }
      if (url.includes("maczniak/awesome-korean-techblog")) {
        return new Response(
          [
            "# awesome-korean-techblog",
            "* [KR Late Smallweb Tech](https://kr-late.example.kr/) (한국 기술 블로그)",
            "* [KR Velog Dev](https://velog.io/@krdev) (개발 노트)",
          ].join("\n"),
          { status: 200, headers: { ETag: '"kr-1"' } }
        );
      }
      if (url.includes("/v1/discover/catalog/directory-authority")) {
        return Response.json({
          generated_at: now0.toISOString(),
          sources: [
            {
              feed_url: "https://auth-db.example.org/feed.xml",
              site_url: "https://auth-db.example.org",
              site_domain: "auth-db.example.org",
              title: "Authoritative DB Publication",
              subtitle: "Verified Discover DB source",
              language: "en",
              categories: ["ai-tech"],
              source_kind: "feed",
              transport: "direct_rss",
              authority_score: 90,
            },
            {
              // Overlapping host with smallweb entry 0: discoverAuthority must take priority
              feed_url: "https://sw-0.example.net/canonical-feed.xml",
              site_url: "https://sw-0.example.net",
              site_domain: "sw-0.example.net",
              title: "Canonical Override Source",
              subtitle: "Discover override",
              language: "en",
              categories: ["engineering"],
              source_kind: "feed",
              transport: "direct_rss",
              authority_score: 85,
            },
          ],
          writers: [
            {
              id: "33333333-3333-3333-3333-333333333333",
              name: "Verified Author",
              domain: "auth-writer.example.org",
              publication: "Author Essays",
              bio: "Essays",
              feed_url: "https://auth-writer.example.org/rss.xml",
              site_url: "https://auth-writer.example.org",
              language: "en",
              categories: ["writers"],
              authority_score: 80,
            },
          ],
        });
      }
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: {
            results: [
              { id: "701", name: "Top Podcast", artistName: "Host", url: "https://podcasts.apple.com/us/podcast/top/id701" },
            ],
          },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [
            {
              collectionId: 701,
              collectionName: "Top Podcast",
              artistName: "Host",
              feedUrl: "https://podcasts.example.org/top.xml",
            },
          ],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const env = {
      CONTENT_BUCKET: bucket,
      BACKEND_ORIGIN: "https://django.example",
      WORKER_SHARED_SECRET: "test-secret",
    };

    const result = await syncLiveFeedDirectory(env, {
      mode: "full",
      fetchImpl: mockFetch,
      now: now0,
      probeBatchSize: 0,
      maxDomainDiscoveryProbes: 0,
      storefronts: ["us"],
    });

    // 1. Domain index stays strictly bounded at MAX_DOMAIN_INDEX_ENTRIES (20,000)
    const domainKeys = Object.keys(result.domainIndex.domains);
    assert.equal(domainKeys.length, MAX_DOMAIN_INDEX_ENTRIES);

    // 2. discoverAuthority entries are NEVER truncated and take precedence over smallweb
    assert.equal(result.domainIndex.domains["auth-db.example.org"], "https://auth-db.example.org/feed.xml");
    assert.equal(result.domainIndex.domains["auth-writer.example.org"], "https://auth-writer.example.org/rss.xml");
    assert.equal(
      result.domainIndex.domains["sw-0.example.net"],
      "https://sw-0.example.net/canonical-feed.xml",
      "discoverAuthority must take precedence over kagisearch/smallweb"
    );

    // 3. ALL 6 curated multi-language registries survive despite >20,000 smallweb entries!
    assert.equal(result.domainIndex.domains["sspai.com"], "https://sspai.com/feed");
    assert.equal(result.domainIndex.domains["cn-indie.example.cn"], "https://cn-indie.example.cn/rss.xml");
    assert.equal(result.domainIndex.domains["tech.jp-example.jp"], "https://tech.jp-example.jp/feed");
    assert.equal(result.domainIndex.domains["tech.example.fr"], "https://tech.example.fr/rss.xml");
    assert.equal(result.domainIndex.domains["syseng.example.dev"], "https://syseng.example.dev/atom.xml");
    assert.equal(
      result.domainIndex.domains["kr-late.example.kr"],
      "https://kr-late.example.kr/rss.xml",
      "Korean blog resolved against smallweb entry >20,000 must still survive in domainIndex!"
    );

    // 4. smallweb still fills remaining capacity up to 20,000
    assert.equal(result.domainIndex.domains["sw-1.example.net"], "https://sw-1.example.net/atom.xml");

    // 5. Persisted R2 v2-domain-index.json matches and is readable via readLiveDomainIndex
    assert.ok(bucket.store.has(DIRECTORY_DOMAIN_INDEX_R2_KEY));
    const persistedDomains = await readLiveDomainIndex(env);
    assert.equal(persistedDomains.size, MAX_DOMAIN_INDEX_ENTRIES);
    assert.equal(persistedDomains.get("sspai.com"), "https://sspai.com/feed");
    assert.equal(persistedDomains.get("auth-db.example.org"), "https://auth-db.example.org/feed.xml");

    // 6. Dedicated multi-language v2-search-index.json is built and persisted atomically to R2
    assert.ok(bucket.store.has(DIRECTORY_SEARCH_INDEX_R2_KEY));
    assert.equal(result.searchIndex.schema_version, DIRECTORY_LIVE_SCHEMA_VERSION);
    assert.equal(result.searchIndex.generated_at, now0.toISOString());

    const sspaiSearch = result.searchIndex.items.find((e) => e.site_domain === "sspai.com");
    assert.ok(sspaiSearch, "少数派 must be present in v2-search-index.json");
    assert.equal(sspaiSearch.title, "少数派");
    assert.equal(sspaiSearch.subtitle, "数字工具、效率方法与生活方式");
    assert.equal(sspaiSearch.language, "zh-Hans");
    assert.equal(sspaiSearch.feed_url, "https://sspai.com/feed");

    assert.ok(result.searchIndex.items.some((e) => e.title === "中文独立开发者博客" && e.language === "zh-Hans"));
    assert.ok(result.searchIndex.items.some((e) => e.title === "日本語テックブログ" && e.language === "ja"));
    assert.ok(result.searchIndex.items.some((e) => e.title === "Le Tech Journal" && e.language === "fr"));
    assert.ok(result.searchIndex.items.some((e) => e.title === "Systems Engineering Notes" && e.language === "en"));
    assert.ok(result.searchIndex.items.some((e) => e.title === "KR Late Smallweb Tech" && e.language === "ko"));
    assert.equal(
      result.searchIndex.items.some((e) => e.feed_url.includes("rsshub.app")),
      false,
      "Third-party proxies must never enter v2-search-index.json"
    );

    const persistedSearchItems = await readLiveSearchIndex(env);
    assert.deepEqual(persistedSearchItems, result.searchIndex.items);

    // 7. CRITICAL INVARIANT ("宁缺毋滥"): Open-licensed registries MUST NEVER enter v2.json snapshot items/writers!
    assert.ok(bucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY));
    const snapshotDomains = new Set([
      ...result.snapshot.items.map((i) => i.site_domain),
      ...result.snapshot.writers.map((w) => w.site_domain),
    ]);
    for (const curatedDomain of [
      "sspai.com",
      "cn-indie.example.cn",
      "tech.jp-example.jp",
      "tech.example.fr",
      "syseng.example.dev",
      "kr-late.example.kr",
    ]) {
      assert.equal(
        snapshotDomains.has(curatedDomain),
        false,
        `Open-licensed registry domain ${curatedDomain} must NEVER leak into v2.json authoritative snapshot`
      );
    }
    assert.ok(snapshotDomains.has("auth-db.example.org"), "Authoritative DB source stays in v2.json");
    assert.ok(snapshotDomains.has("auth-writer.example.org"), "Authoritative DB writer stays in v2.json");

    // 8. Realtime sync (reusing 24h registry-cache.json without re-fetching GitHub) preserves BOTH
    //    domainIndex priority and multi-language v2-search-index.json!
    const realtimeResult = await syncLiveFeedDirectory(env, {
      mode: "realtime",
      fetchImpl: async (input) => {
        const url = String(input);
        if (url.includes("raw.githubusercontent.com") || url.includes("github.com")) {
          throw new Error(`Realtime sync must reuse registry-cache.json, unexpectedly fetched ${url}`);
        }
        return mockFetch(input);
      },
      now: new Date(now0.getTime() + 6 * 60 * 60 * 1000),
      probeBatchSize: 0,
      maxDomainDiscoveryProbes: 0,
      storefronts: ["us"],
    });
    assert.equal(Object.keys(realtimeResult.domainIndex.domains).length, MAX_DOMAIN_INDEX_ENTRIES);
    assert.equal(realtimeResult.domainIndex.domains["sspai.com"], "https://sspai.com/feed");
    assert.equal(realtimeResult.domainIndex.domains["auth-db.example.org"], "https://auth-db.example.org/feed.xml");
    assert.ok(realtimeResult.searchIndex.items.some((e) => e.title === "少数派" && e.site_domain === "sspai.com"));
  });
});
