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
  firecrawlFetchJson,
  firecrawlMap,
  firecrawlScrapeAuthor,
  firecrawlSearch,
  hasConflictingStructuredAuthorEvidence,
  hasMixedStructuredAuthorEvidence,
  hasExplicitAuthorAttribution,
  isCleanAuthorWorkItem,
  isFirecrawlConfigured,
  parseArchivePageMarkdownAndLinks,
  resolveFirecrawlTransport,
  shouldTriggerFirecrawlFallback,
  verifyCrossWebCandidatesWithJev,
} from "../author-firecrawl.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKERS_DIR = path.resolve(__dirname, "..");
const SVEN_FIRECRAWL_QUERY_MATRIX = JSON.parse(
  fs.readFileSync(path.join(__dirname, "fixtures", "firecrawl-sven-query-matrix.json"), "utf8")
);

function buildSampleArchiveMarkdown(pageNum, count, domain = "example-daily.org", slug = "oliver-bullough") {
  const displayName = slug.split("-").map((part) => part.charAt(0).toUpperCase() + part.slice(1)).join(" ");
  const startIdx = (pageNum - 1) * count + 1;
  const entries = [];
  for (let i = 0; i < count; i += 1) {
    const n = startIdx + i;
    const monthDay = String((i % 28) + 1).padStart(2, "0");
    entries.push(
      `[![Cover ${n}](https://cdn.${domain}/covers/story-${n}.jpg)](https://${domain}/2026/11/${monthDay}/investigation-story-${n})\n` +
        `## [Investigation Story ${n}: Tracing Capital Flows Across Borders](https://${domain}/2026/11/${monthDay}/investigation-story-${n})\n` +
        `Nov ${monthDay}, 2026 — By ${displayName}. Deep investigative report number ${n} into offshore legal structures.`
    );
  }
  const nextPage = pageNum + 1;
  const nextPage2 = pageNum + 2;
  return [
    `# ${displayName} | Example Daily`,
    "",
    `![Oliver Bullough](https://cdn.${domain}/portraits/oliver-headshot.jpg)`,
    "",
    "Investigative journalist and author covering offshore finance, shell companies, and economic history.",
    "",
    `[Follow on X](https://x.com/oliverbullough) · [Personal Website](https://oliverbullough.example/) · [Author RSS](https://${domain}/profile/${slug}/rss)`,
    `[Share on X](https://twitter.com/intent/tweet?text=hi) · [Site RSS](https://${domain}/rss.xml)`,
    `[B | Contributors](https://${domain}/index/contributors)`,
    `[Moneyland by ${displayName} review – the shadow world](https://${domain}/books/2018/sep/moneyland-by-${slug}-review)`,
    "",
    ...entries,
    "",
    `[Podcast Episode 42: Following the Money with ${displayName}](https://podcasts.apple.com/us/podcast/following-money/id12345?i=1000${pageNum})`,
    "",
    `[Next page](https://${domain}/profile/${slug}?page=${nextPage})`,
    `[Page ${nextPage2}](https://${domain}/profile/${slug}?page=${nextPage2})`,
  ].join("\n");
}

describe("Firecrawl Cloud v2 Strategy A — Transport, Cost Reduction & Deterministic Parser", () => {
  it("resolves Firecrawl v2 transport (CF AI Gateway BYOK primary without Authorization header, direct /v2 fallback, fail-closed unconfigured)", () => {
    assert.equal(FIRECRAWL_CLOUD_BASE_URL, "https://api.firecrawl.dev/v2");
    assert.equal(FIRECRAWL_TRIGGER_MIN_ARTICLES, 20);
    assert.equal(TARGET_INITIAL_ARTICLES, 20);
    assert.equal(MAX_FIRECRAWL_SEARCH_LIMIT, 10);

    // Cost-saving Layer 2 trigger gate: < 20 textual works OR missing avatar.
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 20 }), false);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 24 }), false);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: "https://cdn.example/a.jpg", articlesCount: 19 }), true);
    assert.equal(shouldTriggerFirecrawlFallback({ avatarUrl: null, articlesCount: 20 }), true);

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

  it("attributes Firecrawl AI Gateway BYOK calls without exposing content or mutating shared transport headers", async () => {
    const transport = resolveFirecrawlTransport({
      CF_AIG_TOKEN: "tok-aig",
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      CF_ACCOUNT_ID: "acct-123",
      CF_AIG_GATEWAY_ID: "gw-main",
    });
    const originalMetadataAbsent = transport.headers["cf-aig-metadata"];
    const seen = [];
    const result = await firecrawlFetchJson(transport, "/search", {
      body: { query: "author example", limit: 1 },
      action: "authors:firecrawl_search",
      fetchFn: async (url, init) => {
        seen.push({ url, init });
        return Response.json({ success: true, data: [] });
      },
    });

    assert.equal(result.ok, true);
    assert.equal(seen.length, 1);
    const metadata = JSON.parse(seen[0].init.headers["cf-aig-metadata"]);
    assert.deepEqual(metadata, {
      action: "authors:firecrawl_search",
      trigger: "system_author_enrichment",
      surface: "edge_worker",
    });
    assert.equal(transport.headers["cf-aig-metadata"], originalMetadataAbsent);

    const direct = resolveFirecrawlTransport({ FIRECRAWL_API_KEY: "fc-direct" });
    const directSeen = [];
    await firecrawlFetchJson(direct, "/search", {
      body: { query: "author example", limit: 1 },
      action: "authors:firecrawl_search",
      fetchFn: async (url, init) => {
        directSeen.push({ url, init });
        return Response.json({ success: true, data: [] });
      },
    });
    assert.equal(directSeen[0].init.headers["cf-aig-metadata"], undefined);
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

      // Verify exact 1-credit v2 payloads with onlyMainContent: true (zero "json" format, zero legacy jsonOptions!)
      assert.deepEqual(requests[0].body.formats, ["markdown", "links"]);
      assert.equal(requests[0].body.onlyMainContent, true, "/v2/scrape must send onlyMainContent: true");
      assert.equal(requests[0].body.jsonOptions, undefined);

      assert.deepEqual(requests[1].body.formats, ["markdown", "links"]);
      assert.equal(requests[1].body.onlyMainContent, true, "/v2/batch/scrape must send onlyMainContent: true");
      assert.equal(requests[1].body.jsonOptions, undefined);

      assert.deepEqual(requests[2].body.scrapeOptions.formats, ["markdown", "links"]);
      assert.equal(
        requests[2].body.scrapeOptions.onlyMainContent,
        true,
        "/v2/crawl scrapeOptions must send onlyMainContent: true"
      );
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
    assert.ok(parsed.articles[0].summary?.includes("By Oliver Bullough"));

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

  it("classifies content_kind accurately across article, book, podcast, newsletter, x_article, and video", () => {
    assert.equal(classifyFirecrawlContentKind("https://open.spotify.com/episode/abc123"), "podcast");
    assert.equal(classifyFirecrawlContentKind("https://podcasts.apple.com/us/podcast/ep/id1?i=2"), "podcast");
    assert.equal(
      classifyFirecrawlContentKind(
        "https://news-daily.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
        "The other Post Office scandal – podcast"
      ),
      "podcast"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://news-daily.example/news/audio/2026/sep/25/a-long-read-audio-edition",
        "A Long Read Audio Edition"
      ),
      "podcast"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://news-daily.example/world/2026/sep/25/hidden-wealth-report",
        "Hidden Wealth Report – podcast"
      ),
      "podcast"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://news-daily.example/world/2026/sep/25/hidden-wealth-report",
        "Hidden Wealth Report | Podcast"
      ),
      "podcast"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://news-daily.example/world/2026/sep/25/how-podcasts-changed-journalism",
        "How Podcasts Changed Journalism"
      ),
      "article"
    );
    assert.equal(classifyFirecrawlContentKind("https://writer.substack.com/p/deep-dive"), "newsletter");
    assert.equal(classifyFirecrawlContentKind("https://x.com/dkundel/status/190000001"), "x_article");
    assert.equal(
      classifyFirecrawlContentKind("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "Full Interview | Podcast"),
      "video"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://publisher.example/books/10461/empire-of-cotton-by-sven-beckert/",
        "Empire of Cotton"
      ),
      "book"
    );
    assert.equal(classifyFirecrawlContentKind("https://independent-essay.example/2026/11/slug"), "article");
    assert.equal(
      classifyFirecrawlContentKind(
        "https://example-daily.org/2026/01/08/the-old-order-is-dead",
        "The Old Order Is Dead. Do Not Resuscitate.",
        "The author also discusses this argument in a podcast episode released this week."
      ),
      "article",
      "summary-only podcast mentions must not reclassify an ordinary essay"
    );
    assert.equal(
      classifyFirecrawlContentKind(
        "https://example-daily.org/interviews/capitalism-conversation",
        "Episode 42: Capitalism and the Modern State"
      ),
      "podcast"
    );
  });

  it("separates publisher books from editorial text and rejects metadata or event notices", () => {
    const publisherBookUrl = "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/";
    assert.equal(classifyFirecrawlContentKind(publisherBookUrl, "Empire of Cotton"), "book");
    assert.equal(
      classifyFirecrawlContentKind("https://academic.example.edu/book/4463/chapter/123456", "Capitalism and the Countryside"),
      "article",
      "academic chapter paths must remain textual works rather than books"
    );
    assert.equal(
      classifyFirecrawlContentKind("https://academic.example.edu/book/4463/chapter-abstract/123456", "Capitalism and the Countryside"),
      "article",
      "academic chapter abstracts must remain textual works rather than books"
    );
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "Empire of Cotton", url: publisherBookUrl },
        { authorName: "Sven Beckert", isPersonalSite: false }
      ),
      true,
      "a canonical publisher book page may remain as a non-textual book work"
    );

    const rejected = [
      {
        title: "Global History, Globally: Research and Practice around the World",
        url: "https://www.goodreads.com/book/show/20758057-global-history-globally",
      },
      {
        title: "49 editions",
        url: "https://www.goodreads.com/work/editions/32645067-empire-of-cotton",
      },
      {
        title: "Empire of Cotton",
        url: "https://archive.org/details/empireofcottongl0000beck",
      },
      {
        title: "More Info | Mysite - Sven Beckert",
        url: "https://www.svenbeckert.com/more-info",
      },
      {
        title: "Book Talk: Capitalism. A Global History",
        url: "https://www.hist.uzh.ch/en/aktuelles/news/Book_talk_Capitalism_A_Global_History.html",
      },
    ];
    for (const item of rejected) {
      assert.equal(
        isCleanAuthorWorkItem(item, { authorName: "Sven Beckert", isPersonalSite: false }),
        false,
        `metadata/event notice must not enter the article bibliography: ${item.url}`
      );
    }

    const nytArticle = "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html";
    assert.equal(classifyFirecrawlContentKind(nytArticle, "The Old Order Is Dead. Do Not Resuscitate."), "article");
    assert.equal(
      isCleanAuthorWorkItem(
        {
          title: "The Old Order Is Dead. Do Not Resuscitate.",
          url: nytArticle,
          published_at: "2025-11-04T00:00:00.000Z",
        },
        { authorName: "Sven Beckert", isPersonalSite: false }
      ),
      true,
      "real dated byline articles must remain eligible"
    );
  });

  it("rejects .docx/.doc/.pdf CVs and retail bookstore search/product catalog URLs in scrape, /v2/search, and isCleanAuthorWorkItem, while classifying /audio/ episodes as podcast", async () => {
    // 1. Direct isCleanAuthorWorkItem assertions
    const badItems = [
      {
        title: "See Hannah Wohl's CV",
        url: "https://soc.northwestern.example/files/Wohl%20CV%20Nov%202025.docx",
      },
      {
        title: "HANNAH WOHL - Sociology - Northwestern",
        url: "https://soc.northwestern.example/files/Hannah%20Wohl%20CV.pdf",
      },
      {
        title: "Course Syllabus Slides",
        url: "https://soc.northwestern.example/files/Syllabus%202026.pptx",
      },
      {
        title: "See Hannah Wohl's CV",
        url: "https://hannahwohl.example/hannah-wohl-cv",
      },
      {
        title: "Curriculum Vitae",
        url: "https://hannahwohl.example/vita",
      },
      {
        title: "Hannah Wohl CV",
        url: "https://hannahwohl.example/profile-vita",
      },
      {
        title: "Oliver Bullough: Books",
        url: "https://www.amazon.com/Books-Oliver-Bullough/s?rh=n%3A283155%2Cp_27%3AOliver+Bullough",
      },
      {
        title: "Search Results for Oliver Bullough",
        url: "https://books-retail.example/s?k=Oliver+Bullough",
      },
      {
        title: "Keyword Book Search",
        url: "https://books-retail.example/s?field-keywords=Oliver+Bullough",
      },
      {
        title: "Moneyland Hardcover Edition",
        url: "https://books-retail.example/Moneyland-Oliver-Bullough/dp/125020870X",
      },
      {
        title: "Butler to the World",
        url: "https://books-retail.example/gp/product/125020870X",
      },
      {
        title: "Oliver Bullough Bookstore Catalog",
        url: "https://books-retail.example/author/oliver-bullough",
      },
      {
        title: "Oliver Bullough: Books",
        url: "https://books-retail.example/oliver-bullough-books",
      },
      {
        title: "Reading Lists",
        url: "https://review-site.example/reading-lists/",
      },
      {
        title: "50 Years of BR",
        url: "https://review-site.example/50-years/",
      },
      {
        title: "Biography & Memoir",
        url: "https://book-publisher.example/books/biography-memoir",
        summary: "Explore our Biography & Memoir titles.",
      },
      {
        title: "Health & Wellness",
        url: "https://book-publisher.example/books/health-and-wellness",
      },
      {
        title: "Mind, Body, Spirit",
        url: "https://book-publisher.example/books/mind-body-spirit",
      },
    ];

    for (const bad of badItems) {
      assert.equal(
        isCleanAuthorWorkItem(bad, { authorName: "Oliver Bullough", isPersonalSite: false }),
        false,
        `isCleanAuthorWorkItem must reject: ${bad.title} (${bad.url})`
      );
    }

    // Legitimate dated works & publisher audio podcast articles MUST pass
    assert.equal(
      isCleanAuthorWorkItem(
        {
          title: "The other Post Office scandal – podcast",
          url: "https://news-daily.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
          published_at: "2026-09-25T00:00:00.000Z",
          content_kind: "article",
        },
        { authorName: "Oliver Bullough", isPersonalSite: false }
      ),
      true
    );
    assert.equal(
      isCleanAuthorWorkItem(
        {
          title: "How to Write a Tech CV",
          url: "https://career-blog.example/2026/05/how-to-write-a-tech-cv",
          published_at: "2026-05-01T00:00:00.000Z",
        },
        { authorName: "Jane Writer", isPersonalSite: false }
      ),
      true
    );

    // 2. Markdown archive scrape rejects .docx/.pdf CVs and bookstore links, and tags /audio/ as podcast
    const md = [
      "# Hannah Wohl",
      "",
      "- [See Hannah Wohl's CV](https://soc.northwestern.example/files/Wohl%20CV%20Nov%202025.docx)",
      "- [HANNAH WOHL - Sociology - Northwestern](https://soc.northwestern.example/files/Hannah%20Wohl%20CV.pdf)",
      "- [Oliver Bullough: Books](https://www.amazon.com/Books-Oliver-Bullough/s?rh=n%3A283155)",
      "- [Moneyland Paperback](https://books-retail.example/Moneyland/dp/125020870X)",
      "- [Butler to the World](https://books-retail.example/gp/product/125020870X)",
      "- [What are OnlyFans creators really selling?](https://news-daily.example/news/2026/dec/08/what-are-onlyfans-creators-really-selling)",
      "- [The other Post Office scandal – podcast](https://news-daily.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast)",
    ].join("\n");

    const parsed = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news-daily.example/profile/hannah-wohl",
      markdown: md,
      authorName: "Hannah Wohl",
      isPersonalSite: false,
    });
    assert.deepEqual(
      parsed.articles.map((a) => ({ title: a.title, kind: a.content_kind })),
      [
        { title: "What are OnlyFans creators really selling?", kind: "article" },
        { title: "The other Post Office scandal – podcast", kind: "podcast" },
      ]
    );

    // 3. Firecrawl /v2/search rejects .docx/.pdf CVs and bookstore search URLs while keeping /audio/ podcasts
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              web: [
                {
                  title: "See Hannah Wohl's CV",
                  url: "https://soc.northwestern.example/files/Wohl%20CV%20Nov%202025.docx",
                },
                {
                  title: "HANNAH WOHL - Sociology - Northwestern",
                  url: "https://soc.northwestern.example/files/Hannah%20Wohl%20CV.pdf",
                },
                {
                  title: "Oliver Bullough: Books",
                  url: "https://www.amazon.com/Books-Oliver-Bullough/s?rh=n%3A283155",
                },
                {
                  title: "The other Post Office scandal – podcast",
                  url: "https://news-daily.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
                  description: "Audio investigation episode featuring Oliver Bullough.",
                },
              ],
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const searchResult = await enrichAuthorViaFirecrawl(
        {
          authorName: "Oliver Bullough",
          domain: "news-daily.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        { FIRECRAWL_API_KEY: "fc-doc-retail-test" }
      );
      assert.deepEqual(
        searchResult.articles.map((a) => ({ title: a.title, content_kind: a.content_kind })),
        [{ title: "The other Post Office scandal – podcast", content_kind: "podcast" }]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Firecrawl Cloud v2 Strategy A — Search Credit Cap, Cross-Web Discovery, Jev Batch & Zero Duplicate Credits", () => {
  it("does not treat quotations as authorship but preserves explicit guest/interview evidence", () => {
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Markets reassess industrial policy",
          url: "https://news.example/markets-reassess-industrial-policy",
          summary: "According to Sven Beckert, capitalism reshaped the modern world.",
        },
        "Sven Beckert"
      ),
      false,
      "a quotation of the author in a third-party report must not bypass attribution verification"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Podcast Episode 9: Empire of Cotton with Sven Beckert",
          url: "https://podcasts.example/empire-of-cotton-sven-beckert",
          summary: null,
        },
        "Sven Beckert"
      ),
      true,
      "podcast/interview context may count as explicit featuring evidence"
    );
  });

  it("does not treat a reviewed book citation as the review article byline", async () => {
    const reasonCandidate = {
      title: "This 1300-page anticapitalist history gets a few things wrong",
      url: "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/",
      summary: "Capitalism: A Global History, by Sven Beckert, Penguin Press, 1,344 pages, $49. Adam Smith, widely considered the first major theorist of ...",
    };
    assert.equal(
      hasExplicitAuthorAttribution(reasonCandidate, "Sven Beckert"),
      false,
      "a bibliographic citation in a review summary is not evidence that the review itself is by the target author"
    );

    const wrongAuthorEvidence = {
      ...reasonCandidate,
      page_evidence: [
        "exact_author_name_found: yes",
        "page_title: This 1300-page anticapitalist history gets a few things wrong",
        "meta_author: Phillip W. Magness",
        "meta_description: Capitalism: A Global History, by Sven Beckert, Penguin Press",
      ].join("\n"),
    };
    assert.equal(hasConflictingStructuredAuthorEvidence(wrongAuthorEvidence, "Sven Beckert"), true);
    const verified = await verifyCrossWebCandidatesWithJev(
      {},
      [wrongAuthorEvidence],
      { authorName: "Sven Beckert", primaryDomain: "aeon.co" },
      { fetchPageEvidence: false }
    );
    assert.equal(verified.accepted.length, 0);
    assert.equal(verified.rejectedCount, 1);
  });

  it("does not treat publisher URL slugs about a reviewed book as article authorship", () => {
    for (const candidate of [
      {
        title: "‘Empire of Cotton,’ by Sven Beckert",
        url: "https://www.nytimes.com/2015/01/04/books/review/empire-of-cotton-by-sven-beckert.html",
        summary: null,
      },
      {
        title: "Capitalism, as Woven Through Cotton",
        url: "https://www.nytimes.com/2014/12/30/books/empire-of-cotton-by-sven-beckert.html",
        summary: null,
      },
    ]) {
      assert.equal(
        hasExplicitAuthorAttribution(candidate, "Sven Beckert"),
        false,
        `${candidate.url} describes the reviewed book's author, not the review article byline`
      );
    }
  });

  it("does not preaccept or destructively reject a false-positive byline contradicted by wrong-author metadata", async () => {
    const candidate = {
      title: "This 1300-page anticapitalist history gets a few things wrong",
      url: "https://reason.com/2025/12/29/this-1300-page-anticapitalist-history-gets-a-few-things-wrong/",
      summary: null,
      page_evidence: [
        "exact_author_name_found: yes",
        "meta_author: Phillip W. Magness",
        "byline: Sven Beckert",
        "meta_description: Capitalism: A Global History, by Sven Beckert, Penguin Press",
      ].join("\n"),
    };

    assert.equal(hasConflictingStructuredAuthorEvidence(candidate, "Sven Beckert"), false);
    assert.equal(hasMixedStructuredAuthorEvidence(candidate, "Sven Beckert"), true);
    const verified = await verifyCrossWebCandidatesWithJev(
      {},
      [candidate],
      { authorName: "Sven Beckert", primaryDomain: "aeon.co" },
      { fetchPageEvidence: false }
    );
    assert.equal(verified.accepted.length, 0, "weak positive byline evidence must not override explicit wrong-author metadata");
    assert.equal(verified.rejectedCount, 0, "conflicting positive evidence is uncertain, not destructive negative evidence");
    assert.equal(verified.unevaluated.length, 1);
    assert.equal(verified.incomplete, true);
  });

  it("does not treat photo credits after another writer's byline as article authorship", () => {
    const parsed = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news.example/author/sven-beckert",
      markdown: [
        "[Markets reassess industrial policy](https://news.example/2025/01/02/markets-reassess-industrial-policy)",
        "By Phillip W. Magness. Photograph by Sven Beckert",
        "",
        "[Coauthored capitalism essay](https://news.example/2025/01/03/coauthored-capitalism-essay)",
        "By Phillip W. Magness and Sven Beckert",
      ].join("\n"),
      authorName: "Sven Beckert",
      isPersonalSite: false,
    });

    const photoCreditOnly = parsed.articles.find((article) => article.title === "Markets reassess industrial policy");
    assert.equal(photoCreditOnly?.author_name ?? null, null, "a photo credit after another writer's byline must not become the target author's byline");
    const coauthored = parsed.articles.find((article) => article.title === "Coauthored capitalism essay");
    assert.equal(coauthored?.author_name, "Sven Beckert", "a real coauthor in the leading byline must remain valid evidence");

    const partialName = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news.example/author/john-smith",
      markdown: [
        "[Partial-name byline article](https://news.example/2025/01/04/partial-name-byline-article)",
        "By John Smithson",
      ].join("\n"),
      authorName: "John Smith",
      isPersonalSite: false,
    });
    assert.equal(
      partialName.articles.find((article) => article.title === "Partial-name byline article")?.author_name ?? null,
      null,
      "John Smithson must not satisfy John Smith's complete-name byline boundary"
    );

    const reviewObjectCitation = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news.example/author/phillip-w-magness",
      markdown: [
        "[Book review object citation](https://news.example/2025/01/05/book-review-object-citation)",
        "By Phillip W. Magness. Capitalism: A Global History, by Sven Beckert",
      ].join("\n"),
      authorName: "Sven Beckert",
      isPersonalSite: false,
    });
    assert.equal(
      reviewObjectCitation.articles.find((article) => article.title === "Book review object citation")?.author_name ?? null,
      null,
      "a reviewed book citation after the real writer's sentence must not become the target author's byline"
    );

    const suffixCoauthor = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news.example/author/jane-doe",
      markdown: [
        "[Suffix coauthor article](https://news.example/2025/01/06/suffix-coauthor-article)",
        "By Robert Smith Jr. and Jane Doe",
      ].join("\n"),
      authorName: "Jane Doe",
      isPersonalSite: false,
    });
    assert.equal(
      suffixCoauthor.articles.find((article) => article.title === "Suffix coauthor article")?.author_name ?? null,
      "Jane Doe",
      "a name suffix such as Jr. must not hide a later valid coauthor"
    );
  });

  it("recognizes target authors after earlier coauthors in structured metadata", async () => {
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Coauthored capitalism essay",
          url: "https://news.example/2025/01/03/coauthored-capitalism-essay",
          summary: null,
          page_evidence: "meta_author: Phillip W. Magness | Sven Beckert",
        },
        "Sven Beckert"
      ),
      true,
      "a target author after the first pipe-separated coauthor is still explicit structured evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Search excerpt photo credit article",
          url: "https://news.example/2025/01/04/search-excerpt-photo-credit-article",
          summary: "Byline: Phillip W. Magness. Photograph by Sven Beckert. Capitalism is changing.",
        },
        "Sven Beckert"
      ),
      false,
      "a search excerpt beginning with 'Byline:' is not structured page evidence and must not turn a later photo credit into deterministic authorship"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Archive card explicit byline article",
          url: "https://news.example/2025/01/04/archive-card-explicit-byline-article",
          summary: "Byline: Sven Beckert",
        },
        "Sven Beckert"
      ),
      true,
      "a standalone publisher archive-card byline label remains deterministic authorship evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Archive card photo credit article",
          url: "https://news.example/2025/01/04/archive-card-photo-credit-article",
          summary: "Byline: Jane Doe | Photography by John Smith",
        },
        "John Smith"
      ),
      false,
      "a photography segment in a byline label is not article authorship evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Written-by archive card article",
          url: "https://news.example/2025/01/04/written-by-archive-card-article",
          summary: "Byline: Written by Jane Doe",
        },
        "Jane Doe"
      ),
      true,
      "a standalone 'Written by' label remains explicit writer evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Editor-credit archive card article",
          url: "https://news.example/2025/01/04/editor-credit-archive-card-article",
          summary: "Byline: Written by Jane Doe and edited by John Smith",
        },
        "John Smith"
      ),
      false,
      "an editing role after the writer byline is not article authorship evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Trailing photo-credit archive card article",
          url: "https://news.example/2025/01/04/trailing-photo-credit-archive-card-article",
          summary: "Byline: Jane Doe (photo credit)",
        },
        "Jane Doe"
      ),
      false,
      "a photo-credit role qualifier after the name is not writer evidence"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Editor-credit writer archive card article",
          url: "https://news.example/2025/01/04/editor-credit-writer-archive-card-article",
          summary: "Byline: Written by Jane Doe and edited by John Smith",
        },
        "Jane Doe"
      ),
      true,
      "the writer remains valid when a later editor is credited"
    );
    assert.equal(
      hasExplicitAuthorAttribution(
        {
          title: "Unicode-equivalent archive card article",
          url: "https://news.example/2025/01/04/unicode-equivalent-archive-card-article",
          summary: "Byline: Sinéad O’Neill",
        },
        "Sinead O'Neill"
      ),
      true,
      "Unicode normalization and apostrophe variants must not erase equivalent byline evidence"
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: "# Coauthored capitalism essay\n\nCapitalism is changing.",
              rawHtml: [
                "<html><head>",
                '<meta name="author" content="Phillip W. Magness">',
                '<meta name="description" content="A coauthored essay about capitalism.">',
                '<meta name="author" content="Sven Beckert">',
                "</head><body>Article</body></html>",
              ].join(""),
              metadata: { statusCode: 200 },
            },
          });
        }
        return new Response("Forbidden", { status: 403 });
      };
      const result = await verifyCrossWebCandidatesWithJev(
        { FIRECRAWL_API_KEY: "fc-evidence-test" },
        [
          {
            title: "Coauthored capitalism essay",
            url: "https://news.example/2025/01/03/coauthored-capitalism-essay",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );
      assert.equal(result.accepted.length, 1, "later coauthor meta tags must remain available even when a description appears after the first author tag");
      assert.match(result.accepted[0]?.page_evidence || "", /meta_author: Phillip W\. Magness \| Sven Beckert/);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("preserves interviews as uncertain when the host interviewer owns the structured byline", async () => {
    const candidate = {
      title: "A conversation about capitalism",
      url: "https://interviews.example/sven-beckert-capitalism",
      summary: null,
      page_evidence: [
        "exact_author_name_found: yes",
        "meta_author: Interviewer Example",
        "author_contexts: Interview with Sven Beckert about the history of capitalism",
      ].join("\n"),
    };

    assert.equal(hasMixedStructuredAuthorEvidence(candidate, "Sven Beckert"), true);
    const verified = await verifyCrossWebCandidatesWithJev(
      {},
      [candidate],
      { authorName: "Sven Beckert", primaryDomain: "aeon.co" },
      { fetchPageEvidence: false }
    );
    assert.equal(verified.accepted.length, 0, "guest evidence must not bypass Jev when the host owns the structured byline");
    assert.equal(verified.rejectedCount, 0, "an interviewee must not be deleted merely because the interviewer is the page author");
    assert.equal(verified.unevaluated.length, 1);
  });

  it("refuses attribution evidence redirects into private or metadata destinations", async () => {
    const originalFetch = globalThis.fetch;
    const requestedUrls = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        requestedUrls.push(url);
        if (url === "https://publisher.example/redirecting-work") {
          return new Response(null, {
            status: 302,
            headers: { location: "http://169.254.169.254/latest/meta-data" },
          });
        }
        return new Response("metadata", { status: 200, headers: { "content-type": "text/html" } });
      };
      const result = await verifyCrossWebCandidatesWithJev(
        { },
        [{
          title: "Redirecting work",
          url: "https://publisher.example/redirecting-work",
          published_at: null,
          summary: null,
          source_name: null,
          cover_image_url: null,
        }],
        { authorName: "Sven Beckert", primaryDomain: "aeon.co" },
        { unattributedFallback: "reject", fetchPageEvidence: true }
      );
      assert.equal(result.accepted.length, 0);
      assert.equal(
        requestedUrls.some((url) => url.includes("169.254.169.254")),
        false,
        "redirect validation must happen before following each attribution-evidence hop"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("keeps blocked ambiguous evidence unevaluated when Jev is absent even in reject-fallback mode", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Forbidden", { status: 403 });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Ambiguous capitalism essay",
            url: "https://publisher.example/ambiguous-capitalism-essay",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.co" },
        { unattributedFallback: "reject", fetchPageEvidence: true }
      );
      assert.equal(result.accepted.length, 0);
      assert.equal(result.rejectedCount, 0, "Jev absence plus blocked evidence must not become a negative verdict");
      assert.equal(result.unevaluated.length, 1);
      assert.equal(result.unevaluated[0]?.page_evidence_fetch_failed, true);
      assert.equal(result.incomplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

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

      // 5. Cost-saving trigger gate: Layer 1 already has avatar + >= 20 textual works -> 0 Firecrawl calls!
      const gated = await enrichAuthorViaFirecrawl(
        {
          authorName: "Jane Doe",
          domain: "example-daily.org",
          isPersonalSite: false,
          existingAvatarUrl: "https://cdn.example-daily.org/jane.jpg",
          existingArticlesCount: 20,
        },
        env
      );
      assert.equal(gated.usedFirecrawl, false);
      assert.deepEqual(gated.endpointsUsed, []);
      assert.equal(calledUrls.length, 0);

      // 6. Podcast/video URL volume must never satisfy the textual-work target. Even when 20
      // podcast URLs already exist, an explicit textual count of 0 still triggers cross-web discovery.
      const podcastOnly = await enrichAuthorViaFirecrawl(
        {
          authorName: "Jane Doe",
          domain: "example-daily.org",
          isPersonalSite: false,
          existingAvatarUrl: "https://cdn.example-daily.org/jane.jpg",
          existingArticlesCount: 0,
          existingArticleUrls: Array.from({ length: 20 }, (_, i) => `https://podcasts.apple.com/episode-${i + 1}`),
        },
        env
      );
      assert.equal(podcastOnly.usedFirecrawl, true);
      assert.ok(podcastOnly.endpointsUsed.includes("search"));
      assert.ok(calledUrls.some((call) => call.url === "https://api.firecrawl.dev/v2/search"));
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
      assert.equal(jevCandidateKeys.length, 1, "Only the namesake remains for Jev; exact-evidence cross-web items are accepted deterministically and reviews are pre-rejected");
      assert.equal(res.jevVerifiedCount, 0, "The only Jev candidate is the rejected namesake; exact-evidence works do not consume Jev verification");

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

  it("continues across multiple distinct authoritative author profiles while textual works remain below 20", async () => {
    const originalFetch = globalThis.fetch;
    const scrapedProfileUrls = [];
    const profileUrls = [
      "https://primary-paper.example/author/elena-vance",
      "https://second-magazine.example/by/elena-vance",
      "https://third-journal.example/writers/elena-vance",
    ];

    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              web: profileUrls.map((profileUrl, i) => ({
                title: `Elena Vance | Profile ${i + 1}`,
                url: profileUrl,
              })),
              news: [],
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          scrapedProfileUrls.push(body?.url);
          const host = new URL(body.url).hostname.replace(/^www\./, "");
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(1, 1, host, "elena-vance"),
              links: [],
              metadata: { sourceURL: body.url, author: "Elena Vance" },
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Elena Vance",
          domain: "primary-paper.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        { FIRECRAWL_API_KEY: "fc-multi-profile-test" }
      );

      assert.deepEqual(scrapedProfileUrls, profileUrls);
      assert.equal(res.articles.filter((a) => a.content_kind === "article").length, 3);
      assert.ok(res.sameAs.includes("https://second-magazine.example/by/elena-vance"));
      assert.ok(res.sameAs.includes("https://third-journal.example/writers/elena-vance"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("runs targeted bibliographic search and scrapes byline/publication-index sources for sparse bibliographies", async () => {
    const originalFetch = globalThis.fetch;
    const searchQueries = [];
    const searchPayloads = [];
    const scrapedUrls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchQueries.push(body?.query);
          searchPayloads.push(body);
          if (body?.query === '"Sven Beckert"') {
            return Response.json({
              success: true,
              data: {
                web: [
                  {
                    title: "Sven Beckert | Harvard Scholars",
                    url: "https://sbeckert.scholars.harvard.edu/people/sven-beckert",
                  },
                  {
                    title: "Sven Beckert on How Capitalism Won",
                    url: "https://podcasts.apple.com/us/podcast/sven-beckert-on-how-capitalism-won/id1693218758?i=1000746683830",
                    description: "Podcast appearance",
                  },
                  {
                    title: "Empire of Cotton by Sven Beckert",
                    url: "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
                    description: "By Sven Beckert",
                    author: "Sven Beckert",
                  },
                ],
                news: [],
              },
            });
          }
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [
                  { title: "Sven Beckert - The New York Times", url: "https://www.nytimes.com/by/sven-beckert" },
                  { title: "Publications | Sven Beckert", url: "https://sbeckert.scholars.harvard.edu/publications" },
                  { title: "Publications | John Beckert", url: "https://jbeckert.scholars.harvard.edu/publications" },
                  { title: "Publications", url: "https://svenbeckert.com/publications" },
                  { title: "Publications", url: "https://scholars.example/people/beckert/publications" },
                  {
                    title: "Slavery and Capitalism",
                    url: "https://www.chronicle.com/article/slavery-and-capitalism/",
                    description: "By Sven Beckert",
                    author: "Sven Beckert",
                  },
                ],
                news: [],
              },
            });
          }
          if (body?.query === '"Sven Beckert" guest columnist') {
            return Response.json({
              success: true,
              data: {
                web: [
                  { title: "Sven Beckert, The Atlantic", url: "https://www.theatlantic.com/author/sven-beckert/" },
                ],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          scrapedUrls.push(body?.url);
          if (body?.url === "https://www.nytimes.com/by/sven-beckert") {
            return Response.json({
              success: true,
              data: {
                markdown: [
                  "# Sven Beckert - The New York Times",
                  "",
                  "## [The Old Order Is Dead. Do Not Resuscitate.](https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html)",
                  "Nov. 4, 2025 — Guest essay by Sven Beckert.",
                  "",
                  "## [How Sweet It Is. And How Malignant.](https://www.nytimes.com/2018/07/23/books/review/james-walvin-sugar.html)",
                  "July 23, 2018 — Nonfiction review by Sven Beckert.",
                ].join("\n"),
                links: [],
                metadata: { sourceURL: body.url, author: "Sven Beckert" },
              },
            });
          }
          if (body?.url === "https://www.theatlantic.com/author/sven-beckert/") {
            return Response.json({
              success: true,
              data: {
                markdown: [
                  "# Sven Beckert, The Atlantic",
                  "",
                  "## [Empire of Cotton](https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/)",
                  "Cotton is so ubiquitous as to be almost invisible.",
                  "Sven Beckert",
                  "December 12, 2014",
                ].join("\n"),
                links: [],
                metadata: { sourceURL: body.url, author: "Sven Beckert" },
              },
            });
          }
          if (body?.url === "https://sbeckert.scholars.harvard.edu/people/sven-beckert") {
            return Response.json({
              success: true,
              data: {
                markdown: "# Sven Beckert | Harvard Scholars",
                links: [],
                metadata: { sourceURL: body.url, author: "Sven Beckert" },
              },
            });
          }
          if (body?.url === "https://sbeckert.scholars.harvard.edu/publications") {
            return Response.json({
              success: true,
              data: {
                markdown: [
                  "# Publications | Sven Beckert",
                  "",
                  "[From Tuskegee to Togo](https://www.jstor.org/stable/3659276?seq=1)",
                ].join("\n"),
                links: [],
                metadata: { sourceURL: body.url },
              },
            });
          }
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
        },
        { FIRECRAWL_API_KEY: "fc-targeted-bibliography-test" }
      );

      assert.deepEqual(
        SVEN_FIRECRAWL_QUERY_MATRIX.queries['"Sven Beckert" op-ed'].positive_hit_shapes,
        ["nytimes_byline_archive", "nytimes_2025_article", "chronicle_article"],
        "contract fixture must retain the live Firecrawl matrix evidence behind the op-ed facet"
      );
      assert.ok(
        SVEN_FIRECRAWL_QUERY_MATRIX.queries['"Sven Beckert" guest columnist'].positive_hit_shapes.includes("atlantic_author_archive"),
        "contract fixture must retain the live Firecrawl matrix evidence behind the guest-columnist facet"
      );
      assert.ok(searchQueries.includes('"Sven Beckert" op-ed'));
      assert.ok(searchQueries.includes('"Sven Beckert" guest columnist'));
      for (const query of ['"Sven Beckert" op-ed', '"Sven Beckert" guest columnist']) {
        assert.equal(
          searchPayloads.find((body) => body?.query === query)?.limit,
          10,
          "targeted facets must use the same limit=10 recall shape as the live Firecrawl matrix; Atlantic/Chronicle ranked positions 9–10 in production evidence"
        );
      }
      assert.equal(searchQueries.includes('"Sven Beckert" guest essay'), false, 'two strong editorial archives must cap lower-value facets');
      assert.equal(searchQueries.includes('"Sven Beckert" longform'), false);
      assert.equal(searchQueries.includes('"Sven Beckert" newspaper'), false);
      assert.equal(searchQueries.some((query) => typeof query === "string" && query.includes("inurl:")), false, 'real Firecrawl matrix invalidated inurl-only recall');
      assert.ok(scrapedUrls.includes("https://www.nytimes.com/by/sven-beckert"));
      assert.ok(scrapedUrls.includes("https://www.theatlantic.com/author/sven-beckert/"));
      assert.ok(scrapedUrls.includes("https://sbeckert.scholars.harvard.edu/people/sven-beckert"));
      assert.ok(
        scrapedUrls.includes("https://sbeckert.scholars.harvard.edu/publications"),
        "an independently discovered bibliography index must not be skipped merely because a profile on the same host was scraped"
      );
      assert.ok(
        scrapedUrls.includes("https://svenbeckert.com/publications"),
        "a compact full-name bibliography host must qualify even when the index title is generic"
      );
      assert.ok(
        !scrapedUrls.includes("https://jbeckert.scholars.harvard.edu/publications"),
        "a same-surname publication index without complete-name evidence must not be trusted as this author's bibliography"
      );
      assert.ok(
        !scrapedUrls.includes("https://scholars.example/people/beckert/publications"),
        "a shared surname nested under /people must not bypass complete-name bibliography verification"
      );
      assert.equal(
        res.articles.find((article) => article.url === "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/")?.content_kind,
        "book",
        "publisher book-product pages must be preserved as books rather than counted as articles"
      );
      assert.equal(
        res.articles.find((article) => article.url === "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html")?.author_name,
        "Sven Beckert",
        "immediate archive-card byline text must become exact per-item attribution evidence"
      );
      assert.equal(
        res.articles.find((article) => article.url === "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/")?.author_name,
        "Sven Beckert",
        "a standalone exact-name archive-card line is deterministic byline evidence"
      );
      for (const expected of [
        "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html",
        "https://www.nytimes.com/2018/07/23/books/review/james-walvin-sugar.html",
        "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/",
        "https://www.chronicle.com/article/slavery-and-capitalism/",
        "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/",
      ]) {
        assert.ok(
          res.articles.some((article) => article.url === expected),
          `targeted bibliographic discovery must include ${expected}`
        );
      }
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fetches bounded page evidence for uncertain search candidates and keeps blocked evidence incomplete", async () => {
    const originalFetch = globalThis.fetch;
    const directEvidenceFetches = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          if (body?.query === '"Sven Beckert"') {
            return Response.json({
              success: true,
              data: {
                web: [
                  {
                    title: "Slavery and Capitalism",
                    url: "https://chronicle.example/article/slavery-and-capitalism/",
                    description: null,
                  },
                  {
                    title: "A blocked public essay",
                    url: "https://blocked.example/article/blocked-public-essay",
                    description: null,
                  },
                ],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://chronicle.example/article/slavery-and-capitalism/") {
          directEvidenceFetches.push(url);
          return new Response('<html><head><meta name="parsely-author" content="Sven Beckert"></head><body>Article</body></html>', {
            status: 200,
            headers: { "content-type": "text/html" },
          });
        }
        if (url === "https://blocked.example/article/blocked-public-essay") {
          directEvidenceFetches.push(url);
          return new Response("blocked", { status: 403 });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
        },
        {
          FIRECRAWL_API_KEY: "fc-targeted-evidence-test",
          AI: {
            async run() {
              return {
                model: "jev-1.14.0",
                answers: {
                  c0_authored_or_featured: { type: "noul", noul: 0.05 },
                },
                usage: { input_tokens: 1, output_tokens: 0 },
              };
            },
          },
        }
      );

      assert.deepEqual(directEvidenceFetches.sort(), [
        "https://blocked.example/article/blocked-public-essay",
        "https://chronicle.example/article/slavery-and-capitalism/",
      ]);
      const chronicle = res.articles.find((article) => article.url === "https://chronicle.example/article/slavery-and-capitalism/");
      assert.ok(chronicle, "exact metadata evidence must accept the public Chronicle-shaped work");
      assert.match(chronicle.page_evidence || "", /meta_author: Sven Beckert/i);
      assert.equal(
        res.articles.some((article) => article.url === "https://blocked.example/article/blocked-public-essay"),
        false,
        "a blocked candidate without evidence must not be accepted merely because search returned it"
      );
      assert.equal(res.attributionIncomplete, true, "blocked evidence must prevent terminal bibliographic exhaustion");
      assert.equal(res.targetedBibliographySearchCompleted, true, "successful empty targeted query facets still count as executed");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat an already fetched targeted archive as an unattempted archive failure", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [{ title: "Sven Beckert - The New York Times", url: "https://www.nytimes.com/by/sven-beckert" }],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          throw new Error("already fetched archive must not consume another scrape credit");
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
          fetchedPageUrls: ["https://www.nytimes.com/by/sven-beckert"],
        },
        { FIRECRAWL_API_KEY: "fc-already-fetched-archive-test" }
      );

      assert.equal(res.targetedBibliographySearchCompleted, true);
      assert.deepEqual(res.targetedEditorialArchiveFailures, []);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not let duplicate or foreign-bylined hits suppress fallback bibliography facets", async () => {
    const originalFetch = globalThis.fetch;
    const searchQueries = [];
    const duplicateUrl = "https://opinion.example/essays/existing-sven-essay";
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchQueries.push(body?.query);
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [{ title: "Existing essay by Sven Beckert", url: duplicateUrl }],
                news: [],
              },
            });
          }
          if (body?.query === '"Sven Beckert" guest columnist') {
            return Response.json({
              success: true,
              data: {
                web: [
                  {
                    title: "Markets and cotton",
                    url: "https://opinion.example/essays/markets-and-cotton",
                    description: "By Jane Smith",
                  },
                ],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
          existingArticleUrls: [duplicateUrl],
        },
        { FIRECRAWL_API_KEY: "fc-fallback-hit-quality-test" }
      );

      assert.ok(
        searchQueries.includes('"Sven Beckert" guest essay'),
        "duplicate or foreign-bylined hits must not count as useful editorial recall that suppresses fallback facets"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not retry a failed archive scrape in later targeted facets", async () => {
    const originalFetch = globalThis.fetch;
    const scrapeCounts = new Map();
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [
                  { title: "Sven Beckert - The New York Times", url: "https://www.nytimes.com/by/sven-beckert" },
                  { title: "Sven Beckert, The Atlantic", url: "https://www.theatlantic.com/author/sven-beckert/" },
                ],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          scrapeCounts.set(body?.url, (scrapeCounts.get(body?.url) || 0) + 1);
          if (body?.url === "https://www.nytimes.com/by/sven-beckert") {
            return Response.json({
              success: true,
              data: {
                markdown: "# Access denied",
                links: [],
                metadata: { sourceURL: body.url, statusCode: 403 },
              },
            });
          }
          if (body?.url === "https://www.theatlantic.com/author/sven-beckert/") {
            return Response.json({
              success: true,
              data: {
                markdown: "## [Empire of Cotton](https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/)",
                links: ["https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/"],
                metadata: { sourceURL: body.url, statusCode: 200 },
              },
            });
          }
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
        },
        { FIRECRAWL_API_KEY: "fc-no-duplicate-archive-attempt-test" }
      );

      assert.equal(scrapeCounts.get("https://www.nytimes.com/by/sven-beckert"), 1);
      assert.equal(scrapeCounts.get("https://www.theatlantic.com/author/sven-beckert/"), 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("marks a broad-search profile failure incomplete when targeted facets rediscover it", async () => {
    const originalFetch = globalThis.fetch;
    const scrapeCounts = new Map();
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          if (body?.query === '"Sven Beckert"' || body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [
                  {
                    title: "Sven Beckert, Contributor",
                    url: "https://magazine.example/contributors/sven-beckert",
                  },
                ],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          scrapeCounts.set(body?.url, (scrapeCounts.get(body?.url) || 0) + 1);
          if (body?.url === "https://magazine.example/contributors/sven-beckert") {
            return Response.json({
              success: true,
              data: {
                markdown: "# Access denied",
                links: [],
                metadata: { sourceURL: body.url, statusCode: 403 },
              },
            });
          }
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const result = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
        },
        { FIRECRAWL_API_KEY: "fc-rediscovered-blocked-profile-test" }
      );

      assert.equal(scrapeCounts.get("https://magazine.example/contributors/sven-beckert"), 1);
      assert.equal(
        result.targetedBibliographySearchCompleted,
        false,
        "a previously failed broad-search profile must become incomplete evidence once targeted search identifies it as bibliographic"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat a failed targeted author-archive scrape as completed deep search", async () => {
    const originalFetch = globalThis.fetch;
    const searchQueries = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchQueries.push(body?.query);
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [{ title: "Sven Beckert - The New York Times", url: "https://www.nytimes.com/by/sven-beckert" }],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          if (body?.url === "https://www.nytimes.com/by/sven-beckert") {
            return Response.json({
              success: true,
              data: {
                markdown: "# Access denied\\n\\nPlease verify you are human.",
                links: [],
                metadata: { sourceURL: body.url, statusCode: 403 },
              },
            });
          }
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          existingArticlesCount: 1,
        },
        { FIRECRAWL_API_KEY: "fc-targeted-scrape-failure-test" }
      );

      assert.deepEqual(
        searchQueries.filter((query) =>
          [
            '"Sven Beckert" op-ed',
            '"Sven Beckert" guest columnist',
            '"Sven Beckert" guest essay',
            '"Sven Beckert" longform',
            '"Sven Beckert" newspaper',
          ].includes(query)
        ),
        [
          '"Sven Beckert" op-ed',
          '"Sven Beckert" guest columnist',
        ],
        "once the complementary default facets surface an editorial hit, redundant fallback facets must not burn credits"
      );
      assert.equal(res.targetedBibliographySearchCompleted, false);
      assert.deepEqual(res.targetedEditorialArchiveFailures, ["https://www.nytimes.com/by/sven-beckert"]);
      assert.ok(
        res.errors.some((error) => error.includes("target_status_403")),
        "target-page 403 metadata must surface as a scrape failure rather than a successful empty bibliography"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not count duplicate search hits toward the targeted bibliography target", async () => {
    const originalFetch = globalThis.fetch;
    const searchQueries = [];
    const duplicateUrl = "https://opinion.example/essays/existing-sven-essay";
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/search") {
          searchQueries.push(body?.query);
          if (body?.query === '"Sven Beckert" op-ed') {
            return Response.json({
              success: true,
              data: {
                web: [{ title: "Existing essay by Sven Beckert", url: duplicateUrl }],
                news: [],
              },
            });
          }
          return Response.json({ success: true, data: { web: [], news: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({ success: true, data: { markdown: "", links: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          forceTrigger: true,
          existingArticlesCount: 19,
          existingArticleUrls: [duplicateUrl],
        },
        { FIRECRAWL_API_KEY: "fc-duplicate-target-test" }
      );

      assert.ok(
        searchQueries.includes('"Sven Beckert" guest columnist'),
        "a duplicate hit already present in the bibliography must not satisfy the target and suppress the next facet"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects site-wide PBS recommendations unless the candidate page carries exact author evidence", async () => {
    const originalFetch = globalThis.fetch;
    const correctCapitalism = "https://www.pbs.org/newshour/nation/west-got-rich-modern-capitalism-born";
    const correctSlavery = "https://www.pbs.org/newshour/nation/americas-first-big-business-railroads-slavery";
    const negativeUrls = [
      "https://www.pbs.org/my-station/",
      "https://www.pbs.org/newshour/politics/senate-turns-down-resolution-to-reject-trumps-nuclear-deal-with-saudi-arabia",
      "https://www.pbs.org/newshour/politics/shamed-for-slow-election-results-california-sped-up-vote-counting-this-year-heres-how",
      "https://www.pbs.org/newshour/world/syria-faces-multiple-crises-and-slow-progress-two-years-after-assads-regime-ended",
      "https://www.pbs.org/newshour/world/lawsuit-says-chatgpt-helped-canada-school-shooter-avoid-detection-as-she-plotted-killings",
      "https://www.pbs.org/newshour/nation/nypd-and-national-guard-increase-subway-presence-after-fatal-attack-on-chinese-chef",
    ];
    const pbsMarkdown = [
      "# Sven Beckert | PBS NewsHour",
      "",
      `[How the West got rich and modern capitalism was born](${correctCapitalism})`,
      `[America's first big business? Not the railroads, but slavery](${correctSlavery})`,
      `[Explore More from My Station](${negativeUrls[0]})`,
      `[Senate turns down resolution to reject Trump's nuclear deal with Saudi Arabia](${negativeUrls[1]})`,
      `[Shamed for slow election results, California sped up vote counting this year. Here's how](${negativeUrls[2]})`,
      `[Syria faces multiple crises and slow progress two years after Assad's regime ended](${negativeUrls[3]})`,
      `[Lawsuit says ChatGPT helped Canada school shooter avoid detection as she plotted killings](${negativeUrls[4]})`,
      `[NYPD and National Guard increase subway presence after fatal attack on Chinese chef](${negativeUrls[5]})`,
    ].join("\n");

    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: pbsMarkdown,
              links: [],
              metadata: { sourceURL: body?.url, author: "Sven Beckert" },
            },
          });
        }
        if (url === correctCapitalism || url === correctSlavery) {
          const phrase = url === correctCapitalism
            ? "argues Harvard historian Sven Beckert, author of Empire of Cotton"
            : "For too long, historian Sven Beckert argues, historians have depicted slavery as a non-capitalist Southern pathology";
          return new Response(
            `<html><head><title>PBS transcript</title><meta name="description" content="${phrase}"></head><body>${phrase}</body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (negativeUrls.includes(url)) {
          return new Response(
            "<html><head><title>PBS NewsHour</title><meta name=\"description\" content=\"Unrelated news report\"></head><body>Unrelated news report</body></html>",
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "aeon.co",
          isPersonalSite: false,
          profileUrl: "https://www.pbs.org/newshour/author/sven-beckert",
          existingArticlesCount: 0,
        },
        {
          FIRECRAWL_API_KEY: "fc-pbs-precision-test",
          AI: {
            async run(model, inputs) {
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
        }
      );

      for (const expected of [correctCapitalism, correctSlavery]) {
        assert.ok(
          res.articles.some((article) => article.url === expected),
          `exact-evidence PBS Sven work must be retained: ${expected}`
        );
      }
      for (const forbidden of negativeUrls) {
        assert.ok(
          !res.articles.some((article) => article.url === forbidden),
          `site-wide/navigation PBS item must be rejected: ${forbidden}`
        );
      }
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
      assert.equal(fallback.accepted.length, 0);
      assert.equal(fallback.unevaluated.length, 1);
      assert.equal(fallback.unevaluated[0].title, "Original Cross-Web Essay");
      assert.equal(fallback.rejectedCount, 1);
      assert.equal(fallback.incomplete, true);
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

  it("rejects live-observed navbar, storefront, helpdesk, and academic-department junk links while preserving real articles, podcasts, and personal-site short essays", () => {
    const noisyMultiAuthorMarkdown = [
      "# Oliver Bullough",
      "",
      // Navbar / promo / storefront / helpdesk links (from live prod bug on multi-author scrapes)
      "- [Reading Lists](https://review-site.example/reading-lists/)",
      "- [50 Years of BR](https://review-site.example/50-years/)",
      "- [Browse All Issues](https://review-site.example/issues)",
      "- [Subscribe now](https://review-site.example/subscribe/)",
      "- [Biography & Memoir](https://book-publisher.example/genres/biography-memoir/)",
      "- [Health & Wellness](https://book-publisher.example/books/health-and-wellness)",
      "- [Mind, Body, Spirit](https://book-publisher.example/books/mind-body-spirit)",
      "- [Mystery & Thriller](https://book-publisher.example/books/mystery-thriller)",
      "- [Sci-Fi & Fantasy](https://book-publisher.example/books/sci-fi-and-fantasy)",
      "- [Accessibility Statement](https://book-publisher.example/accessibility/)",
      "- [Press & Publicity](https://book-publisher.example/publicity/)",
      "- [eCommerce Order Support](https://support.book-publisher.example/order-support)",
      "- [Helpdesk Ticket Portal](https://publisher-help.zendesk.com/hc/en-us/articles/123)",
      "- [Contact HBG](https://book-publisher.example/contact/)",
      // Academic department sidebar links (from live prod bug on .edu faculty pages)
      "- [Research Overview](https://soc.university.edu/research)",
      "- [Conversation Analysis](https://soc.university.edu/research/conversation-analysis)",
      "- [Gender and Sexuality](https://soc.university.edu/research/gender-and-sexuality)",
      "- [Global Studies](https://soc.university.edu/research/global-studies)",
      "- [Race, Ethnicity, Nation](https://soc.university.edu/research/race-ethnicity-nation)",
      "- [Faculty Directory](https://soc.university.edu/people)",
      "- [World](https://news-paper.example/world)",
      "- [Opinion](https://news-paper.example/opinion)",
      "",
      // Real journalism articles & podcasts MUST pass cleanly
      "## [What are OnlyFans creators really selling?](https://news-paper.example/news/2026/dec/08/what-are-onlyfans-creators-really-selling)",
      "Dec 8, 2026 — A sociological portrait of intimacy and platform labor in the creator economy.",
      "",
      "## [How Offshore Shell Companies Reshaped Global Finance](https://intl-magazine.example/features/how-offshore-shell-companies-reshaped-finance)",
      "",
      "[Moneyland and Kleptocracy with Oliver Bullough](https://podcasts.apple.com/us/podcast/longform/id100?i=5001)",
    ].join("\n");

    const parsedMulti = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://news-paper.example/profile/oliverbullough",
      markdown: noisyMultiAuthorMarkdown,
      authorName: "Oliver Bullough",
      isPersonalSite: false,
    });

    const multiTitles = parsedMulti.articles.map((a) => a.title);
    const bannedJunkTitles = [
      "Reading Lists",
      "50 Years of BR",
      "Browse All Issues",
      "Subscribe now",
      "Biography & Memoir",
      "Health & Wellness",
      "Mind, Body, Spirit",
      "Mystery & Thriller",
      "Sci-Fi & Fantasy",
      "Accessibility Statement",
      "Press & Publicity",
      "eCommerce Order Support",
      "Helpdesk Ticket Portal",
      "Contact HBG",
      "Research Overview",
      "Conversation Analysis",
      "Gender and Sexuality",
      "Global Studies",
      "Race, Ethnicity, Nation",
      "Faculty Directory",
      "World",
      "Opinion",
    ];
    for (const junk of bannedJunkTitles) {
      assert.equal(
        multiTitles.includes(junk),
        false,
        `Junk chrome/storefront/department link must be strictly rejected: ${junk}`
      );
    }

    assert.deepEqual(multiTitles, [
      "What are OnlyFans creators really selling?",
      "How Offshore Shell Companies Reshaped Global Finance",
      "Moneyland and Kleptocracy with Oliver Bullough",
    ]);

    // Personal-site short essay titles (like paulgraham.com/avg.html -> "Beating the Averages") MUST still pass!
    const personalMarkdown = [
      "# Paul Graham",
      "",
      "- [Beating the Averages](https://essays-personal.example/avg.html)",
      "- [Superlinear Returns](https://essays-personal.example/superlinear.html)",
      "- [Subscribe now](https://essays-personal.example/subscribe)",
      "- [Accessibility Statement](https://essays-personal.example/accessibility)",
    ].join("\n");

    const parsedPersonal = parseArchivePageMarkdownAndLinks({
      pageUrl: "https://essays-personal.example/articles.html",
      markdown: personalMarkdown,
      authorName: "Paul Graham",
      isPersonalSite: true,
    });

    assert.deepEqual(
      parsedPersonal.articles.map((a) => a.title),
      ["Beating the Averages", "Superlinear Returns"]
    );
  });

  it("rejects chrome, storefront, helpdesk, and taxonomy junk even when returned directly by /v2/search", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              web: [
                { title: "Reading Lists", url: "https://review.example/reading-lists/" },
                { title: "50 Years of BR", url: "https://review.example/50-years/" },
                { title: "Browse All Issues", url: "https://review.example/issues" },
                { title: "Subscribe now", url: "https://review.example/subscribe" },
                { title: "Biography & Memoir", url: "https://books.example/catalog/biography-memoir" },
                { title: "Mind, Body, Spirit", url: "https://books.example/category/mind-body-spirit" },
                { title: "eCommerce Order Support", url: "https://support.books.example/orders" },
                { title: "Support FAQ", url: "https://publisher.zendesk.com/hc/en-us/articles/99" },
                { title: "Contact HBG", url: "https://books.example/contact" },
                { title: "Research Overview", url: "https://soc.state.edu/research" },
                { title: "Gender and Sexuality", url: "https://soc.state.edu/research/gender-and-sexuality" },
                { title: "Race, Ethnicity, Nation", url: "https://soc.state.edu/research/race-ethnicity-nation" },
                {
                  title: "How Offshore Trusts Reshaped Global Finance",
                  url: "https://intl-journal.example/2026/11/how-offshore-trusts-reshaped-global-finance",
                  description: "By Oliver Bullough — cross-border investigation.",
                },
              ],
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Oliver Bullough",
          domain: "primary-news.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        { FIRECRAWL_API_KEY: "fc-search-filter-test" }
      );

      assert.deepEqual(
        res.articles.map((a) => a.title),
        ["How Offshore Trusts Reshaped Global Finance"]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("discovers primary-domain profile via /v2/map when cross-web search only finds storefront /contributor/ pages, and prioritizes cleanDomain first", async () => {
    const originalFetch = globalThis.fetch;
    const mapCalls = [];
    const scrapeCalls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;

        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              web: [
                {
                  title: "Oliver Bullough | Book Publisher Storefront",
                  url: "https://big-bookgroup.example/contributor/oliver-bullough/",
                },
                {
                  title: "Oliver Bullough | Review Magazine",
                  url: "https://literary-review.example/author/oliver-bullough",
                },
              ],
              news: [],
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/map") {
          mapCalls.push(body);
          return Response.json({
            success: true,
            links: [
              "https://primary-daily.example/profile/other-writer",
              "https://primary-daily.example/profile/oliverbullough",
              "https://primary-daily.example/profile/oliverbullough/rss",
            ],
          });
        }

        if (url === "https://api.firecrawl.dev/v2/scrape") {
          assert.equal(body.onlyMainContent, true);
          scrapeCalls.push(body.url);
          if (body.url === "https://primary-daily.example/profile/oliverbullough") {
            return Response.json({
              success: true,
              data: {
                markdown: buildSampleArchiveMarkdown(1, 20, "primary-daily.example", "oliver-bullough"),
                metadata: {
                  sourceURL: "https://primary-daily.example/profile/oliverbullough",
                  author: "Oliver Bullough",
                },
              },
            });
          }
          return Response.json({
            success: true,
            data: { markdown: "", metadata: { sourceURL: body.url } },
          });
        }

        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Oliver Bullough",
          domain: "primary-daily.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        { FIRECRAWL_API_KEY: "fc-map-priority-test" }
      );

      assert.equal(res.usedFirecrawl, true);
      assert.equal(mapCalls.length, 1, "Must call /v2/map once on cleanDomain when search missed primary profile");
      assert.equal(mapCalls[0].url, "https://primary-daily.example/");
      assert.equal(mapCalls[0].search, "Oliver Bullough");
      assert.equal(mapCalls[0].limit, 10);

      assert.equal(
        res.profileUrl,
        "https://primary-daily.example/profile/oliverbullough",
        "Primary domain profile discovered via /v2/map must take #1 priority over third-party /contributor/ storefront"
      );
      assert.equal(
        scrapeCalls[0],
        "https://primary-daily.example/profile/oliverbullough",
        "First /v2/scrape must target primary-domain profile"
      );
      assert.equal(
        scrapeCalls.some((u) => u.includes("big-bookgroup.example/contributor/")),
        false,
        "Must NOT waste scrape credits on storefront /contributor/ once primary profile satisfies 20+ works"
      );
      assert.ok(res.articles.length >= 20);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("deprioritizes storefront /contributor/ and academic .edu /people/ profiles behind journalism /author/ profiles when primary /v2/map yields no match", async () => {
    const originalFetch = globalThis.fetch;
    const scrapeCalls = [];
    const scrapeRequests = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;

        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({
            success: true,
            data: {
              web: [
                {
                  title: "Elena Vance | Book Catalog",
                  url: "https://catalog-books.example/authors/47124/elena-vance/",
                },
                {
                  title: "Elena Vance | Reader Metadata",
                  url: "https://reader-metadata.example/author/list/97917.Elena_Vance",
                },
                {
                  title: "Elena Vance | Book Storefront",
                  url: "https://books-store.example/contributor/elena-vance/",
                },
                {
                  title: "Elena Vance | Sociology Department",
                  url: "https://soc.state.edu/people/elena-vance",
                },
                {
                  title: "Elena Vance | Independent Journal",
                  url: "https://independent-journal.example/author/elena-vance",
                },
              ],
            },
          });
        }

        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }

        if (url === "https://api.firecrawl.dev/v2/scrape") {
          scrapeCalls.push(body.url);
          scrapeRequests.push(body);
          return Response.json({
            success: true,
            data: {
              markdown: buildSampleArchiveMarkdown(1, 20, "independent-journal.example", "elena-vance"),
              rawHtml: '<html><head><link rel="alternate" type="application/rss+xml" href="https://independent-journal.example/author/elena-vance/rss.xml"></head><body></body></html>',
              metadata: { sourceURL: body.url, author: "Elena Vance" },
            },
          });
        }

        return new Response("Not Found", { status: 404 });
      };

      const res = await enrichAuthorViaFirecrawl(
        {
          authorName: "Elena Vance",
          domain: "unmapped-daily.example",
          isPersonalSite: false,
          existingArticlesCount: 0,
        },
        { FIRECRAWL_API_KEY: "fc-sort-test" }
      );

      assert.equal(res.profileUrl, "https://independent-journal.example/author/elena-vance");
      assert.deepEqual(scrapeCalls, ["https://independent-journal.example/author/elena-vance"]);
      assert.deepEqual(
        scrapeRequests[0]?.formats,
        ["markdown", "links", "rawHtml"],
        "high-precision editorial author archives must request rawHtml for head-level feed discovery"
      );
      assert.match(
        res.archiveHtmlByUrl?.["https://independent-journal.example/author/elena-vance"]?.html || "",
        /rel="alternate"/,
        "archive rawHtml must be returned for Layer 1 native-feed discovery"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("isCleanAuthorWorkItem strictly rejects live-observed mega-menu, corporate, and academic-department junk while passing real news, podcasts, academic papers, and personal essays", () => {
    const liveJunkItems = [
      { title: "US politics", url: "https://daily-news.example/us-news/us-politics" },
      { title: "Midterms 2026", url: "https://daily-news.example/us-news/midterms-2026" },
      { title: "Climate crisis", url: "https://daily-news.example/environment/climate-crisis" },
      { title: "Middle East", url: "https://daily-news.example/world/middleeast" },
      { title: "US immigration", url: "https://daily-news.example/us-news/us-immigration" },
      { title: "The Filter", url: "https://daily-news.example/thefilter" },
      { title: "View all Opinion", url: "https://daily-news.example/commentisfree" },
      { title: "Opinion videos", url: "https://daily-news.example/commentisfree/video" },
      { title: "Opinion videos", url: "https://daily-news.example/videos/opinion" },
      { title: "Author Events", url: "https://book-publisher.example/landing-page/author-events" },
      { title: "Author Events", url: "https://book-publisher.example/info/author-events" },
      {
        title: "About Hachette Book Group",
        url: "https://book-publisher.example/landing-page/about-hachette-book-group",
      },
      {
        title: "About Hachette Book Group",
        url: "https://book-publisher.example/company/about-hachette-book-group",
        summary: "Corporate overview of Hachette Book Group and its imprints.",
      },
      {
        title: "Privacy Policy.",
        url: "https://book-publisher.example/legal-notice",
        summary: "Read our privacy policy.",
      },
      { title: "Our Leadership", url: "https://book-publisher.example/leadership" },
      { title: "Our Leadership", url: "https://book-publisher.example/company/our-leadership" },
      { title: "Code of Ethics", url: "https://book-publisher.example/code-of-ethics" },
      { title: "Code of Ethics", url: "https://book-publisher.example/company/code-of-ethics" },
      {
        title: "Social Movements",
        url: "https://soc.ucsb.edu/research/social-movements",
        summary: "Faculty working on social movements.",
      },
      {
        title: "Undergraduate Studies Overview",
        url: "https://soc.ucsb.edu/undergraduate-studies/overview",
      },
      {
        title: "Undergraduate Studies Overview",
        url: "https://soc.ucsb.edu/info/undergraduate-studies-overview",
      },
      {
        title: "Prospective Majors",
        url: "https://soc.ucsb.edu/undergraduate-studies/prospective-majors",
      },
      {
        title: "Change Of Major Procedures",
        url: "https://soc.ucsb.edu/undergraduate-studies/change-major-procedures",
      },
      {
        title: "Change Of Major Procedures",
        url: "https://soc.ucsb.edu/dept/change-major-procedures",
      },
      {
        title: "Undergraduate Research Opportunities",
        url: "https://soc.ucsb.edu/undergraduate-studies/undergraduate-research-opportunities",
      },
      {
        title: "Undergraduate Research Opportunities",
        url: "https://soc.ucsb.edu/info/undergraduate-research-opportunities",
      },
      { title: "Honors Program", url: "https://soc.ucsb.edu/undergraduate-studies/honors-program" },
      { title: "Honors Program", url: "https://soc.ucsb.edu/info/honors-program" },
      {
        title: "Conversation Analysis",
        url: "https://soc.ucsb.edu/research/conversation-analysis",
        summary: "Departmental research area in conversation analysis.",
      },
      {
        title: "Global Studies",
        url: "https://soc.ucsb.edu/research/global-studies",
        summary: "Departmental research area in global studies.",
      },
    ];

    for (const junk of liveJunkItems) {
      assert.equal(
        isCleanAuthorWorkItem(junk, { authorName: "Oliver Bullough", isPersonalSite: false }),
        false,
        `isCleanAuthorWorkItem must reject live junk: ${junk.title} (${junk.url})`
      );
    }

    // Legitimate multi-author works MUST pass cleanly
    const validMultiAuthorWorks = [
      {
        title: "Inside the Shadow Economy of Offshore Shell Companies",
        url: "https://daily-news.example/world/2026/nov/12/inside-the-shadow-economy-offshore-shells",
        published_at: "2026-11-12T00:00:00.000Z",
      },
      {
        title: "About Time",
        url: "https://daily-news.example/culture/2026/may/04/about-time",
        published_at: "2026-05-04T00:00:00.000Z",
      },
      {
        title: "The other Post Office scandal – podcast",
        url: "https://daily-news.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
      },
      {
        title: "Moneyland and Kleptocracy with Oliver Bullough",
        url: "https://podcasts.apple.com/us/podcast/longform/id100?i=5001",
      },
      {
        title: "Bound by Creativity",
        url: "https://journals.sagepub.com/doi/10.1177/00031224211022800",
      },
      {
        title: "Aesthetic Judgment",
        url: "https://www.sciencedirect.com/science/article/pii/S0304422X20301234",
      },
      {
        title: "Creative Visions",
        url: "https://www.jstor.org/stable/43998123",
      },
      {
        title: "How Sociologists Study Contemporary Art Markets and Valuation",
        url: "https://academic-press.example/journals/sociology-art-markets",
      },
      {
        title: "Dated Research Findings on Platform Labor",
        url: "https://soc.ucsb.edu/research/platform-labor-2026",
        published_at: "2026-06-01T00:00:00.000Z",
      },
      {
        title: "Interview on Offshore Finance",
        url: "https://www.youtube.com/watch?v=abc123xyz",
      },
      {
        title: "Longform thread on kleptocracy",
        url: "https://x.com/oliverbullough/status/1900000000000000001",
      },
    ];

    for (const valid of validMultiAuthorWorks) {
      assert.equal(
        isCleanAuthorWorkItem(valid, { authorName: "Oliver Bullough", isPersonalSite: false }),
        true,
        `isCleanAuthorWorkItem must keep genuine multi-author work: ${valid.title} (${valid.url})`
      );
    }

    // Personal-site short essays MUST still pass cleanly
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "Beating the Averages", url: "https://essays-personal.example/avg.html" },
        { authorName: "Paul Graham", isPersonalSite: true }
      ),
      true
    );
    assert.equal(
      isCleanAuthorWorkItem(
        { title: "Superlinear Returns", url: "https://essays-personal.example/superlinear.html" },
        { authorName: "Paul Graham", isPersonalSite: true }
      ),
      true
    );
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

  it("static Firecrawl v1 shutdown guard: extraction, URL resolver, and cost registry never reference Cloud v1", () => {
    for (const fileName of ["extract.ts", "url-resolver.ts", "author-firecrawl.ts", "cost-budget-guard.ts"]) {
      const productionSrc = fs.readFileSync(path.join(WORKERS_DIR, fileName), "utf8");
      assert.equal(
        productionSrc.includes("api.firecrawl.dev/v1"),
        false,
        `${fileName} must never call Firecrawl Cloud v1 (shutdown returns HTTP 410)`
      );
      assert.equal(
        productionSrc.includes("firecrawl-v1-scrape"),
        false,
        `${fileName} must use the v2 Firecrawl pricing/model identifier`
      );
      for (const legacyV1Field of ["jsonOptions", "changeTrackingOptions", "screenshot@fullPage"]) {
        assert.equal(
          productionSrc.includes(legacyV1Field),
          false,
          `${fileName} must use Firecrawl v2 structured formats rather than legacy ${legacyV1Field}`
        );
      }
    }
  });
});

describe("Attribution verification fail-closed hardening", () => {
  it("treats missing Jev answers as unevaluated rather than negative verdicts", async () => {
    const result = await verifyCrossWebCandidatesWithJev(
      {
        AI: {
          async run() {
            return {
              model: "jev-1.14.0",
              answers: {
                c0_authored_or_featured: { type: "noul", noul: 0.95 },
              },
              usage: { input_tokens: 1, output_tokens: 0 },
            };
          },
        },
      },
      [
        {
          title: "Capitalism archive item 1",
          url: "https://archive.example/sven/candidate-1",
          published_at: null,
          summary: null,
          source_name: null,
          cover_image_url: null,
        },
        {
          title: "Capitalism archive item 2",
          url: "https://archive.example/sven/candidate-2",
          published_at: null,
          summary: null,
          source_name: null,
          cover_image_url: null,
        },
      ],
      { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
      { unattributedFallback: "reject", fetchPageEvidence: false, preserveUnavailableEvidence: true }
    );

    assert.equal(result.accepted.length, 1);
    assert.equal(result.rejectedCount, 0, "a missing model answer must not count as a rejection");
    assert.equal(result.unevaluated.length, 1);
    assert.equal(result.unevaluated[0]?.url, "https://archive.example/sven/candidate-2");
    assert.equal(result.incomplete, true);
  });

  it("preserves legacy rows when publisher evidence is unavailable even if Jev returns low confidence", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("blocked", { status: 403 });
      const result = await verifyCrossWebCandidatesWithJev(
        {
          AI: {
            async run() {
              return {
                model: "jev-1.14.0",
                answers: {
                  c0_authored_or_featured: { type: "noul", noul: 0.05 },
                },
                usage: { input_tokens: 1, output_tokens: 0 },
              };
            },
          },
        },
        [
          {
            title: "Capitalism archive item",
            url: "https://archive.example/sven/blocked-evidence",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0);
      assert.equal(result.rejectedCount, 0, "unavailable page evidence is not proof of non-authorship");
      assert.equal(result.unevaluated.length, 1);
      assert.equal(result.incomplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("keeps explicit byline evidence found before the attribution byte cap", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const oversizedHtml = `<html><head><title>Long archive page</title><meta name="author" content="Sven Beckert"></head><body>${"x".repeat(220 * 1024)}</body></html>`;
      globalThis.fetch = async () => new Response(oversizedHtml, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Capitalism archive item",
            url: "https://archive.example/sven/oversized-explicit-html",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 1, "explicit evidence inside the bounded prefix remains positive proof");
      assert.equal(result.unevaluated.length, 0);
      assert.equal(result.rejectedCount, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses selective Firecrawl scrape evidence when publisher HTML blocks direct fetches", async () => {
    const originalFetch = globalThis.fetch;
    const firecrawlScrapes = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          firecrawlScrapes.push(body?.url);
          return Response.json({
            success: true,
            data: {
              markdown: "# The Old Order Is Dead\n\nBy Sven Beckert",
              rawHtml: '<html><head><meta name="parsely-author" content="Sven Beckert"></head><body>Article</body></html>',
              metadata: { statusCode: 200, author: "Sven Beckert" },
            },
          });
        }
        return new Response("Forbidden", { status: 403 });
      };
      const result = await verifyCrossWebCandidatesWithJev(
        { FIRECRAWL_API_KEY: "fc-evidence-test" },
        [
          {
            title: "The Old Order Is Dead",
            url: "https://nyt-like.example/opinion/the-old-order-is-dead",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.deepEqual(firecrawlScrapes, ["https://nyt-like.example/opinion/the-old-order-is-dead"]);
      assert.equal(result.accepted.length, 1, "selective Firecrawl extraction must recover publisher-blocked byline evidence");
      assert.match(result.accepted[0]?.page_evidence || "", /meta_author: Sven Beckert/);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat a byline-free Firecrawl preview as negative attribution evidence", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: "# The Old Order Is Dead\\n\\nCapitalism is changing.",
              metadata: { statusCode: 200 },
            },
          });
        }
        return new Response("Forbidden", { status: 403 });
      };
      const result = await verifyCrossWebCandidatesWithJev(
        {
          FIRECRAWL_API_KEY: "fc-evidence-test",
          AI: {
            async run() {
              return {
                model: "jev-1.14.0",
                answers: { c0_authored_or_featured: { type: "noul", noul: 0.05 } },
                usage: { input_tokens: 1, output_tokens: 0 },
              };
            },
          },
        },
        [
          {
            title: "The Old Order Is Dead",
            url: "https://nyt-like.example/opinion/the-old-order-is-dead",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0);
      assert.equal(result.rejectedCount, 0, "a partial markdown preview without a byline must not become destructive negative evidence");
      assert.equal(result.unevaluated.length, 1);
      assert.equal(result.incomplete, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accepts structured JSON-LD article author evidence", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@type": "NewsArticle",
        headline: "Slavery and Capitalism",
        author: [{ "@type": "Person", name: "Sven Beckert", url: "https://example.com/author/sven-beckert" }],
      })}</script></head><body>Article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Slavery and Capitalism",
            url: "https://chronicle.example/article/slavery-and-capitalism/",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 1, "schema.org NewsArticle author is deterministic attribution evidence");
      assert.match(result.accepted[0]?.page_evidence || "", /jsonld_author: Sven Beckert/);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat a reviewed book's JSON-LD author as the article writer", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          { "@type": "NewsArticle", headline: "Review of Empire of Cotton" },
          { "@type": "Book", name: "Empire of Cotton", author: { "@type": "Person", name: "Sven Beckert" } },
        ],
      })}</script></head><body>Review</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "A review of a cotton history book",
            url: "https://review.example/books/cotton-history-review",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0, "Book authorship inside a reviewed-work graph is not article byline evidence");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses a byline from a split JSON-LD article node when the first node has none", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const candidateUrl = "https://news.example/articles/split-metadata-essay";
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          {
            "@type": "NewsArticle",
            headline: "Split metadata essay",
            url: candidateUrl,
          },
          {
            "@type": "NewsArticle",
            headline: "Split metadata essay",
            author: { "@type": "Person", name: "Sven Beckert" },
          },
        ],
      })}</script></head><body>Article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Split metadata essay",
            url: candidateUrl,
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 1, "split JSON-LD article metadata must not discard the sibling byline");
      assert.match(result.accepted[0]?.page_evidence || "", /jsonld_author: Sven Beckert/);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("accepts JSON-LD bylines when a print URL identifies its canonical article URL", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const candidateUrl = "https://news.example/print/articles/canonical-essay";
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@type": "NewsArticle",
        headline: "Canonical essay",
        url: "https://news.example/articles/canonical-essay",
        author: { "@type": "Person", name: "Sven Beckert" },
      })}</script></head><body>Print article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Canonical essay",
            url: candidateUrl,
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 1, "print/amp article variants must not lose the canonical article byline");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prefers an exact candidate JSON-LD identity over a conflicting print-variant byline", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const candidateUrl = "https://news.example/articles/canonical-essay";
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          {
            "@type": "NewsArticle",
            headline: "Canonical essay",
            url: candidateUrl,
            author: { "@type": "Person", name: "Other Writer" },
          },
          {
            "@type": "NewsArticle",
            headline: "Canonical essay print",
            url: "https://news.example/print/articles/canonical-essay",
            author: { "@type": "Person", name: "Sven Beckert" },
          },
        ],
      })}</script></head><body>Article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Canonical essay",
            url: candidateUrl,
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0, "an exact candidate byline must not be merged with a conflicting print-variant byline");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not borrow a sibling JSON-LD byline when that sibling identifies a different article", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const candidateUrl = "https://news.example/articles/candidate-no-byline";
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          {
            "@type": "NewsArticle",
            headline: "Candidate essay",
            url: candidateUrl,
          },
          {
            "@type": "NewsArticle",
            headline: "Related essay",
            url: "https://news.example/articles/related-essay",
            author: { "@type": "Person", name: "Sven Beckert" },
          },
        ],
      })}</script></head><body>Article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Candidate essay",
            url: candidateUrl,
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0, "an explicitly different related article URL must not donate its byline");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not borrow a byline from a related JSON-LD article", async () => {
    const originalFetch = globalThis.fetch;
    try {
      const candidateUrl = "https://news.example/articles/candidate-essay";
      const html = `<html><head><script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          {
            "@type": "NewsArticle",
            headline: "Related essay",
            url: "https://news.example/articles/related-essay",
            author: { "@type": "Person", name: "Sven Beckert" },
          },
          {
            "@type": "NewsArticle",
            headline: "Candidate essay",
            url: candidateUrl,
            author: { "@type": "Person", name: "Other Writer" },
          },
        ],
      })}</script></head><body>Article</body></html>`;
      globalThis.fetch = async () => new Response(html, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {},
        [
          {
            title: "Candidate essay",
            url: candidateUrl,
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(result.accepted.length, 0, "a related article's author must not become the candidate byline");
      assert.equal(result.unevaluated.length, 0, "complete wrong-author evidence may reject the candidate");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("bounds attribution HTML buffering and treats late bylines hidden by truncation as unavailable", async () => {
    const originalFetch = globalThis.fetch;
    let capturedPageEvidence = null;
    try {
      const oversizedHtml = `<html><head><title>Long archive page</title></head><body>${"x".repeat(220 * 1024)}<meta name="author" content="Sven Beckert">Sven Beckert</body></html>`;
      globalThis.fetch = async () => new Response(oversizedHtml, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
      const result = await verifyCrossWebCandidatesWithJev(
        {
          AI: {
            async run(model, inputs) {
              capturedPageEvidence = inputs.state?.candidates?.c0?.page_evidence || null;
              return {
                model: "jev-1.14.0",
                answers: {
                  c0_authored_or_featured: { type: "noul", noul: 0.05 },
                },
                usage: { input_tokens: 1, output_tokens: 0 },
              };
            },
          },
        },
        [
          {
            title: "Capitalism archive item",
            url: "https://archive.example/sven/oversized-html",
            published_at: null,
            summary: null,
            source_name: null,
            cover_image_url: null,
          },
        ],
        { authorName: "Sven Beckert", primaryDomain: "aeon.example" },
        { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
      );

      assert.equal(capturedPageEvidence, null, "non-explicit evidence from a truncated page must not become a negative verdict");
      assert.equal(result.unevaluated.length, 1, "a byline hidden beyond the byte cap must preserve the row for a later pass");
      assert.equal(result.rejectedCount, 0, "truncated evidence must not erase a valid work");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe("Firecrawl continuation watermark semantics", () => {
  function buildTwentyArticleAuthorArchive() {
    const entries = [];
    for (let index = 1; index <= 20; index += 1) {
      entries.push(
        `[Capitalism essay ${index}](https://news.example/2025/01/${String(index).padStart(2, "0")}/capitalism-essay-${index})`,
        `Jan ${index}, 2025 — By Sven Beckert`,
        ""
      );
    }
    return ["# Sven Beckert", "", ...entries].join("\n");
  }

  it("does not report archive continuation when the initial search reaches 20 before archive mapping", async () => {
    const originalFetch = globalThis.fetch;
    const endpoints = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        endpoints.push(url);
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          return Response.json({
            success: true,
            data: {
              markdown: buildTwentyArticleAuthorArchive(),
              links: [],
              metadata: { sourceURL: "https://news.example/author/sven-beckert" },
            },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({ success: true, data: { web: [] } });
        }
        if (url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const initial = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "news.example",
          isPersonalSite: false,
          profileUrl: "https://news.example/author/sven-beckert",
          forceTrigger: true,
        },
        { FIRECRAWL_API_KEY: "fc-watermark-test" }
      );
      assert.equal(initial.endpointsUsed.includes("search"), true);
      assert.equal(initial.archiveContinuationAttempted, false, "archive mapping must stay available to the first bottom-scroll continuation when the initial run already reached 20");
      assert.equal(endpoints.includes("https://api.firecrawl.dev/v2/map"), false);

      endpoints.length = 0;
      const continuation = await enrichAuthorViaFirecrawl(
        {
          authorName: "Sven Beckert",
          domain: "news.example",
          isPersonalSite: false,
          profileUrl: "https://news.example/author/sven-beckert",
          forceTrigger: true,
          forceCrossWebSearch: true,
          existingArticlesCount: 20,
        },
        { FIRECRAWL_API_KEY: "fc-watermark-test" }
      );
      assert.equal(continuation.archiveContinuationAttempted, true, "explicit bottom-scroll continuation must run the archive-map/pagination stage even after 20");
      assert.equal(endpoints.includes("https://api.firecrawl.dev/v2/map"), true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

it("does not spend Firecrawl credits on Substack author backfills", async t => {
  const transport = t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 429 }));
  const env = { FIRECRAWL_API_KEY: "fixture" };
  const domain = "writer.substack.com";
  const outcome = await enrichAuthorViaFirecrawl({ domain, authorName: "Example Writer", forceTrigger: true }, env);
  assert.equal(outcome.usedFirecrawl, false);
  await firecrawlScrapeAuthor(env, "https://" + domain + "/archive");
  await firecrawlMap(env, "https://" + domain);
  await firecrawlCrawl(env, "https://" + domain + "/");
  await firecrawlBatchScrape(env, ["https://custom.example/api/v1/archive?cursor=a"]);
  assert.equal(transport.mock.callCount(), 0);
});

it("parallel discovery calls attribute only their own action and leave shared transport headers untouched", async () => {
  for (const direct of [true, false]) {
    const transport = resolveFirecrawlTransport(direct ? { FIRECRAWL_API_KEY: "synthetic" } : {
      CF_AIG_TOKEN: "synthetic", CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl", CF_ACCOUNT_ID: "test",
    });
    const initial = { ...transport.headers };
    const actions = ["search", "map", "scrape", "batch_scrape", "crawl"];
    const recorded = [];
    await Promise.all(actions.map((name, i) => firecrawlFetchJson(transport, "/" + name, {
      action: "authors:firecrawl_" + name, body: { query: "synthetic article " + i },
      fetchFn: async (_url, init) => {
        await Promise.resolve();
        const value = new Headers(init.headers).get("cf-aig-metadata");
        recorded[i] = value && JSON.parse(value);
        return Response.json({ success: true, data: [] });
      },
    })));
    assert.deepEqual(recorded, actions.map(name => direct ? null : {
      action: "authors:firecrawl_" + name, surface: "edge_worker", trigger: "system_author_enrichment",
    }));
    assert.deepEqual(transport.headers, initial);
  }
});
