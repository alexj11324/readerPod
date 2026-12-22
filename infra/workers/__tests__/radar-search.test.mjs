import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  isStaticRssHubTarget,
  searchRssHubRadarRules,
} from "../radar-search.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

function buildFixtureRules() {
  return {
    _version: "2026-01-01",
    _invalidNull: null,
    _invalidArray: ["ignored"],
    "sspai.com": {
      _name: "少数派",
      _note: "metadata key starting with underscore should be skipped",
      ".": [
        {
          title: "作者动态",
          docs: "https://docs.rsshub.app/routes/new-media",
          source: ["/u/:id/updates"],
          target: "/sspai/author/:id",
        },
        {
          title: "专栏详情",
          source: ["/column/:id"],
          target: "/sspai/column/:id?",
        },
        {
          title: "动态脚本",
          source: ["/post/:id"],
          target: "(params) => `/sspai/post/${params.id}`",
        },
        {
          title: "Matrix 精选",
          source: ["/matrix/featured"],
          target: "/sspai/matrix/featured",
        },
        {
          title: "Matrix",
          source: ["/matrix"],
          target: "/sspai/matrix",
        },
        {
          title: "首页",
          source: ["/"],
          target: "/sspai/index",
        },
      ],
      shortcuts: [
        {
          title: "Shortcuts Gallery",
          source: ["/"],
          target: "/sspai/shortcuts",
        },
      ],
    },
    "zhihu.com": {
      _name: "知乎",
      ".": [
        {
          title: "用户动态",
          source: ["/people/:id"],
          target: "/zhihu/people/:id",
        },
        {
          title: "热榜",
          source: ["/hot"],
          target: "/zhihu/hot",
        },
        {
          title: "知乎日报",
          source: ["/daily"],
          target: "/zhihu/daily",
        },
      ],
    },
    "github.com": {
      _name: "GitHub",
      ".": [
        {
          title: "Repository Issues",
          source: ["/:user/:repo/issues"],
          target: "/github/issue/:user/:repo",
        },
        {
          title: "Trending Repositories",
          source: ["/trending"],
          target: "/github/trending/daily/any",
        },
        {
          title: "GitHub",
          source: ["/"],
          target: "/github/trending/weekly/any",
        },
      ],
    },
    "matrix.org": {
      _name: "Matrix",
      ".": [
        {
          title: "Blog",
          source: ["/blog"],
          target: "/matrix/blog",
        },
      ],
    },
    "indieblog.example": {
      ".": [
        {
          title: "Latest Essays",
          source: ["/"],
          target: "/indieblog/latest",
        },
      ],
    },
  };
}

describe("isStaticRssHubTarget", () => {
  it("accepts strictly static, parameterless route paths", () => {
    assert.equal(isStaticRssHubTarget("/sspai/index"), true);
    assert.equal(isStaticRssHubTarget("/sspai/matrix"), true);
    assert.equal(isStaticRssHubTarget("/github/trending/daily/any"), true);
    assert.equal(isStaticRssHubTarget("/sspai/index/"), true);
    assert.equal(isStaticRssHubTarget("  /sspai/index  "), true);
    assert.equal(isStaticRssHubTarget("/GitHub/Trending/daily/any"), true);
  });

  it("rejects parameterized templates, wildcards, queries, hashes, whitespace, and JS snippets", () => {
    const rejected = [
      "/sspai/author/:id",
      "/github/issue/:user/:repo",
      "/foo/:bar?",
      "/foo/*",
      "/foo/bar?limit=10",
      "/foo/bar#section",
      "/foo/{id}",
      "/foo/(bar)",
      "/foo/bar baz",
      "/foo/bar\tbaz",
      "(params) => '/sspai/' + params.id",
      "function(params) { return '/sspai/index'; }",
      "rsshub://sspai/index",
      "sspai/index",
      "/",
      "/sspai",
      "/sspai/",
      "//sspai/index",
      "/sspai//index",
      "/sspai/../api/rules",
      "/sspai/%2e%2e/secret",
      "/api/radar/rules",
      "/__internal/health",
      "/internal/metrics",
      "/healthz/status",
      "/metrics/prom",
      "",
      "   ",
    ];
    for (const target of rejected) {
      assert.equal(
        isStaticRssHubTarget(target),
        false,
        `Expected target to be rejected: ${JSON.stringify(target)}`
      );
    }
  });

  it("rejects non-string values defensively at runtime", () => {
    const nonStrings = [null, undefined, 42, {}, [], () => "/sspai/index"];
    for (const val of nonStrings) {
      assert.equal(isStaticRssHubTarget(val), false);
    }
  });
});

describe("searchRssHubRadarRules", () => {
  it("returns empty array for null/undefined rules, empty queries, or queries shorter than 2 chars", () => {
    const rules = buildFixtureRules();
    assert.deepEqual(searchRssHubRadarRules(null, "sspai"), []);
    assert.deepEqual(searchRssHubRadarRules(undefined, "sspai"), []);
    assert.deepEqual(searchRssHubRadarRules(rules, ""), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "   "), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "a"), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "知"), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "  s  "), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "no-such-site-xyz"), []);
  });

  it("matches CJK site names and strictly excludes parameterized or function targets", () => {
    const rules = buildFixtureRules();
    const sspaiResults = searchRssHubRadarRules(rules, "少数派");

    assert.deepEqual(
      sspaiResults.map((c) => c.feed_url),
      [
        "rsshub://sspai/index",
        "rsshub://sspai/matrix",
        "rsshub://sspai/shortcuts",
        "rsshub://sspai/matrix/featured",
      ]
    );

    // Parameterized routes must never leak
    for (const c of sspaiResults) {
      assert.equal(c.feed_url.slice("rsshub://".length).includes(":"), false);
      assert.equal(c.feed_url.includes("author"), false);
      assert.equal(c.feed_url.includes("column"), false);
      assert.equal(c.feed_url.includes("post"), false);
    }

    // Verify full DTO contract on top result
    assert.deepEqual(sspaiResults[0], {
      id: "radar-kw-sspai-index",
      title: "少数派 · 首页",
      subtitle: "rsshub://sspai/index",
      feed_url: "rsshub://sspai/index",
      fallback_feed_url: null,
      site_url: "https://sspai.com/",
      site_domain: "sspai.com",
      language: null,
      categories: [],
      source_kind: "feed",
      transport: "rsshub",
      discovered_via: "rsshub_radar",
    });

    const zhihuResults = searchRssHubRadarRules(rules, "知乎");
    assert.deepEqual(
      zhihuResults.map((c) => c.feed_url),
      ["rsshub://zhihu/hot", "rsshub://zhihu/daily"]
    );
    assert.equal(zhihuResults[0].site_url, "https://www.zhihu.com/");
    assert.equal(zhihuResults[0].site_domain, "zhihu.com");
  });

  it("matches Latin domain stems, full domains, namespaces, and route titles", () => {
    const rules = buildFixtureRules();

    const byStem = searchRssHubRadarRules(rules, "sspai");
    assert.equal(byStem[0].feed_url, "rsshub://sspai/index");
    assert.equal(byStem.length, 4);

    const byDomain = searchRssHubRadarRules(rules, "SSPAI.COM");
    assert.equal(byDomain[0].feed_url, "rsshub://sspai/index");
    assert.equal(byDomain.length, 4);

    const byGithub = searchRssHubRadarRules(rules, "github");
    assert.deepEqual(
      byGithub.map((c) => c.feed_url),
      ["rsshub://github/trending/weekly/any", "rsshub://github/trending/daily/any"]
    );
    // When rule.title equals siteName ("GitHub"), omit redundant " · GitHub"
    assert.equal(byGithub[0].title, "GitHub");
    assert.equal(byGithub[1].title, "GitHub · Trending Repositories");
  });

  it("supports multi-word whitespace queries requiring every token to match across fields", () => {
    const rules = buildFixtureRules();

    const multi = searchRssHubRadarRules(rules, "  少数派   Matrix  ");
    assert.deepEqual(
      multi.map((c) => c.feed_url),
      ["rsshub://sspai/matrix", "rsshub://sspai/matrix/featured"]
    );

    // Token order independence and CJK full-width space handling
    const reversed = searchRssHubRadarRules(rules, "matrix\u3000少数派");
    assert.deepEqual(
      reversed.map((c) => c.feed_url),
      ["rsshub://sspai/matrix", "rsshub://sspai/matrix/featured"]
    );

    // Every token must match
    assert.deepEqual(searchRssHubRadarRules(rules, "少数派 nonexistent"), []);
    assert.deepEqual(searchRssHubRadarRules(rules, "github trending daily"), [
      {
        id: "radar-kw-github-trending-daily-any",
        title: "GitHub · Trending Repositories",
        subtitle: "rsshub://github/trending/daily/any",
        feed_url: "rsshub://github/trending/daily/any",
        fallback_feed_url: null,
        site_url: "https://github.com/",
        site_domain: "github.com",
        language: null,
        categories: [],
        source_kind: "feed",
        transport: "rsshub",
        discovered_via: "rsshub_radar",
      },
    ]);
  });

  it("ranks exact site-name > exact domain > exact stem/namespace > prefix > substring > route title > route path", () => {
    const rankingRules = {
      "pathonly.example": {
        _name: "Unrelated Site",
        ".": [
          {
            title: "Digest",
            source: ["/"],
            target: "/pathonly/alpha/digest",
          },
        ],
      },
      "titlematch.example": {
        _name: "Other Site",
        ".": [
          {
            title: "Alpha",
            source: ["/"],
            target: "/titlematch/index",
          },
        ],
      },
      "subalpha.example": {
        _name: "SuperAlphaDaily",
        ".": [
          {
            title: "Home",
            source: ["/"],
            target: "/subalpha/index",
          },
        ],
      },
      "alphapress.example": {
        _name: "Alpha Press",
        ".": [
          {
            title: "Home",
            source: ["/"],
            target: "/alphapress/index",
          },
        ],
      },
      "alpha.example": {
        _name: "Beta Brand",
        ".": [
          {
            title: "Home",
            source: ["/"],
            target: "/alpha/index",
          },
        ],
      },
      "exactname.example": {
        _name: "Alpha",
        ".": [
          {
            title: "Feed",
            source: ["/feed"],
            target: "/exactname/feed",
          },
        ],
      },
    };

    const ranked = searchRssHubRadarRules(rankingRules, "alpha");
    assert.deepEqual(
      ranked.map((c) => c.feed_url),
      [
        "rsshub://exactname/feed", // exact _name === "alpha"
        "rsshub://alpha/index", // exact domainStem / namespace === "alpha"
        "rsshub://alphapress/index", // prefix _name
        "rsshub://subalpha/index", // substring _name
        "rsshub://titlematch/index", // exact rule.title
        "rsshub://pathonly/alpha/digest", // route path segment
      ]
    );

    // Exact site match "matrix.org" (_name: "Matrix") ranks ahead of sspai route title "Matrix"
    const matrixResults = searchRssHubRadarRules(buildFixtureRules(), "matrix");
    assert.deepEqual(
      matrixResults.map((c) => c.feed_url),
      [
        "rsshub://matrix/blog",
        "rsshub://sspai/matrix",
        "rsshub://sspai/matrix/featured",
      ]
    );
  });

  it("is strictly deterministic regardless of input object key order", () => {
    const rulesA = {
      "one.example": {
        _name: "Signal",
        ".": [
          { title: "Deep", source: ["/a/b"], target: "/one/a/b" },
          { title: "Index", source: ["/"], target: "/one/index" },
        ],
      },
      "two.example": {
        _name: "Signal",
        ".": [
          { title: "Index", source: ["/"], target: "/two/index" },
          { title: "Deep", source: ["/a/b"], target: "/two/a/b" },
        ],
      },
    };
    const rulesB = {
      "two.example": {
        _name: "Signal",
        ".": [
          { title: "Deep", source: ["/a/b"], target: "/two/a/b" },
          { title: "Index", source: ["/"], target: "/two/index" },
        ],
      },
      "one.example": {
        _name: "Signal",
        ".": [
          { title: "Index", source: ["/"], target: "/one/index" },
          { title: "Deep", source: ["/a/b"], target: "/one/a/b" },
        ],
      },
    };

    assert.deepEqual(
      searchRssHubRadarRules(rulesA, "signal"),
      searchRssHubRadarRules(rulesB, "signal")
    );
  });

  it("deduplicates by canonicalFeedKey and keeps the highest-scoring candidate", () => {
    const dupRules = {
      "mirror.example": {
        _name: "Mirror Alias",
        ".": [
          {
            title: "Mirror Feed",
            source: ["/mirror"],
            target: "/SSPAI/index/",
          },
        ],
      },
      "sspai.com": {
        _name: "少数派",
        www: [
          {
            title: "首页 WWW",
            source: ["/"],
            target: "/sspai/index",
          },
        ],
        ".": [
          {
            title: "首页",
            source: ["/"],
            target: "/sspai/index",
          },
        ],
      },
    };

    const results = searchRssHubRadarRules(dupRules, "sspai");
    assert.equal(results.length, 1);
    assert.equal(results[0].feed_url, "rsshub://sspai/index");
    assert.equal(results[0].title, "少数派 · 首页");
  });

  it("clamps options.limit to 1..30 with default 10", () => {
    const manyRules = {
      "bulk.example": {
        _name: "BulkSite",
        ".": Array.from({ length: 40 }, (_v, idx) => ({
          title: `Feed ${String(idx + 1).padStart(2, "0")}`,
          source: [`/section-${idx + 1}`],
          target: `/bulksite/section-${String(idx + 1).padStart(2, "0")}`,
        })),
      },
    };

    assert.equal(searchRssHubRadarRules(manyRules, "bulksite").length, 10);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: 0 }).length, 1);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: -9 }).length, 1);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: 5 }).length, 5);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: 50 }).length, 30);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: Number.NaN }).length, 10);
    assert.equal(searchRssHubRadarRules(manyRules, "bulksite", { limit: Number.POSITIVE_INFINITY }).length, 10);
  });

  it("falls back to domain for missing _name, verifies safe public site_url, and fails closed on private/unsafe hosts", () => {
    const rules = buildFixtureRules();
    const unmapped = searchRssHubRadarRules(rules, "indieblog");
    assert.equal(unmapped.length, 1);
    assert.equal(unmapped[0].title, "indieblog.example · Latest Essays");
    assert.equal(unmapped[0].site_url, "https://indieblog.example");
    assert.equal(unmapped[0].site_domain, "indieblog.example");

    const unsafeHostRules = {
      "127.0.0.1": {
        _name: "LoopbackTest",
        ".": [{ title: "Index", source: ["/"], target: "/loopbacktest/index" }],
      },
      "localhost": {
        _name: "LocalTest",
        ".": [{ title: "Index", source: ["/"], target: "/localtest/index" }],
      },
      "192.168.1.5": {
        _name: "LanTest",
        ".": [{ title: "Index", source: ["/"], target: "/lantest/index" }],
      },
      "service.internal": {
        _name: "InternalTest",
        ".": [{ title: "Index", source: ["/"], target: "/internaltest/index" }],
      },
      "evil.example@attacker.example": {
        _name: "UserinfoTest",
        ".": [{ title: "Index", source: ["/"], target: "/userinfotest/index" }],
      },
    };

    for (const q of ["loopbacktest", "localtest", "lantest", "internaltest", "userinfotest"]) {
      const res = searchRssHubRadarRules(unsafeHostRules, q);
      assert.equal(res.length, 1, `Expected 1 result for ${q}`);
      assert.equal(res[0].site_url, "", `Unsafe host must fail closed to empty site_url for ${q}`);
    }
  });

  it("handles non-ASCII route paths with distinct deterministic IDs and malformed entries safely", () => {
    const edgeRules = {
      "cjkpath.example": {
        _name: "中文路径站",
        notAnArray: "ignored",
        ".": [
          null,
          "bad-rule",
          { title: "科技", source: ["/tag/科技"], target: "/cjkpath/tag/科技" },
          { title: "新闻", source: ["/tag/新闻"], target: "/cjkpath/tag/新闻" },
        ],
      },
    };

    const results = searchRssHubRadarRules(edgeRules, "中文路径站");
    assert.equal(results.length, 2);
    assert.notEqual(results[0].id, results[1].id);
    assert.ok(results[0].id.startsWith("radar-kw-cjkpath-"));
    assert.ok(results[1].id.startsWith("radar-kw-cjkpath-"));
  });

  it("enforces D9 zero-hardcoding and Worker security hygiene in radar-search.ts", () => {
    const src = fs.readFileSync(path.resolve(__dirname, "../radar-search.ts"), "utf8");
    const bannedPatterns = [
      new RegExp("Math\\." + "random\\("),
      new RegExp("passThroughOn" + "Exception\\("),
      new RegExp("as " + "unknown as"),
      new RegExp(":\\s*" + "any\\b"),
    ];
    for (const pattern of bannedPatterns) {
      assert.equal(
        pattern.test(src),
        false,
        `radar-search.ts must not match banned Worker pattern ${pattern}`
      );
    }
    for (const publisherToken of ["sspai", "zhihu", "github", "少数派", "知乎"]) {
      assert.equal(
        src.toLowerCase().includes(publisherToken),
        false,
        `radar-search.ts must not hardcode publisher token "${publisherToken}"`
      );
    }
  });
});
