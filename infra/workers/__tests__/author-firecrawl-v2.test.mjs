import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  FIRECRAWL_CLOUD_BASE_URL,
  FIRECRAWL_TRIGGER_MIN_ARTICLES,
  MAX_FIRECRAWL_SEARCH_LIMIT,
  TARGET_INITIAL_ARTICLES,
  canonicalizeFirecrawlUrl,
  classifyFirecrawlContentKind,
  enrichAuthorViaFirecrawl,
  fetchNextAuthorArchivePagesViaFirecrawl,
  firecrawlBatchScrape,
  firecrawlCrawl,
  firecrawlMap,
  firecrawlScrapeAuthor,
  firecrawlSearch,
  isFirecrawlConfigured,
  parseArchivePageMarkdownAndLinks,
  resolveFirecrawlTransport,
  shouldTriggerFirecrawlFallback,
  verifyCrossWebCandidatesWithJev,
} from "../author-firecrawl.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKERS_DIR = path.resolve(__dirname, "..");

function buildSampleArchiveMarkdown(pageNum, count, domain = "example-daily.org", slug = "oliver-bullough") {
  const startIdx = (pageNum - 1) * count + 1;
  const entries = [];
  for (let i = 0; i < count; i += 1) {
    const n = startIdx + i;
    const monthDay = String((i % 28) + 1).padStart(2, "0");
    entries.push(
      `[![Cover ${n}](https://cdn.${domain}/covers/story-${n}.jpg)](https://${domain}/2026/11/${monthDay}/investigation-story-${n})\n` +
        `## [Investigation Story ${n}: Tracing Capital Flows Across Borders](https://${domain}/2026/11/${monthDay}/investigation-story-${n})\n` +
        `Nov ${monthDay}, 2026 — Deep investigative report number ${n} into offshore legal structures.`
    );
  }
  const nextPage = pageNum + 1;
  const nextPage2 = pageNum + 2;
  return [
    "# Oliver Bullough | Example Daily",
    "",
    `![Oliver Bullough](https://cdn.${domain}/portraits/oliver-headshot.jpg)`,
    "",
    "Investigative journalist and author covering offshore finance, shell companies, and economic history.",
    "",
    `[Follow on X](https://x.com/oliverbullough) · [Personal Website](https://oliverbullough.example/) · [Author RSS](https://${domain}/profile/${slug}/rss)`,
    `[Share on X](https://twitter.com/intent/tweet?text=hi) · [Site RSS](https://${domain}/rss.xml)`,
    `[B | Contributors](https://${domain}/index/contributors)`,
    `[Moneyland by Oliver Bullough review – the shadow world](https://${domain}/books/2018/sep/moneyland-by-oliver-bullough-review)`,
    "",
    ...entries,
    "",
    `[Podcast Episode 42: Following the Money](https://podcasts.apple.com/us/podcast/following-money/id12345?i=1000${pageNum})`,
    "",
    `[Next page](https://${domain}/profile/${slug}?page=${nextPage})`,
    `[Page ${nextPage2}](https://${domain}/profile/${slug}?page=${nextPage2})`,
  ].join("\n");
}

describe("Firecrawl Cloud v2 Strategy A — Transport, Cost Reduction & Deterministic Parser", () => {
  it("resolves Firecrawl v2 transport (CF AI Gateway BYOK primary without Authorization header, direct /v2 fallback, fail-closed unconfigured)", () => {
    assert.equal(FIRECRAWL_CLOUD_BASE_URL, "https://api.firecrawl.dev/v2");
    assert.equal(FIRECRAWL_TRIGGER_MIN_ARTICLES, 5);
    assert.equal(TARGET_INITIAL_ARTICLES, 20);
    assert.equal(MAX_FIRECRAWL_SEARCH_LIMIT, 10);

    // Cost-saving Layer 2 trigger gate: < 5 works OR missing avatar
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 5 }), false);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 12 }), false);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 4 }), true);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: null, articlesCount: 8 }), true);

    const byok = resolveFirecrawlTransport({
      CF_AIG_TOKEN: "tok-aig",
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      CF_ACCOUNT_ID: "acct-123",
      CF_AIG_GATEWAY_ID: "gw-main",
      CF_AIG_BYOK_ALIAS: "default",
      FIRECRAWL_API_KEY: "fc-ignored-in-byok",
    });
    assert.equal(byok.mode, "cf_ai_gateway_byok");
    assert.equal(byok.baseUrl, "https://gateway.ai.cloudflare.com/v1/acct-123/gw-main/custom-firecrawl/v2");
    assert.equal(byok.headers["cf-aig-authorization"], "Bearer tok-aig");
    assert.equal(byok.headers["cf-aig-byok-alias"], "default");
    assert.equal(Object.prototype.hasOwnProperty.call(byok.headers, "Authorization"), false);

    const direct = resolveFirecrawlTransport({ FIRECRAWL_API_KEY: "fc-direct" });
    assert.equal(direct.mode, "direct");
    assert.equal(direct.baseUrl, "https://api.firecrawl.dev/v2");
    assert.equal(direct.headers.Authorization, "Bearer fc-direct");
    assert.equal(direct.headers["cf-aig-authorization"], undefined);

    const unconfigured = resolveFirecrawlTransport({});
    assert.equal(unconfigured.mode, "unconfigured");
    assert.equal(isFirecrawlConfigured({}), false);
  });

  it("sends 1-credit formats: ['markdown', 'links'] by default on /v2/scrape, /v2/batch/scrape, and /v2/crawl (NEVER 5-credit JSON mode by default)", async () => {
    const originalFetch = globalThis.fetch;
    const requests = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        requests.push({ url, method: init?.method, body });

        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(1, 3),
              links: ["https://example-daily.org/profile/oliver-bullough?page=2"],
              metadata: {
                sourceURL: "https://example-daily.org/profile/oliver-bullough",
                description: "Investigative journalist.",
              },
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/batch/scrape") {
          return Response.json({
            success: true,
            data: [
              {
                markdown: buildSampleArchiveMarkdown(2, 2),
                metadata: { sourceURL: "https://example-daily.org/profile/oliver-bullough?page=2" },
              },
            ],
          });
        }
        if (url === "https://api.firecrawl.dev/v2/crawl") {
          return Response.json({
            success: true,
            data: [
              {
                markdown: buildSampleArchiveMarkdown(3, 2),
                metadata: { sourceURL: "https://example-daily.org/profile/oliver-bullough?page=3" },
              },
            ],
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const env = { FIRECRAWL_API_KEY: "fc-v2-cost-test" };
      const scraped = await firecrawlScrapeAuthor(env, "https://example-daily.org/profile/oliver-bullough", {
        authorName: "Oliver Bullough",
      });
      assert.equal(scraped?.ok, true);
      assert.equal(scraped?.articles.length, 4); // 3 essays + 1 podcast episode

      const batched = await firecrawlBatchScrape(env, ["https://example-daily.org/profile/oliver-bullough?page=2"], {
        authorName: "Oliver Bullough",
      });
      assert.equal(batched.ok, true);

      const crawled = await firecrawlCrawl(env, "https://example-daily.org/profile/oliver-bullough?page=3", {
        authorName: "Oliver Bullough",
        maxDiscoveryDepth: 2,
      });
      assert.equal(crawled.ok, true);

      // Verify exact 1-credit v2 payloads (zero "json" format, zero legacy jsonOptions!)
      assert.deepEqual(requests[0].body.formats, ["markdown", "links"]);
      assert.equal(requests[0].body.jsonOptions, undefined);

      assert.deepEqual(requests[1].body.formats, ["markdown", "links"]);
      assert.equal(requests[1].body.jsonOptions, undefined);

      assert.deepEqual(requests[2].body.scrapeOptions.formats, ["markdown", "links"]);
      assert.equal(requests[2].body.scrapeOptions.jsonOptions, undefined);
      assert.equal(requests[2].body.maxDiscoveryDepth, 2);
      assert.equal(requests[2].body.maxDepth, undefined);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("parseArchivePageMarkdownAndLinks extracts 25+ articles, covers, dates, content_kinds, own source_domains, scoped feed, same_as, and unseen pagination links", () => {
    const md = buildSampleArchiveMarkdown(1, 25);
    const parsed = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://example-daily.org/profile/oliver-bullough",
      markdown: md,
      links: [
        "https://example-daily.org/profile/oliver-bullough?page=2",
        "https://example-daily.org/profile/oliver-bullough?page=3",
        "https://example-daily.org/profile/oliver-bullough?page=4",
        "https://example-daily.org/rss.xml",
        "https://example-daily.org/profile/oliver-bullough/rss",
        "https://en.wikipedia.org/wiki/Oliver_Bullough",
      ],
      metadata: {
        title: "Oliver Bullough | Example Daily",
        description: "Investigative journalist and author of Moneyland.",
        ogImage: "https://example-daily.org/site-logo.png",
      },
      authorName: "Oliver Bullough",
      isPersonalSite: false,
      fetchedPageUrls: [
        "https://www.example-daily.org/profile/oliver-bullough?page=2&utm_source=test",
      ],
    });

    assert.equal(parsed.display_name, "Oliver Bullough");
    assert.equal(parsed.bio, "Investigative journalist and author of Moneyland.");
    assert.equal(parsed.avatar_url, "https://cdn.example-daily.org/portraits/oliver-headshot.jpg");
    assert.equal(
      parsed.feed_url,
      "https://example-daily.org/profile/oliver-bullough/rss",
      "Must extract author-scoped profile RSS and reject bare publication /rss.xml"
    );
    assert.ok(parsed.same_as.includes("https://x.com/oliverbullough"));
    assert.ok(parsed.same_as.includes("https://en.wikipedia.org/wiki/Oliver_Bullough"));
    assert.ok(!parsed.same_as.some((u) => u.includes("intent/tweet")), "Must exclude social share intents");

    // 25 articles + 1 Apple Podcast episode = 26 works (contributor index & book review filtered out!)
    assert.equal(parsed.articles.length, 26);
    assert.equal(parsed.articles[0].source_domain, "example-daily.org");
    assert.equal(parsed.articles[0].content_kind, "article");
    assert.equal(parsed.articles[0].cover_image_url, "https://cdn.example-daily.org/covers/story-1.jpg");
    assert.equal(parsed.articles[0].published_at, "2026-11-01T00:00:00.000Z");
    assert.ok(parsed.articles[0].summary?.includes("Deep investigative report number 1"));

    const podItem = parsed.articles.find((a) => a.content_kind === "podcast");
    assert.ok(podItem, "Must classify Apple Podcasts episode as content_kind='podcast'");
    assert.equal(podItem.source_domain, "podcasts.apple.com");

    assert.equal(
      parsed.articles.some((a) => /contributors|review/i.test(a.title)),
      false,
      "Must filter out contributor directories and book reviews about the author"
    );

    // ?page=2 was already in fetchedPageUrls (with www + utm_source) -> MUST be excluded from nextArchiveUrls!
    assert.deepEqual(parsed.nextArchiveUrls, [
      "https://example-daily.org/profile/oliver-bullough?page=3",
      "https://example-daily.org/profile/oliver-bullough?page=4",
    ]);
  });

  it("classifies content_kind accurately across article, podcast, newsletter, x_article, and video", () => {
    assert.equal(classifyFirecrawlContentKind("https://open.spotify.com/episode/abc123"), "podcast");
    assert.equal(classifyFirecrawlContentKind("https://podcasts.apple.com/us/podcast/ep/id1?i=2"), "podcast");
    assert.equal(classifyFirecrawlContentKind("https://writer.substack.com/p/deep-dive"), "newsletter");
    assert.equal(classifyFirecrawlContentKind("https://x.com/dkundel/status/190000001"), "x_article");
    assert.equal(classifyFirecrawlContentKind("https://www.youtube.com/watch?v=dQw4w9WgXcQ"), "video");
    assert.equal(classifyFirecrawlContentKind("https://independent-essay.example/2026/11/slug"), "article");
  });
});

describe("Firecrawl Cloud v2 Strategy A — Search Credit Cap, Cross-Web Discovery, Jev Batch & Zero Duplicate Credits", () => {
  it("caps /v2/search strictly at <= 10 total results (2 credits max) and splits per-source limit across v2 sources", async () => {
    const originalFetch = globalThis.fetch;
    const bodies = [];
    try {
      globalThis.fetch = async (_input, init) => {
        bodies.push(JSON.parse(String(init?.body || "{}")));
        return Response.json({ success: true, data: { web: [], news: [] } });
      };

      const env = { FIRECRAWL_API_KEY: "fc-cap-test" };

      // Requesting 12 or 25 on single source MUST clamp to 10 (2 credits, never 4!)
      await firecrawlSearch(env, { query: '"Jane Doe"', limit: 12 });
      assert.equal(bodies[0].limit, 10);

      // Two v2 sources [{ type: "web" }, { type: "news" }] with limit 10 -> per-source limit = 5 (5*2 = 10 = 2 credits!)
      await firecrawlSearch(env, {
        query: '"Jane Doe"',
        limit: 10,
        sources: [{ type: "web" }, { type: "news" }],
      });
      assert.deepEqual(bodies[1].sources, [{ type: "web" }, { type: "news" }]);
      assert.equal(bodies[1].limit, 5);

      // Three sources -> per-source limit = 3 (3*3 = 9 <= 10 = 2 credits!)
      await firecrawlSearch(env, {
        query: '"Jane Doe"',
        limit: 15,
        sources: [{ type: "web" }, { type: "news" }, { type: "images" }],
      });
      assert.equal(bodies[2].limit, 3);
      assert.equal(bodies[2].sources.length, 3);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("enforces ZERO duplicate Firecrawl credits when URLs are already in fetchedPageUrls ledger", async () => {
    const originalFetch = globalThis.fetch;
    const calledUrls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        calledUrls.push({ url, body });
        return Response.json({ success: true, data: { markdown: "", links: [] } });
      };

      const env = { FIRECRAWL_API_KEY: "fc-ledger-test" };
      const ledger = [
        "https://example-daily.org/profile/jane-doe",
        "https://example-daily.org/profile/jane-doe?page=2",
      ];

      // 1. Direct /v2/scrape on canonical duplicate (with www + trailing slash + utm_source) -> 0 fetch calls!
      const s = await firecrawlScrapeAuthor(
        env,
        "https://www.example-daily.org/profile/jane-doe/?utm_source=newsletter",
        { fetchedPageUrls: ledger }
      );
      assert.equal(s?.skippedAlreadyFetched, true);
      assert.equal(calledUrls.length, 0);

      // 2. /v2/batch/scrape when ALL URLs are already in ledger -> 0 fetch calls!
      const b = await firecrawlBatchScrape(
        env,
        [
          "https://example-daily.org/profile/jane-doe",
          "https://www.example-daily.org/profile/jane-doe?page=2&ref=abc",
        ],
        { fetchedPageUrls: ledger }
      );
      assert.equal(b.skippedAlreadyFetchedCount, 2);
      assert.equal(calledUrls.length, 0);

      // 3. /v2/crawl on URL already in ledger -> 0 fetch calls!
      const c = await firecrawlCrawl(env, "https://example-daily.org/profile/jane-doe/", {
        fetchedPageUrls: ledger,
      });
      assert.equal(c.skippedAlreadyFetched, true);
      assert.equal(calledUrls.length, 0);

      // 4. Incremental pagination fetcher when ALL candidate pages are already in ledger -> 0 fetch calls!
      const inc = await fetchNextAuthorArchivePagesViaFirecrawl(
        env,
        ["https://example-daily.org/profile/jane-doe?page=2"],
        {
          authorName: "Jane Doe",
          domain: "example-daily.org",
          isPersonalSite: false,
          fetchedPageUrls: ledger,
        }
      );
      assert.equal(inc.usedFirecrawl, false);
      assert.equal(inc.skippedAlreadyFetchedCount, 1);
      assert.equal(calledUrls.length, 0);

      // 5. Cost-saving trigger gate: Layer 1 already has avatar + >= 5 works -> 0 Firecrawl calls!
      const gated = await enrichAuthorViaFirecrawl(
        {
          authorName: "Jane Doe",
          domain: "example-daily.org",
          isPersonalSite: false,
          existingAvatarUrl: "https://cdn.example-daily.org/jane.jpg",
          existingArticlesCount: 5,
        },
        env
      );
      assert.equal(gated.usedFirecrawl, false);
      assert.deepEqual(gated.endpointsUsed, []);
      assert.equal(calledUrls.length, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("runs cross-web discovery (NO single-site lock), scrapes profile with 0 Jev calls, and runs exactly 1 batched Jev call ONLY for uncertain cross-web candidates", async () => {
    const originalFetch = globalThis.fetch;
    const searchPayloads = [];
    const jevCalls = [];

    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;

        if (url === "https://api.firecrawl.dev/v2/search") {
          searchPayloads.push(body);
          return Response.json({
            success: true,
            data: {
              web: [
                {
                  title: "Elena Vance | Primary Paper",
                  url: "https://primary-paper.example/profile/elena-vance",
                },
                {
                  title: "Elena Vance on Sovereign Debt Networks",
                  url: "https://podcasts.apple.com/us/podcast/finance-hour/id999?i=1001",
                  description: "Interview with investigative reporter Elena Vance on offshore finance.",
                },
                {
                  title: "How Sanctions Actually Bite",
                  url: "https://second-magazine.example/2026/11/how-sanctions-actually-bite",
                  description: "By Elena Vance — cross-publication feature.",
                },
              ],
              news: [
                {
                  title: "Elena Vance Wins Local Marathon in Ohio",
                  url: "https://ohio-sports.example/2026/11/elena-vance-wins-marathon",
                  description: "College track runner Elena Vance finishes first.",
                },
                {
                  title: "Moneyland by Elena Vance review – compelling read",
                  url: "https://book-critic.example/2026/moneyland-by-elena-vance-review",
                },
              ],
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(1, 20, "primary-paper.example", "elena-vance"),
              links: ["https://primary-paper.example/profile/elena-vance?page=2"],
              metadata: {
                sourceURL: "https://primary-paper.example/profile/elena-vance",
                author: "Elena Vance",
                description: "Investigative journalist covering sovereign debt and offshore finance.",
              },
            },
          });
        }

        return new Response("Not Found", { status: 404 });
      };

      const env = {
        FIRECRAWL_API_KEY: "fc-crossweb-key",
        AI: {
          async run(model, inputs) {
            jevCalls.push({ model, inputs });
            assert.equal(model, "typesafe/jev-1.14.0");
            const qKeys = Object.keys(inputs.questions || {});
            const answers = {};
            for (const qk of qKeys) {
              const candKey = qk.replace("_authored_or_featured", "");
              const cand = inputs.state.candidates[candKey];
              // Approve podcast & cross-pub finance feature; reject Ohio marathon namesake!
              const isMatch = !String(cand.url).includes("ohio-sports.example");
              answers[qk] = { type: "noul", noul: isMatch ? 0.94 : 0.08 };
            }
            return {
              model: "jev-1.14.0",
              answers,
              usage: { input_tokens: 420, output_tokens: 0 },
            };
          },
        },
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Elena Vance",
          domain: "primary-paper.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        env
      );

      assert.equal(res.usedFirecrawl, true);
      // Verify cross-web search did NOT lock to `site:primary-paper.example` and kept total limit <= 10!
      assert.equal(searchPayloads.length, 1);
      assert.equal(searchPayloads[0].query.includes("site:"), false, "Non-X search must be cross-web");
      assert.deepEqual(searchPayloads[0].sources, [{ type: "web" }, { type: "news" }]);
      assert.equal(searchPayloads[0].limit, 5);

      // Exactly 1 batched Jev call ONLY for the 3 uncertain cross-web items (0 Jev calls for the 21 profile items!)
      assert.equal(jevCalls.length, 1, "Must batch all uncertain cross-web items into 1 single Jev call");
      const jevCandidateKeys = Object.keys(jevCalls[0].inputs.state.candidates);
      assert.equal(jevCandidateKeys.length, 3, "Only uncertain cross-web search items go to Jev (0 profile articles)");
      assert.equal(res.jevVerifiedCount, 2, "Must accept 2 verified cross-web works and reject 1 namesake");

      // Cross-platform works carry their OWN source_domain + content_kind!
      const crossPub = res.articles.find((a) => a.url.includes("second-magazine.example"));
      assert.ok(crossPub, "Verified cross-publication article must be included");
      assert.equal(crossPub.source_domain, "second-magazine.example");

      const podcast = res.articles.find((a) => a.url.includes("podcasts.apple.com/us/podcast/finance-hour"));
      assert.ok(podcast, "Verified podcast episode must be included");
      assert.equal(podcast.content_kind, "podcast");
      assert.equal(podcast.source_domain, "podcasts.apple.com");

      // Namesake marathon item and book review MUST be excluded!
      assert.equal(res.articles.some((a) => a.url.includes("ohio-sports.example")), false);
      assert.equal(res.articles.some((a) => a.url.includes("book-critic.example")), false);

      // Fetched profile page recorded in ledger; unseen pagination URL preserved for bottom-scroll!
      assert.ok(res.fetchedPageUrls.includes("https://primary-paper.example/profile/elena-vance"));
      assert.ok(res.nextArchiveUrls.includes("https://primary-paper.example/profile/elena-vance?page=2"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("makes 0 Jev calls when all articles come from an official scraped profile page, and falls back deterministically when Jev is unconfigured", async () => {
    const originalFetch = globalThis.fetch;
    let jevCalled = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(1, 22, "profile-only.example", "claire-wu"),
              metadata: { sourceURL: "https://profile-only.example/profile/claire-wu" },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Claire Wu",
          domain: "profile-only.example",
          isPersonalSite: false,
          profileUrl: "https://profile-only.example/profile/claire-wu",
        },
        {
          FIRECRAWL_API_KEY: "fc-key",
          AI: {
            async run() {
              jevCalled += 1;
              return { answers: {}, usage: { input_tokens: 0, output_tokens: 0 } };
            },
          },
        }
      );

      assert.equal(jevCalled, 0, "Official profile scrape achieving >=20 articles MUST emit 0 Jev calls");
      assert.equal(res.jevVerifiedCount, 0);
      assert.ok(res.articles.length >= 20);

      // Deterministic fallback when Jev is unconfigured
      const fallback = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Original Cross-Web Essay",
            url: "https://other.example/2026/essay",
            published_at: null,
            summary: null,
            source_name: "other.example",
            source_domain: "other.example",
            cover_image_url: null,
          },
          {
            title: "Weekly roundup mentioning Claire Wu",
            url: "https://other.example/2026/roundup",
            published_at: null,
            summary: null,
            source_name: "other.example",
            source_domain: "other.example",
            cover_image_url: null,
          },
        ],
        { authorName: "Claire Wu", primaryDomain: "profile-only.example" }
      );
      assert.equal(fallback.usedJev, false);
      assert.equal(fallback.accepted.length, 1);
      assert.equal(fallback.accepted[0].title, "Original Cross-Web Essay");
      assert.equal(fallback.rejectedCount, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fetchNextAuthorArchivePagesViaFirecrawl fetches only unseen archive pages at 1 credit/page, deduplicates articles, and advances nextArchiveUrls", async () => {
    const originalFetch = globalThis.fetch;
    const scrapedUrls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          assert.deepEqual(body.formats, ["markdown", "links"]);
          scrapedUrls.push(body.url);
          const pageNum = body.url.includes("page=2") ? 2 : 3;
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(pageNum, 4, "archive.example", "oliver"),
              links: [`https://archive.example/profile/oliver?page=${pageNum + 1}`],
              metadata: { sourceURL: body.url },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await fetchNextAuthorArchivePagesViaFirecrawl(
        { FIRECRAWL_API_KEY: "fc-page-key" },
        [
          "https://archive.example/profile/oliver", // already fetched!
          "https://archive.example/profile/oliver?page=2",
          "https://archive.example/profile/oliver?page=3",
        ],
        {
          authorName: "Oliver Bullough",
          domain: "archive.example",
          isPersonalSite: false,
          fetchedPageUrls: ["https://archive.example/profile/oliver"],
          existingArticleUrls: ["https://archive.example/2026/11/01/investigation-story-5"],
          maxPages: 2,
        }
      );

      assert.equal(res.ok, true);
      assert.equal(res.usedFirecrawl, true);
      assert.equal(res.skippedAlreadyFetchedCount, 1);
      assert.deepEqual(scrapedUrls, [
        "https://archive.example/profile/oliver?page=2",
        "https://archive.example/profile/oliver?page=3",
      ]);
      // Existing story-5 deduplicated cleanly; new page 2 + page 3 items returned
      assert.equal(
        res.articles.some((a) => a.url.includes("investigation-story-5")),
        false,
        "Already-stored article URL must be deduplicated"
      );
      assert.ok(res.articles.length >= 7);
      assert.ok(res.fetchedPageUrls.includes("https://archive.example/profile/oliver?page=2"));
      assert.ok(res.fetchedPageUrls.includes("https://archive.example/profile/oliver?page=3"));
      assert.ok(res.nextArchiveUrls.includes("https://archive.example/profile/oliver?page=4"));
      assert.equal(
        res.nextArchiveUrls.some((u) => canonicalizeFirecrawlUrl(u)?.includes("page=2")),
        false,
        "Fetched pages must never remain in nextArchiveUrls"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("static D9 guard: author-firecrawl.ts has ZERO Exa, ZERO Firecrawl Local, ZERO hardcoded editorial domains, and ZERO Worker anti-patterns", () => {
    const src = fs.readFileSync(path.join(WORKERS_DIR, "author-firecrawl.ts"), "utf8");
    const banned = [
      "api.exa.ai",
      "EXA_API_KEY",
      "FIRECRAWL_LOCAL_URL",
      "MULTI_AUTHOR_HOSTS",
      "theguardian.com",
      "nytimes.com",
      "theatlantic.com",
      "newyorker.com",
      "economist.com",
      "aeon.co",
      "quantamagazine.org",
      "noemamag.com",
      "washingtonpost.com",
      "bbc.co.uk",
      "wsj.com",
      ["Math", "random("].join("."),
      ["passThrough", "OnException("].join(""),
      ["as", "unknown", "as"].join(" "),
    ];
    for (const token of banned) {
      assert.equal(src.includes(token), false, `author-firecrawl.ts must not contain: ${token}`);
    }
    const colonAnyRe = new RegExp(`:\\s*${["an", "y"].join("")}\\b`);
    assert.equal(colonAnyRe.test(src), false, "author-firecrawl.ts must not contain colon-any type");
    assert.equal(src.includes("api.firecrawl.dev/v1"), false, "author-firecrawl.ts must be fully migrated to /v2");
  });
});
