import { servingFixture } from "./fixtures/serving-authority.mjs";
import { existingOwnerReceipt, useProductFixture } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, it } from "node:test";

import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests as setRawContainerFetchForTests } from "../index.ts";
import {
  CURATED_DISCOVER_SOURCES,
  DISCOVER_CADENCE_HOURS,
  VALID_DISCOVER_SECTIONS,
  allocateDiscoverSourceCandidateBudgets,
  applyPublisherDiversityCap,
  applySignalToProfile,
  buildExposureFatigueLookup,
  buildSectionItems,
  computeExposureFatiguePenalty,
  handleDiscoverFeed,
  handleDiscoverRelated,
  handleDiscoverSectionPage,
  canonicalizeUrl,
  classifyNonEssayDiscoverReason,
  extractImageUrl,
  fetchWithoutCleartextRedirects,
  hasQualifiedDiscoverCover,
  isDailyDiscoverRunDue,
  isLowResOrRejectedCoverUrl,
  isNonEssayDiscoverCandidate,
  isPlaceholderRssDescription,
  normalizeCoverImageUrl,
  parseApplePodcastsTopEpisodesJson,
  parseImageDimensionsFromBytes,
  parseRssOrAtomFeed,
  parseXWorkMindRankingsHtml,
  mergeBackendPersonalizedDiscoverFeed,
  mergeDiscoverSourceDirectories,
  rankRelatedArticles,
  recordServedImpressionsToProfile,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
  stableArticleId,
  upgradeFirstPartyHttpLink,
} from "../discover.ts";
import { buildCompleteDiscoverSourceAccessRegistry, buildDiscoverSourceAccessRegistry } from "../discover-source-registry.ts";
import {
  extractXPostOrArticleViaFxTwitter,
  handleWebExtract,
  isFirecrawlCloudEndpoint,
  parseXStatusUrl,
  resolveFirecrawlLocalScrapeUrl,
} from "../extract.ts";
import { callJevSystemOne, readJevBudgetLedger } from "../jev.ts";
import { handleDiscoverUserSignalQueue, resolveDiscoverSourceCategory } from "../discover-catalog-sync.ts";
import { buildDiscoverRecommendations, ordinaryRecommendationPublishers } from "../discover-exposure.ts";
import { publicArticleUrl } from "../public-reading.ts";
import { PUBLISHER_FEED_AUDIT } from "../publisher-feeds.ts";

// Keep synthetic owner admission separate from the selection response under test.
const setContainerFetchForTests = backend => setRawContainerFetchForTests(backend===null ? null :
  async request => existingOwnerReceipt(request,request.headers.get("Authorization")) ?? backend(request));

// Internal editorial algorithms remain testable; these fixtures are not a public HTTP guest view.
function editorialOnly(request, env, ctx) {
  const path = new URL(request.url).pathname;
  if (path === "/v1/discover/feed") return handleDiscoverFeed(request,env,ctx);
  if (path === "/v1/discover/related") return handleDiscoverRelated(request,env,ctx);
  assert.ok(path.startsWith("/v1/discover/sections/"));
  return handleDiscoverSectionPage(request,path.slice("/v1/discover/sections/".length),env,ctx);
}
function makeMemoryR2Bucket() {
  const store = new Map();
  const etags = new Map();
  let counter = 0;
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const raw = store.get(key);
      return {
        etag: etags.get(key),
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value, {onlyIf} = {}) {
      if (onlyIf?.etagMatches && etags.get(key) !== onlyIf.etagMatches) return null;
      if (onlyIf?.etagDoesNotMatch === "*" && store.has(key)) return null;
      const etag=String(++counter);
      etags.set(key,etag);
      store.set(key, typeof value === "string" ? value : String(value));
      return {etag};
    },
  };
}

const SAMPLE_RSS_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/">
  <channel>
    <title>Quanta Magazine</title>
    <item>
      <title><![CDATA[How Transformer Models Learn Hierarchical World Representations]]></title>
      <link>https://www.quantamagazine.org/transformer-world-models-2026/?utm_source=rss&amp;utm_medium=feed</link>
      <dc:creator>Anil Ananthaswamy</dc:creator>
      <pubDate>Tue, 08 Dec 2026 09:00:00 GMT</pubDate>
      <category>AI</category>
      <category>Science</category>
      <media:content url="https://www.quantamagazine.org/images/transformers-hero.jpg" medium="image" />
      <description><![CDATA[<p>New interpretability experiments reveal how large AI models build internal geometric maps of language &amp; reasoning.</p>]]></description>
    </item>
    <item>
      <title><![CDATA[How Transformer Models Learn Hierarchical World Representations]]></title>
      <link>https://www.quantamagazine.org/transformer-world-models-2026/?ref=dup</link>
      <pubDate>Tue, 08 Dec 2026 09:00:00 GMT</pubDate>
      <description>Duplicate entry that should be deduplicated by canonical URL.</description>
    </item>
    <item>
      <title>The Mathematics of Fluid Turbulence &amp; Chaos</title>
      <link>https://www.quantamagazine.org/fluid-turbulence-2026/</link>
      <dc:creator>Jordana Cepelewicz</dc:creator>
      <pubDate>Mon, 07 Dec 2026 12:00:00 GMT</pubDate>
      <category>Physics</category>
      <description><![CDATA[<p>Mathematicians close in on singularities in fluid dynamics equations.</p><img src="https://www.quantamagazine.org/images/fluid.png" />]]></description>
    </item>
  </channel>
</rss>`;

const SAMPLE_ATOM_XML = `<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Simon Willison's Weblog</title>
  <entry>
    <title>Running Local AI Models on Apple Silicon</title>
    <link rel="alternate" href="https://simonwillison.net/2026/Dec/8/local-ai-models/?utm_campaign=atom"/>
    <author><name>Simon Willison</name></author>
    <published>2026-12-08T10:30:00Z</published>
    <category term="ai"/>
    <category term="engineering"/>
    <summary>Benchmarks and practical tips for running quantized AI models fast on Apple Silicon laptops.</summary>
  </entry>
  <entry>
    <title>SQLite WAL Mode Tips for Mobile Apps</title>
    <link rel="alternate" href="https://simonwillison.net/2026/Dec/6/sqlite-wal-tips/"/>
    <author><name>Simon Willison</name></author>
    <published>2026-12-06T08:00:00Z</published>
    <category term="engineering"/>
    <summary>Quick five-minute checklist for avoiding SQLITE_BUSY in concurrent mobile apps.</summary>
  </entry>
</feed>`;

function buildSyntheticSnapshot() {
  const now = Date.now();
  const mk = (overrides) => ({
    id: `id-${overrides.slug}`,
    jev_assessed: true, jev_assessed_at: new Date(now).toISOString(), jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
    canonical_url: `https://${overrides.domain}/articles/${overrides.slug}`,
    title: overrides.title,
    summary: overrides.summary || `Detailed essay about ${overrides.title}.`,
    author_name: overrides.author || "Staff Writer",
    author_slug: "staff-writer",
    source_slug: overrides.sourceSlug || overrides.domain.split(".")[0],
    source_name: overrides.sourceName || overrides.domain,
    source_domain: overrides.domain,
    cover_image_url: `https://${overrides.domain}/img/${overrides.slug}.jpg`,
    detected_language: "en",
    topics: overrides.topics || ["tech"],
    reading_time_minutes: overrides.minutes ?? 8,
    word_count: (overrides.minutes ?? 8) * 225,
    published_at: new Date(now - (overrides.hoursAgo ?? 6) * 3_600_000).toISOString(),
    quality_weight: overrides.quality ?? 0.94,
  });

  const items = [
    mk({ slug: "ai-models-1", domain: "quantamagazine.org", title: "How AI Models Reason Under Uncertainty", topics: ["ai", "science"], minutes: 14, hoursAgo: 2, quality: 0.99 }),
    mk({ slug: "ai-models-2", domain: "quantamagazine.org", title: "Scaling Laws for AI Reasoning Models", topics: ["ai", "science"], minutes: 12, hoursAgo: 5, quality: 0.98 }),
    mk({ slug: "ai-models-3", domain: "quantamagazine.org", title: "Third Quanta Story Should Hit Diversity Cap", topics: ["ai", "science"], minutes: 15, hoursAgo: 4, quality: 0.99 }),
    mk({ slug: "short-ai-1", domain: "simonwillison.net", title: "Fast Prompt Caching for AI Models", topics: ["ai", "engineering"], minutes: 4, hoursAgo: 1, quality: 0.95 }),
    mk({ slug: "short-econ-1", domain: "marginalrevolution.com", title: "Productivity Growth in 2026", topics: ["economics", "society"], minutes: 3, hoursAgo: 3, quality: 0.9 }),
    mk({ slug: "short-eng-1", domain: "jvns.ca", title: "How DNS Caching Actually Works", topics: ["engineering", "tech"], minutes: 5, hoursAgo: 8, quality: 0.93 }),
    mk({ slug: "short-psych-1", domain: "fs.blog", title: "Mental Models for Clear Thinking", topics: ["psychology", "philosophy"], minutes: 5, hoursAgo: 12, quality: 0.91 }),
    mk({ slug: "deep-phil-1", domain: "aeon.co", title: "Consciousness and the Architecture of Memory", topics: ["philosophy", "culture"], minutes: 16, hoursAgo: 10, quality: 0.98 }),
    mk({ slug: "deep-econ-1", domain: "worksinprogress.co", title: "How Urban Transit Shaped Modern Cities", topics: ["economics", "history"], minutes: 18, hoursAgo: 24, quality: 0.97 }),
    mk({ slug: "deep-long-1", domain: "theguardian.com", title: "Inside the Global Subsea Fiber Network", topics: ["culture", "tech"], minutes: 20, hoursAgo: 18, quality: 0.96 }),
    mk({ slug: "deep-bio-1", domain: "asimov.press", title: "Engineering Synthetic Biology at Scale", topics: ["science", "engineering"], minutes: 15, hoursAgo: 30, quality: 0.95 }),
    mk({ slug: "short-tech-1", domain: "interconnected.org", title: "Ambient Interfaces and Calm Computing", topics: ["tech", "culture"], minutes: 4, hoursAgo: 6, quality: 0.89 }),
  ];

  return {
    version: 1,
    generated_at: new Date(now).toISOString(),
    source_count: 10,
    synced_sources: 10,
    failed_sources: [],
    item_count: items.length,
    items,
  };
}

describe("Cloudflare Edge Discover Recommendation API", () => {
  it("allocates configured raw candidate budgets fairly within the 420-700 daily ceiling", () => {
    const sources = Array.from({ length: 40 }, (_, index) => ({
      slug: `source-${index}`,
      name: `Source ${index}`,
      domain: `source-${index}.example.com`,
      feedUrl: `https://source-${index}.example.com/feed`,
      topics: ["tech"],
      kind: "publisher",
      qualityWeight: 0.8,
      typicalReadMinutes: 8,
      dailyCandidateBudget: index < 10 ? 35 : 20,
    }));
    const allocations = allocateDiscoverSourceCandidateBudgets(sources);
    const total = Array.from(allocations.values()).reduce((sum, value) => sum + value, 0);
    assert.equal(total, 700);
    assert.ok(Math.min(...allocations.values()) >= 1);
    assert.ok(allocations.get("source-0") >= allocations.get("source-20"));

    const withXWorkMind = [
      ...sources,
      {
        ...sources[0],
        slug: "xworkmind-overseas",
        adapter: "xworkmind_ranking",
        dailyCandidateBudget: 100,
      },
    ];
    const xAllocations = allocateDiscoverSourceCandidateBudgets(withXWorkMind);
    assert.equal(xAllocations.get("xworkmind-overseas"), 100);
    assert.equal(Array.from(xAllocations.values()).reduce((sum, value) => sum + value, 0), 700);

    const smallSources = sources.slice(0, 10);
    const smallTotal = Array.from(allocateDiscoverSourceCandidateBudgets(smallSources).values()).reduce(
      (sum, value) => sum + value,
      0
    );
    assert.equal(smallTotal, 350);
  });

  beforeEach(() => {
    resetDiscoverCacheForTests();
  });

  it("curates at least 120 verified free-first sources with unique slugs and valid URLs", () => {
    assert.ok(CURATED_DISCOVER_SOURCES.length >= 120, `Expected >= 120 sources, got ${CURATED_DISCOVER_SOURCES.length}`);
    const slugs = new Set();
    for (const src of CURATED_DISCOVER_SOURCES) {
      assert.equal(slugs.has(src.slug), false, `Duplicate source slug: ${src.slug}`);
      slugs.add(src.slug);
      assert.ok(src.feedUrl.startsWith("http://") || src.feedUrl.startsWith("https://"));
      assert.ok(src.topics.length >= 1);
    }
  });


  it("includes the regression sources from issue #12 in the Worker source directory", () => {
    const slugs = new Set(CURATED_DISCOVER_SOURCES.map((source) => source.slug));
    for (const slug of [
      "wait-but-why",
      "slate-star-codex",
      "astral-codex-ten",
      "after-babel",
      "wired",
      "lesswrong",
      "rootsofprogress",
      "the-substack-post",
    ]) {
      assert.ok(slugs.has(slug), `Missing Issue 12 regression source ${slug}`);
    }

    const bySlug = new Map(CURATED_DISCOVER_SOURCES.map((source) => [source.slug, source]));
    assert.equal(bySlug.get("rootsofprogress")?.kind, "publisher");
    assert.equal(bySlug.get("rootsofprogress")?.defaultAuthor, undefined);
    assert.equal(bySlug.get("lesswrong")?.kind, "publisher");
    assert.equal(bySlug.get("after-babel")?.kind, "newsletter");
  });

  it("displays ordinary source candidates without fabricating validation evidence", () => {
    const registry = buildCompleteDiscoverSourceAccessRegistry(CURATED_DISCOVER_SOURCES);
    const bySlug = new Map(registry.map((entry) => [entry.slug, entry]));
    for (const source of CURATED_DISCOVER_SOURCES) {
      const entry = bySlug.get(source.slug);
      assert.ok(entry, `Missing access audit for active source ${source.slug}`);
      assert.equal(entry.entrance_url, source.feedUrl);
      assert.equal(entry.observed_request_cost_usd, 0);
      assert.ok(entry.public_fields.includes("canonical_url"));
      assert.ok(entry.reuse_condition.includes("no paywall bypass"));
    }

    for (const slug of ["nytimes-homepage", "new-yorker-everything"]) {
      assert.equal(bySlug.get(slug)?.status, "active_validated_free_public");
      assert.equal(bySlug.get(slug)?.last_verified_at, "2026-12-10");
    }
    for (const slug of ["ft-technology", "wsj-technology", "washington-post-business"]) {
      assert.equal(bySlug.get(slug)?.status, "active_legacy_unrevalidated");
    }
    const [syntheticAudit] = buildDiscoverSourceAccessRegistry([
      {
        slug: "synthetic-unvalidated-publisher",
        name: "Synthetic Unvalidated Publisher",
        domain: "unvalidated.example.org",
        feedUrl: "https://unvalidated.example.org/rss.xml",
        topics: ["news"],
        kind: "publisher",
        isActive: true,
        adapter: "rss",
        sourceCategory: "traditional_media",
        qualityWeight: 0.88,
        typicalReadMinutes: 5,
        validationProvenance: PUBLISHER_FEED_AUDIT,
      },
    ]);
    assert.equal(syntheticAudit?.status, "active_legacy_unrevalidated");
    for (const slug of [
      "bbc-news-top",
      "medium-topic-technology",
      "mediagazer",
      "sunday-long-read",
      "hacker-news-algolia-evergreen",
    ]) {
      assert.equal(bySlug.get(slug)?.status, "active_validated_free_public", `${slug} should carry live free-entry validation state`);
    }

    for (const slug of [
      "mediumapi",
      "letterstats",
      "longreads-weekly-top-5",
      "xworkmind-paid-api",
      "firecrawl-cloud-discovery",
      "paid-search-apify-exa-alexandria",
    ]) {
      assert.equal(bySlug.get(slug)?.status, "excluded_paid_or_membership", `${slug} must remain excluded`);
    }
    assert.equal(bySlug.get("the-browser")?.status, "active_validated_free_public");
    assert.ok(
      registry.filter((entry) => entry.status === "active_validated_free_public").length >= 120,
      "validated free public source matrix must cover at least 120 active entrances"
    );
    assert.equal(bySlug.get("the-electric-typewriter")?.status, "candidate_unverified");
    assert.equal(bySlug.get("scour-public-curation")?.status, "candidate_unverified");
    assert.equal(bySlug.get("dan-luu")?.status, "candidate_unverified");
    assert.equal(bySlug.get("3-am-magazine")?.status, "candidate_unverified");
  });


  it("blocks HTTPS feed redirects that downgrade through plaintext HTTP", async () => {
    const originalFetch = globalThis.fetch;
    const calls = [];
    globalThis.fetch = async (target) => {
      const value = String(target);
      calls.push(value);
      if (value === "https://publisher.example/feed.xml") {
        return new Response("", { status: 302, headers: { location: "http://feeds.example/feed.xml" } });
      }
      throw new Error("plaintext fetch should never execute");
    };
    try {
      await assert.rejects(fetchWithoutCleartextRedirects("https://publisher.example/feed.xml"), /cleartext_redirect_blocked/);
      assert.deepEqual(calls, ["https://publisher.example/feed.xml"]);

      calls.length = 0;
      globalThis.fetch = async (target) => {
        const value = String(target);
        calls.push(value);
        if (value === "https://publisher.example/feed.xml") {
          return new Response("", { status: 302, headers: { location: "https://feeds.example/feed.xml" } });
        }
        return new Response("<rss />", { status: 200 });
      };
      const response = await fetchWithoutCleartextRedirects("https://publisher.example/feed.xml");
      assert.equal(response.status, 200);
      assert.deepEqual(calls, ["https://publisher.example/feed.xml", "https://feeds.example/feed.xml"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("uses TLS for every active source entrance", () => {
    const insecure = CURATED_DISCOVER_SOURCES.filter(
      (source) => source.isActive !== false && !source.feedUrl.startsWith("https://")
    ).map((source) => `${source.slug}:${source.feedUrl}`);
    assert.deepEqual(insecure, []);
  });

  it("counts content but does not treat a long feed synopsis as the linked article", () => {
    const source = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "simon-willison");
    const body = Array(232).fill("astronomy").join(" ");
    const feed = JSON.stringify({version: "https://jsonfeed.org/version/1.1", title: "Articles", items: [
      {id: "a", url: "https://simonwillison.net/first-essay", title: "First essay", summary: body},
      {id: "b", url: "https://simonwillison.net/second-essay", title: "Second essay", content_text: body},
    ]});
    const articles = parseRssOrAtomFeed(feed, source, "2026-12-08T12:00:00Z");
    assert.deepEqual(articles.map(article => [article.word_count, article.reading_time_minutes]), [[0, 0], [232, 2]]);
  });

  it("parseRssOrAtomFeed parses RSS 2.0 & Atom 1.0, strips tracking params, extracts cover images, and deduplicates", () => {
    const quantaSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "quanta-magazine");
    const simonSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "simon-willison");
    assert.ok(quantaSource && simonSource);

    const rssItems = parseRssOrAtomFeed(SAMPLE_RSS_XML, quantaSource, "2026-12-08T12:00:00Z");
    assert.equal(rssItems.length, 2, "Duplicate canonical URL should be deduplicated");
    assert.equal(rssItems[0].canonical_url, "https://www.quantamagazine.org/transformer-world-models-2026");
    assert.equal(rssItems[0].author_name, "Anil Ananthaswamy");
    assert.equal(rssItems[0].cover_image_url, "https://www.quantamagazine.org/images/transformers-hero.jpg");
    assert.ok(rssItems[0].summary.includes("language & reasoning"));
    assert.equal(rssItems[1].cover_image_url, "https://www.quantamagazine.org/images/fluid.png");

    const atomItems = parseRssOrAtomFeed(SAMPLE_ATOM_XML, simonSource, "2026-12-08T12:00:00Z");
    assert.equal(atomItems.length, 2);
    assert.equal(atomItems[0].canonical_url, "https://simonwillison.net/2026/Dec/8/local-ai-models");
    assert.equal(atomItems[0].author_name, "Simon Willison");
    assert.ok(atomItems[0].topics.includes("ai"));
    assert.equal(canonicalizeUrl("https://example.com/a/?utm_source=x&fbclid=1#top"), "https://example.com/a");
    assert.equal(
      canonicalizeUrl("HTTPS://Example.COM:443/a/../post/hello/?z=2&id=42&utm_source=x#top"),
      "https://example.com/post/hello?id=42&z=2"
    );
    assert.equal(
      canonicalizeUrl("https://example.com/post/hello?z=2&empty=&id=42"),
      "https://example.com/post/hello?id=42&z=2"
    );
  });

  it("applyPublisherDiversityCap enforces max 2 items per source_domain", () => {
    const items = [
      { id: "1", source_domain: "quantamagazine.org" },
      { id: "2", source_domain: "quantamagazine.org" },
      { id: "3", source_domain: "quantamagazine.org" },
      { id: "4", source_domain: "aeon.co" },
      { id: "5", source_domain: "simonwillison.net" },
    ];
    const capped = applyPublisherDiversityCap(items, 5, 2);
    assert.deepEqual(
      capped.map((i) => i.id),
      ["1", "2", "4", "5"]
    );
  });

  it("merges PostgreSQL source-directory rows over the embedded fallback catalog", () => {
    const fallback = [{
      slug: "fallback-newsletter",
      name: "Fallback Newsletter",
      domain: "newsletter.example.com",
      feedUrl: "https://newsletter.example.com/feed",
      topics: ["fallback"],
      kind: "publisher",
      qualityWeight: 0.97,
      typicalReadMinutes: 25,
      adapter: "rss",
      sourceCategory: "independent_blog",
    }];
    const merged = mergeDiscoverSourceDirectories(fallback, [
      {
        slug: "postgres-newsletter",
        name: "PostgreSQL Newsletter",
        domain: "newsletter.example.com",
        feed_url: "https://newsletter.example.com/feed",
        adapter: "rss",
        source_category: "substack",
        topics: ["technology"],
        default_author: "Example Writer",
        kind: "newsletter",
        daily_candidate_budget: 12,
        is_active: true,
        is_withdrawn: false,
      },
      {
        slug: "backend-only-author",
        name: "Backend Only Author",
        domain: "author.example.com",
        feed_url: "https://author.example.com/feed",
        adapter: "rss",
        source_category: "independent_blog",
        topics: ["essays"],
        default_author: "Backend Author",
        kind: "author",
        is_active: false,
        is_withdrawn: true,
      },
    ]);

    assert.equal(merged.length, 2);
    const overlapping = merged.find((source) => source.feedUrl === "https://newsletter.example.com/feed");
    assert.equal(overlapping.slug, "fallback-newsletter", "feed identity must remain stable for conditional source state");
    assert.equal(overlapping.name, "PostgreSQL Newsletter");
    assert.equal(overlapping.defaultAuthor, "Example Writer");
    assert.equal(overlapping.kind, "newsletter");
    assert.equal(overlapping.sourceCategory, "substack");
    assert.deepEqual(overlapping.topics, ["technology"]);
    assert.equal(overlapping.qualityWeight, 0.97, "fallback supplies metadata PostgreSQL does not model yet");
    const backendOnly = merged.find((source) => source.feedUrl === "https://author.example.com/feed");
    assert.equal(backendOnly.slug, "backend-only-author");
    assert.equal(backendOnly.isActive, false);
  });

  it("does not let an Edge-created PostgreSQL row reactivate an embedded invalidated source", () => {
    const fallback = [{
      slug: "blocked-personal-feed",
      name: "Blocked Personal Feed",
      domain: "blocked.example.com",
      feedUrl: "https://blocked.example.com/feed",
      topics: ["essays"],
      kind: "author",
      qualityWeight: 0.9,
      typicalReadMinutes: 12,
      adapter: "rss",
      sourceCategory: "independent_blog",
      isActive: false,
    }];
    const merged = mergeDiscoverSourceDirectories(fallback, [{
      slug: "blocked-personal-feed-db",
      name: "Blocked Personal Feed",
      domain: "blocked.example.com",
      feed_url: "https://blocked.example.com/feed",
      adapter: "rss",
      source_category: "independent_blog",
      topics: ["essays"],
      kind: "author",
      is_active: true,
      is_withdrawn: false,
    }]);

    assert.equal(merged.length, 1);
    assert.equal(merged[0].isActive, false);
  });

  it("refreshDiscoverCatalog hydrates from mocked RSS/Atom feeds and persists snapshot into R2", async () => {
    const bucket = makeMemoryR2Bucket();
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("quantamagazine")) {
        return new Response(SAMPLE_RSS_XML, { status: 200, headers: { "Content-Type": "application/xml" } });
      }
      if (target.includes("simonwillison")) {
        return new Response(SAMPLE_ATOM_XML, { status: 200, headers: { "Content-Type": "application/atom+xml" } });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const subset = CURATED_DISCOVER_SOURCES.filter(
        (s) => s.slug === "quanta-magazine" || s.slug === "simon-willison"
      );
      const snapshot = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, subset);
      assert.equal(snapshot.synced_sources, 2);
      assert.equal(snapshot.item_count, 4);
      assert.ok(bucket.store.has("discover/catalog_v1.json"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  for (const size of [3, 2499, 2500, 2501, 2503]) it(
    "retains " + size + " lawful works during a validated conditional refresh", async () => {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    const source = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "quanta-magazine");
    const originalFetch = globalThis.fetch;
    const feed = request => (typeof request === "string" ? request : request.url ?? request.href);
    const options = { enrichCovers: false };
    globalThis.fetch = async (input) => {
      if (feed(input) === source.feedUrl) {
        return new Response(SAMPLE_RSS_XML, { status: 200, headers: { "Content-Type": "application/xml", "ETag": '"initial"' } });
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      const seed = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, [source], options);
      assert.ok(seed.items.length > 0, "seed an existing source identity");
      const older = "2019-01-01T12:00:00.000Z";
      const newest = "2026-01-01T12:00:00.000Z";
      const retained = Array.from({ length: size }, (_, i) => ({
        ...seed.items[0], id: `retained-${i}`,
        canonical_url: `https://www.quantamagazine.org/archive-story-${i}/`,
        published_at: i === size - 1 ? newest : older,
        discovered_at: older,
      }));
      const withdrawn = { ...retained[0], id: "inactive-previous", source_slug: "withdrawn-fixture",
        canonical_url: "https://www.quantamagazine.org/withdrawn-fixture/" };
      await bucket.put("discover/catalog_v1.json", JSON.stringify({ ...seed, items: [...retained, withdrawn] }));
      resetDiscoverCacheForTests();
      const observedValidators = [];
      globalThis.fetch = async (input, init) => {
        if (feed(input) !== source.feedUrl) return new Response("Not Found", { status: 404 });
        const validator = new Headers(init?.headers ?? input?.headers).get("If-None-Match");
        observedValidators.push(validator);
        // A server must not return Not Modified without the expected validator.
        return validator === '"initial"'
          ? new Response(null, { status: 304 }) : new Response(SAMPLE_RSS_XML, { status: 200 });
      };
      const result = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, [source], options);
      assert.deepEqual(observedValidators, ['"initial"']);
      const expected = [retained.at(-1), ...retained.slice(0, -1)].map(x => x.id);
      assert.deepEqual(result.items.map(x => x.id), expected, "newest first, stable ties, lawful old tail preserved, unusable lineage removed");
      const saved = await (await bucket.get("discover/catalog_v1.json")).json();
      assert.deepEqual(saved.items.map(x => x.id), expected);
    } finally {
      globalThis.fetch = originalFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("does not poll Edge sources whose PostgreSQL lifecycle state is paused or withdrawn", async () => {
    const bucket = makeMemoryR2Bucket();
    const originalFetch = globalThis.fetch;
    let quantaFeedFetches = 0;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === "https://django.example.internal/v1/discover/catalog/source-states") {
        return Response.json({ ok: true, sources: [{
          feed_url: CURATED_DISCOVER_SOURCES.find((source) => source.slug === "quanta-magazine").feedUrl,
          is_active: false,
          is_withdrawn: false,
        }] });
      }
      if (target.includes("quantamagazine")) {
        quantaFeedFetches += 1;
        return new Response(SAMPLE_RSS_XML, { status: 200, headers: { "Content-Type": "application/xml" } });
      }
      if (target.includes("simonwillison")) {
        return new Response(SAMPLE_ATOM_XML, { status: 200, headers: { "Content-Type": "application/atom+xml" } });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const subset = CURATED_DISCOVER_SOURCES.filter(
        (source) => source.slug === "quanta-magazine" || source.slug === "simon-willison"
      );
      const snapshot = await refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" },
        undefined,
        subset
      );
      assert.equal(quantaFeedFetches, 0);
      assert.equal(snapshot.synced_sources, 1);
      assert.equal(snapshot.item_count, 2);
      assert.deepEqual(snapshot.skipped_inactive_sources, ["quanta-magazine"]);
    } finally {
      globalThis.fetch = originalFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("fails the daily refresh before publication when the PostgreSQL outbox cannot be written", async () => {
    const bucket = makeMemoryR2Bucket();
    const originalPut = bucket.put;
    bucket.put = async (key, value, options) => {
      if (key.startsWith("discover/pg_sync_outbox/")) throw new Error("temporary R2 write failure");
      return originalPut(key, value, options);
    };
    const queue = { messages: [], async send(body) { this.messages.push({ body }); } };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response(SAMPLE_RSS_XML, { status: 200, headers: { "Content-Type": "application/xml" } });
    try {
      const source = CURATED_DISCOVER_SOURCES.find((entry) => entry.slug === "quanta-magazine");
      await assert.rejects(
        refreshDiscoverCatalog(
          { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
          undefined,
          [source],
          { dailyRunDate: "2026-12-10", enrichCovers: false }
        ),
        /discover_catalog_pg_sync_outbox_write_failed/
      );
      assert.equal(bucket.store.has("discover/catalog_v1.json"), false, "failed durable replication setup must not publish a rotatable snapshot");
      assert.equal(bucket.store.has("discover/daily-run/v1/2026-12-10.json"), false, "failed durable replication setup must not mark the daily run complete");
      assert.equal(
        queue.messages.filter((message) => message.body?.kind === "discover_catalog_pg_sync").length,
        0,
        "failed durable replication setup must not enqueue PostgreSQL catalog sync"
      );
    } finally {
      globalThis.fetch = originalFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("daily refresh carries forward recovered origin metadata for recurring sparse feed entries", async () => {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    const canonicalUrl = "https://www.quantamagazine.org/recovered-origin-story-20261209";
    const priorItem = {
      id: "prior-1",
      canonical_url: canonicalUrl,
      title: "Recovered Origin Title",
      summary: "Recovered publisher description from the origin page.",
      author_name: "Jane Reporter",
      author_slug: "jane-reporter",
      source_slug: "quanta-magazine",
      source_name: "Quanta Magazine",
      source_domain: "quantamagazine.org",
      cover_image_url: "https://www.quantamagazine.org/images/recovered.jpg",
      cover_image_width: 1200,
      cover_image_height: 675,
      cover_image_aspect_ratio: 1.778,
      cover_image_probed: true,
      metadata_enrichment_state: "succeeded",
      metadata_enriched_at: "2026-12-09T05:00:00.000Z",
      metadata_next_retry_at: "2027-01-08T05:00:00.000Z",
      detected_language: "en",
      topics: ["science"],
      reading_time_minutes: 9,
      word_count: 2025,
      published_at: "2026-12-08T10:00:00.000Z",
      curation_at: "2026-12-09T04:00:00.000Z",
      discovered_at: "2026-12-09T04:00:00.000Z",
      quality_weight: 0.93,
      content_kind: "article",
      rights_state: "metadata_only",
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ version: 1, generated_at: "2026-12-09T04:00:00.000Z", items: [priorItem] }));
    const source = {
      ...CURATED_DISCOVER_SOURCES.find((s) => s.slug === "quanta-magazine"),
      feedUrl: "https://www.quantamagazine.org/test-feed.xml",
    };
    const sparseFeed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Quanta</title>
      <item><title>Feed title without origin metadata</title><link>${canonicalUrl}</link><description></description></item>
      </channel></rss>`;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response(sparseFeed, { status: 200, headers: { "content-type": "application/rss+xml" } });
    try {
      const snapshot = await refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket },
        undefined,
        [source],
        { dailyRunDate: "2026-12-10", enrichCovers: false }
      );
      assert.equal(snapshot.item_count, 1);
      const item = snapshot.items[0];
      assert.equal(item.summary, priorItem.summary);
      assert.equal(item.author_name, priorItem.author_name);
      assert.equal(item.published_at, priorItem.published_at);
      assert.equal(item.curation_at, priorItem.curation_at);
      assert.equal(item.metadata_enrichment_state, "succeeded");
      assert.equal(item.cover_image_url, priorItem.cover_image_url);
    } finally {
      globalThis.fetch = originalFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("hydrates matching canonical authors without writing copies and still repairs stale keys", async () => {
    const { authorRegistryByCompositeKey, authorRegistryByIdKey, lookupAuthorRegistryBatch } =
      await import("../author-registry.ts");
    const bucket = makeMemoryR2Bucket();
    const domain = "example.org";
    const authorName = "Test Writer";
    const key = authorRegistryByCompositeKey(domain, authorName);
    const record = {
      schema_version: 2, author_id: "11111111-1111-4111-8111-111111111111",
      display_name: authorName, domain, updated_at: "2026-12-12T00:00:00Z",
      avatar_source_url: "https://example.org/avatar.jpg", articles: [],
    };
    const canonical = authorRegistryByIdKey(record.author_id);
    bucket.store.set(key, JSON.stringify(record));
    bucket.store.set(canonical, JSON.stringify(record));
    const writes = [];
    const put = bucket.put;
    bucket.put = async (k, body) => { writes.push(k); await put(k, body); };
    const resolve = async () => {
      const pair = {domain, authorName};
      const hits = await lookupAuthorRegistryBatch({CONTENT_BUCKET: bucket}, [pair, pair]);
      assert.equal(hits.size, 1);
      return [...hits.values()][0].record;
    };
    assert.equal((await resolve()).avatar_source_url, record.avatar_source_url);
    assert.deepEqual(writes, []);
    // A timestamp tie does not imply identical metadata; the live ID still wins.
    const changed = {...record, avatar_source_url: "https://example.org/new.jpg"};
    bucket.store.set(canonical, JSON.stringify(changed));
    assert.equal((await resolve()).avatar_source_url, changed.avatar_source_url);
    assert.deepEqual(writes, [key]);
    assert.deepEqual(JSON.parse(bucket.store.get(key)), changed);
    await resolve();
    assert.deepEqual(writes, [key]);
    const winner = {...changed, author_id: "22222222-2222-4222-8222-222222222222"};
    bucket.store.set(canonical, JSON.stringify({alias_of: winner.author_id}));
    bucket.store.set(authorRegistryByIdKey(winner.author_id), JSON.stringify(winner));
    assert.equal((await resolve()).author_id, winner.author_id);
    assert.deepEqual(writes, [key, key]);
  });

  it("keeps at most twelve author reads in flight without waiting for a whole wave", async () => {
    const { lookupAuthorRegistryBatch } = await import("../author-registry.ts");
    const pairs = Array.from({length: 25}, (_, i) => ({domain: "example.org", authorName: "Writer " + i}));
    const first = Promise.withResolvers();
    let active = 0, peak = 0, started = 0;
    const bucket = {async get() {
      peak = Math.max(peak, ++active);
      if (++started === 1) await first.promise;
      else await Promise.resolve();
      active--;
      return null;
    }};
    const pending = lookupAuthorRegistryBatch({CONTENT_BUCKET: bucket}, pairs);
    await new Promise(resolve => setImmediate(resolve));
    const beforeRelease = started;
    first.resolve();
    assert.equal((await pending).size, pairs.length);
    assert.equal(beforeRelease, pairs.length);
    assert.equal(peak, 12);
  });

  it("authenticated GET /v1/discover/feed merges Django PostgreSQL recall without losing Edge sections", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildVariedSnapshot()));
    const backendCanonical = "https://example.com/evergreen-ai-classic";
    const backendStableId = stableArticleId(backendCanonical);
    const backendCard = {
      id: "11111111-1111-4111-8111-111111111111",
      article_id: "11111111-1111-4111-8111-111111111111",
      catalog_item_id: "11111111-1111-4111-8111-111111111111",
      canonical_url: backendCanonical,
      title: "Evergreen AI Classic",
      summary: "A historical high-quality article recalled through BM25.",
      authors: [{ name: "Historical Author", slug: "historical-author" }],
      source_name: "Example Archive",
      source_domain: "example.com",
      detected_language: "en",
      topics: ["ai"],
      reading_time_minutes: 24,
      published_at: "2021-04-12T00:00:00Z",
      score: 0.91,
      reason: { reason_type: "lexical_interest_match", label: "Matches AI", is_external_signal: false },
      is_saved: false,
    };
    const djangoFeedPayload = {
      personalization_state: "personalized",
      generated_at: "2026-12-10T00:00:00Z",
      dismissed_article_urls: ["https://quantamagazine.org/articles/ai-models-1"],
      sections: [
        {
          section_key: "for_you",
          title: "For You",
          subtitle: "PostgreSQL BM25 recall",
          layout: "carousel_standard",
          has_more: false,
          cards: [backendCard],
        },
        {
          section_key: "because_you_read",
          title: "Because You Read",
          subtitle: "Historical recall",
          layout: "carousel_standard",
          has_more: false,
          cards: [
            {
              ...backendCard,
              canonical_url: "https://example.com/related-evergreen-systems",
              title: "Related Evergreen Systems",
            },
          ],
        },
      ],
    };
    const djangoSectionPayload = {
      section_key: "for_you",
      title: "For You",
      subtitle: "PostgreSQL BM25 recall",
      total_count: 1,
      next_cursor: null,
      cards: [backendCard],
    };
    const seen = [];
    const readerToken = "clerk-test-token";
    const ownerReceipt = request => existingOwnerReceipt(request, "Bearer " + readerToken);
    try {
      setClerkJwtVerifierForTests(async token => ({ok:token===readerToken,sub:"fixture-discover-reader"}));
      setContainerFetchForTests(async (request) => {
        const admitted = ownerReceipt(request);
        if (admitted) return admitted;
        const path = new URL(request.url).pathname;
        seen.push({
          path,
          authorization: request.headers.get("Authorization"),
          projection: request.headers.get("X-ReaderPod-Discover-Projection"),
          secret: request.headers.get("X-Worker-Secret"),
          forwardedUser: request.headers.get("X-ReaderPod-Api-User-Id"),
        });
        return path.includes("/sections/") ? privateSelectionFixture(djangoSectionPayload)
          : Response.json(djangoFeedPayload, { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } });
      });
      const resp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed", {
          headers: {
            Authorization: "Bearer clerk-test-token",
            "X-ReaderPod-Discover-Projection": "spoofed",
            "X-ReaderPod-Api-User-Id": "spoofed",
          },
        }),
        { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "test-worker" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(resp.headers.get("Vary"), "Authorization");
      const merged = await resp.json();
      assert.equal(merged.personalization_state, "personalized");
      assert.equal(merged.ranking_engine, "postgres_bm25_sql_hybrid");
      assert.deepEqual(
        merged.sections.map((section) => section.section_key),
        ["top_picks", "for_you", "because_you_read", "deep_reads", "five_min_reads", "rising", "topics"]
      );
      const forYou = merged.sections.find((section) => section.section_key === "for_you");
      assert.equal(forYou.cards[0].canonical_url, backendCanonical);
      assert.equal(forYou.cards[0].catalog_item_id, backendStableId);
      assert.equal(forYou.cards[0].article_id, backendStableId);
      assert.ok(merged.sections.some((section) => section.section_key === "deep_reads"));
      assert.equal(
        merged.sections.some((section) =>
          (section.cards || []).some((card) => card.canonical_url === "https://quantamagazine.org/articles/ai-models-1")
        ),
        false,
        "PostgreSQL article dismissals must filter cards retained from Edge browsing sections"
      );
      assert.equal(seen[0]?.path, "/v1/discover/feed");
      assert.equal(seen[0]?.authorization, "Bearer clerk-test-token");
      assert.equal(seen[0]?.projection, "personalized");
      assert.equal(seen[0]?.secret, null);
      assert.equal(seen[0]?.forwardedUser, null);

      const sectionResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/sections/for_you?topics=ai", {
          headers: {
            Authorization: "Bearer clerk-test-token",
            "X-ReaderPod-Discover-Projection": "spoofed",
            "X-ReaderPod-Api-User-Id": "spoofed",
          },
        }),
        { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "test-worker" },
        { waitUntil() {} }
      );
      assert.equal(sectionResp.status, 200);
      const sectionPayload = await sectionResp.json();
      assert.equal(sectionPayload.cards[0].catalog_item_id, backendStableId);
      assert.equal(seen[1]?.path, "/v1/discover/sections/for_you");
      assert.equal(seen[1]?.projection, null);

      setContainerFetchForTests(async request => ownerReceipt(request) ?? Response.json({ error: "cold" }, { status: 503 }));
      const fallbackResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(fallbackResp.status, 503);
      assert.equal(fallbackResp.headers.get("Cache-Control"), "private, no-store");
      assert.deepEqual(await fallbackResp.json(), { code: "discover_selection_unavailable" });
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });


  it("authenticated GET /v1/discover/related uses Django PostgreSQL recall with stable client identity", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
    const backendCanonical = "https://example.com/historical-related-systems";
    const backendStableId = stableArticleId(backendCanonical);
    const backendPayload = {
      anchor_article_id: "11111111-1111-4111-8111-111111111111",
      ranking_engine: "postgres_bm25_sql_hybrid",
      cards: [
        {
          id: "22222222-2222-4222-8222-222222222222",
          article_id: "22222222-2222-4222-8222-222222222222",
          catalog_item_id: "22222222-2222-4222-8222-222222222222",
          canonical_url: backendCanonical,
          title: "Historical Related Systems",
          summary: "A long-term catalog article recalled through PostgreSQL BM25.",
          authors: [{ name: "Historical Author", slug: "historical-author" }],
          source_name: "Example Archive",
          source_domain: "example.com",
          detected_language: "en",
          topics: ["systems"],
          reading_time_minutes: 18,
          published_at: "2020-04-12T00:00:00Z",
          score: 0.91,
          reason: { reason_type: "because_you_read", label: "Because you read CHIP Act", is_external_signal: false },
          is_saved: false,
        },
      ],
    };
    const seen = [];
    const readerToken = "clerk-test-token";
    const ownerReceipt = request => existingOwnerReceipt(request, "Bearer " + readerToken);
    try {
      setClerkJwtVerifierForTests(async token => ({ok:token===readerToken,sub:"fixture-discover-reader"}));
      setContainerFetchForTests(async (request) => {
        const admitted = ownerReceipt(request);
        if (admitted) return admitted;
        seen.push({ path: new URL(request.url).pathname, search: new URL(request.url).search });
        return privateSelectionFixture(backendPayload);
      });
      const resp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fexample.com%2Fanchor&title=CHIP%20Act&limit=6", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("X-Discover-Ranking-Engine"), "postgres_bm25_sql_hybrid");
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(resp.headers.has("X-ReaderPod-Discover-Policy"), false);
      const payload = await resp.json();
      assert.equal(payload.cards[0].canonical_url, backendCanonical);
      assert.equal(payload.cards[0].catalog_item_id, backendStableId);
      assert.equal(payload.items[0].article_id, backendStableId);
      assert.equal(seen[0]?.path, "/v1/discover/related");
      assert.ok(seen[0]?.search.includes("url=https"));

      setContainerFetchForTests(async request =>
        ownerReceipt(request) ?? privateSelectionFixture({ ...backendPayload, cards: [], items: [] }));
      const emptyResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fexample.com%2Fanchor&limit=6", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(emptyResp.status, 200);
      const emptyPayload = await emptyResp.json();
      assert.deepEqual(emptyPayload.cards, [], "an authoritative empty PostgreSQL result must not fall back to undismissed R2 cards");

      setContainerFetchForTests(async request => ownerReceipt(request) ?? Response.json({ error: "cold" }, { status: 503 }));
      const fallbackResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(fallbackResp.status, 503);
      assert.equal(fallbackResp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(fallbackResp.headers.get("Vary"), "Authorization");
      assert.deepEqual(await fallbackResp.json(), {code:"discover_selection_unavailable"});
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("GET /v1/discover/feed returns all 6 sections with diversity cap and GET /v1/discover/sections/:slug paginates", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildVariedSnapshot()));

    const feedResp = await editorialOnly(
      new Request("https://api.readerpod.app/v1/discover/feed?topics=ai,science"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(feedResp.status, 200);
    const feed = await feedResp.json();
    assert.equal(feed.ranking_engine, "sql_rules_hybrid");
    assert.equal(feed.personalization_state, "personalized");
    assert.deepEqual(
      feed.sections.map((s) => s.slug),
      [...VALID_DISCOVER_SECTIONS]
    );
    for (const sec of feed.sections) {
      assert.ok(sec.cards.length >= 4, `Section ${sec.slug} should have >= 4 cards, got ${sec.cards.length}`);
      const domainCounts = new Map();
      for (const card of sec.cards) {
        const count = (domainCounts.get(card.source_domain) || 0) + 1;
        domainCounts.set(card.source_domain, count);
        assert.ok(count <= 2, `Publisher diversity cap exceeded in ${sec.slug} for ${card.source_domain}`);
      }
    }

    const deepSection = feed.sections.find((s) => s.slug === "deep_reads");
    const fiveMinSection = feed.sections.find((s) => s.slug === "five_min_reads");
    assert.ok(deepSection.cards.every(card => card.reading_time_minutes >= 10));
    assert.ok(fiveMinSection.cards.every(card => card.reading_time_minutes >= 1 && card.reading_time_minutes <= 5));

    // Section pagination + 404 on unknown slug
    const page1 = await editorialOnly(
      new Request("https://api.readerpod.app/v1/discover/sections/deep_reads?limit=3&cursor=0"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(page1.status, 200);
    const page1Json = await page1.json();
    assert.equal(page1Json.cards.length, 3);
    assert.match(page1Json.next_cursor, /^edge[.]1[.]/);

    const badSection = await editorialOnly(
      new Request("https://api.readerpod.app/v1/discover/sections/nonexistent"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(badSection.status, 404);
  });

  it("POST /v1/discover/signals records feedback into R2 and personalizes subsequent feeds", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-user-abc-token" ? { ok: true, sub: "user_abc" } : { ok: false, reason: "invalid" }
      );
      const authHeaders = {
        "Content-Type": "application/json",
        Authorization: "Bearer clerk-user-abc-token",
      };
      const own = request => existingOwnerReceipt(request, authHeaders.Authorization);
      setContainerFetchForTests(async request => own(request) ??
        (new URL(request.url).pathname === "/v1/discover/signals"
          ? new Response(null,{status:202}) : new Response(null,{status:503})));
      const dismissResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST",
          headers: authHeaders,
          body: JSON.stringify({
            user_id: "user_abc",
            item_url: "https://quantamagazine.org/articles/ai-models-1",
            signal: "dismiss",
            section: "top_picks",
          }),
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(dismissResp.status, 202);

      const saveResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST",
          headers: authHeaders,
          body: JSON.stringify({
            user_id: "user_abc",
            item_url: "https://aeon.co/articles/deep-phil-1",
            signal: "save",
            topics: ["philosophy"],
          }),
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(saveResp.status, 202);

      const offlineFeed = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed", { headers: authHeaders }),
        { CONTENT_BUCKET: bucket }, { waitUntil() {} },
      );
      assert.equal(offlineFeed.status, 503, "no silent missing-backend downgrade");
      assert.equal(offlineFeed.headers.get("Cache-Control"), "private, no-store");
      setContainerFetchForTests(async request => own(request) ?? Response.json({ sections: [], personalization_state: "personalized" },
        { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } }));
      const feedResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=spoofed_user", {
          headers: { Authorization: "Bearer clerk-user-abc-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      const feed = await feedResp.json();
      assert.equal(feed.personalization_state, "personalized");

      const allCards = feed.sections.flatMap((s) => s.cards);
      assert.equal(
        allCards.some((c) => c.canonical_url === "https://quantamagazine.org/articles/ai-models-1"),
        false,
        "Dismissed article should be suppressed"
      );
      const savedCard = allCards.find((c) => c.canonical_url === "https://aeon.co/articles/deep-phil-1");
      assert.ok(savedCard, "Saved article should appear in feed");
      assert.equal(savedCard.is_saved, true);
      assert.ok(bucket.store.has("discover/signals/user_abc.json"));
      assert.equal(bucket.store.has("discover/signals/spoofed_user.json"), false);

      // Invalid signal returns 400
      const badSig = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST",
          headers: authHeaders,
          body: JSON.stringify({ item_url: "https://aeon.co/x", signal: "invalid_type" }),
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(badSig.status, 400);
    } finally {
      setContainerFetchForTests(null);
      setClerkJwtVerifierForTests(null);
    }
  });



  it("serves stale R2 snapshots without user-triggered upstream crawls", async () => {
    const bucket = makeMemoryR2Bucket();
    const staleSnapshot = {
      ...buildSyntheticSnapshot(),
      generated_at: "2020-01-01T00:00:00.000Z",
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify(staleSnapshot));
    const originalFetch = globalThis.fetch;
    let upstreamCalls = 0;
    globalThis.fetch = async () => {
      upstreamCalls += 1;
      return new Response("<rss />", { status: 200 });
    };
    try {
      const response = await editorialOnly(
        new Request("https://api.readerpod.app/v1/discover/feed"),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("X-Discover-Cache"), "STALE");
      assert.equal(upstreamCalls, 0, "stale interactive reads must not trigger a background supply crawl");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("production-bound cold and ordinary pull Refresh never collect, and secret GET force is retired", async (t) => {
    resetDiscoverCacheForTests();
    t.after(resetDiscoverCacheForTests);
    t.mock.method(globalThis, "fetch", async () => assert.fail("interactive cold read cannot collect"));
    const bucket = makeMemoryR2Bucket();
    const env = {CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "synthetic-worker",
      IMPORT_QUEUE: {async send() { assert.fail("interactive read cannot enqueue"); }}};
    const auth={"Authorization":"Bearer fixture-cold-reader"};
    setClerkJwtVerifierForTests(async token=>({ok:token==="fixture-cold-reader",sub:"fixture-cold-owner"}));
    setContainerFetchForTests(async ()=>new Response(null,{status:503}));
    t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
    for (const enabled of ["false", "true"]) {
      env.DISCOVER_AUTOMATIC_READING = enabled;
      for (const path of ["/v1/discover/feed", "/v1/discover/feed?refresh=1", "/v1/discover/sections/top_picks"]) {
        const guest = await worker.fetch(new Request("https://api.readerpod.app"+path),env,{waitUntil(){}});
        assert.equal(guest.status,401);
        const res = await worker.fetch(new Request("https://api.readerpod.app"+path,{headers:auth}),env,{waitUntil(){}});
        assert.equal(res.status,503);
        assert.match(res.headers.get("Cache-Control"),/no-store/);
      }
      const forced = await worker.fetch(new Request("https://api.readerpod.app/v1/discover/feed?refresh=catalog",
        {headers:{"X-Worker-Secret":env.WORKER_SHARED_SECRET}}),env,{waitUntil(){}});
      assert.equal(forced.status,410);
      assert.equal((await forced.json()).code,"discover_force_sync_retired");
    }
    assert.equal(bucket.store.size,0);
  });

  it("requires worker authorization for expensive Discover catalog force sync", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
    const originalFetch = globalThis.fetch;
    let upstreamCalls = 0;
    globalThis.fetch = async () => {
      upstreamCalls += 1;
      return new Response("<rss />", { status: 200 });
    };
    try {
      const publicResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?force_sync=1"),
        { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "worker-secret" },
        { waitUntil() {} }
      );
      assert.equal(publicResp.status, 401);
      assert.equal(upstreamCalls, 0);

      const invalidResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?refresh=catalog", {
          headers: { "X-Worker-Secret": "wrong" },
        }),
        { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "worker-secret" },
        { waitUntil() {} }
      );
      assert.equal(invalidResp.status, 401);
      assert.equal(upstreamCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("unauthenticated user_id cannot create or read a server-side Discover profile", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
    const resp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/signals", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          user_id: "forged_user",
          item_url: "https://aeon.co/articles/deep-phil-1",
          signal: "save",
        }),
      }),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 401);
    assert.equal(bucket.store.has("discover/signals/forged_user.json"), false);

    const feedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=forged_user"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    const feed = await feedResp.json();
    assert.equal(feedResp.status,401);
    assert.equal(feed.sections,undefined);
    assert.equal(feedResp.headers.get("Cache-Control"),"private, no-store");

    const relatedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(relatedResp.status, 401);
    assert.equal(relatedResp.headers.get("Vary"), "Authorization");
  });

  it("D-F01: authenticated Undo goes through Edge, persists on the verified profile and reaches replication", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = [];
    const env = {
      CONTENT_BUCKET: bucket,
      DJANGO_BACKEND: {},
      IMPORT_QUEUE: { async send(message) { queue.push(message); } },
    };
    const canonical = "https://example.org/read-later";
    const timestamp = "2026-12-10T00:01:00Z";
    const send = (signal) => worker.fetch(new Request("https://api.readerpod.app/v1/discover/signals", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: "Bearer clerk-test-token" },
      body: JSON.stringify({
        signal, item_url: canonical + "?utm_source=feed", timestamp,
        topics: ["ai"], user_id: "ignored-client-identity", section: "for_you",
      }),
    }), env, { waitUntil() {} });
    const profile = () => JSON.parse(bucket.store.get("discover/signals/clerk-user-1.json"));
    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-test-token" ? { ok: true, sub: "clerk-user-1" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async () => assert.fail("Queue replication must not call another backend"));
      assert.equal((await send("thumbs_down")).status, 202);
      assert.deepEqual(profile().dismissed_urls, [canonical]);
      const undo = await send("undo_not_interested");
      assert.equal(undo.status, 202);
      assert.equal((await undo.json()).item_url, canonical);
      const restored = profile();
      assert.deepEqual(restored.dismissed_urls, []);
      assert.equal(restored.topic_weights.ai, 0);
      assert.equal(restored.source_weights["example.org"], 0);
      assert.deepEqual(queue.map((event) => event.signal), ["thumbs_down", "undo_not_interested"]);
      assert.ok(queue.every((event) => event.api_user_id === "clerk-user-1" && event.timestamp === timestamp));
      assert.equal(bucket.store.has("discover/signals/ignored-client-identity.json"), false);
      assert.equal((await send("undo_not_interested")).status, 202);
      assert.equal((await send("thumbs_down")).status, 202);
      assert.deepEqual(profile(), restored, "retries must not re-hide or boost an article after a tied undo");
      const queueLength = queue.length;
      assert.equal((await send("invented_signal")).status, 400);
      assert.equal(queue.length, queueLength);
      assert.deepEqual(profile(), restored);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("D-F01: Undo never invents a restoration when the old debit is absent or expires", () => {
    const event = (signal, index, url = "target", topics = ["ai", "AI"]) => ({
      item_url: "https://example.org/" + url, signal, topics,
      source_domain: url === "target" ? "example.org" : "other.org",
      recorded_at: new Date(Date.UTC(2026, 11, 10) + index * 1000).toISOString(),
    });
    const apply = (profile, ...args) => applySignalToProfile(profile, "reader", event(...args));
    const original = apply(null, "thumbs_down", 1);
    assert.equal(original.topic_weights.ai, -1.4, "duplicate topic aliases charge once");
    const legacy = JSON.parse(JSON.stringify(original));
    delete legacy.recent_signals[0].applied_penalty;
    const undone = apply(legacy, "undo_not_interested", 2);
    assert.deepEqual(undone.dismissed_urls, []);
    assert.deepEqual(undone.topic_weights, legacy.topic_weights);
    assert.deepEqual(undone.source_weights, legacy.source_weights);
    let full = original;
    for (let n = 2; n <= 100; n += 1) full = apply(full, "open", n, "other-" + n, ["art"]);
    assert.equal(full.recent_signals.length, 100);
    const lastMatch = apply(full, "undo_not_interested", 101);
    assert.equal(lastMatch.topic_weights.ai, 0);
    assert.equal(lastMatch.source_weights["example.org"], 0);
    const expired = apply(full, "open", 101, "other-101", ["art"]);
    const noReceipt = apply(expired, "undo_not_interested", 102);
    assert.equal(noReceipt.recent_signals.length, 100);
    assert.deepEqual(noReceipt.dismissed_urls, []);
    assert.deepEqual(noReceipt.topic_weights, expired.topic_weights);
    assert.deepEqual(noReceipt.source_weights, expired.source_weights);
  });

  it("D-F01: Undo is not a positive signal, including without a recent negative or after clipping", () => {
    const event = (signal, second, topic = "ai") => ({
      item_url: "https://example.org/read-later", signal, source_domain: "example.org", topics: [topic],
      recorded_at: "2026-12-10T00:00:" + String(second).padStart(2, "0") + "Z",
    });
    const apply = (profile, ...args) => applySignalToProfile(profile, "reader", event(...args));
    const restored = apply(null, "undo_not_interested", 3);
    assert.deepEqual(restored.topic_weights, {});
    assert.deepEqual(restored.source_weights, {});
    assert.deepEqual(apply(restored, "dismiss", 2), restored);
    const dismissed = apply(restored, "thumbs_down", 4);
    assert.deepEqual(apply(dismissed, "thumbs_down", 4), dismissed);
    assert.deepEqual(apply(dismissed, "undo_not_interested", 3), dismissed);
    const secondUndo = apply(dismissed, "undo_not_interested", 5, "other");
    assert.deepEqual(secondUndo.topic_weights, { ai: 0 });
    assert.deepEqual(secondUndo.source_weights, { "example.org": 0 });
    assert.deepEqual(secondUndo.dismissed_urls, []);
    const atFloor = { ...restored, topic_weights: { ai: -4.8 }, source_weights: { "example.org": -4 } };
    const clipped = apply(atFloor, "thumbs_down", 6);
    const legacy = JSON.parse(JSON.stringify(clipped));
    delete legacy.recent_signals[0].applied_penalty;
    const legacyUndo = apply(legacy, "undo_not_interested", 7);
    assert.deepEqual(legacyUndo.dismissed_urls, []);
    assert.deepEqual(legacyUndo.topic_weights, legacy.topic_weights);
    assert.deepEqual(legacyUndo.source_weights, legacy.source_weights);
    const neutral = apply(clipped, "undo_not_interested", 7);
    assert.deepEqual(neutral.topic_weights, atFloor.topic_weights);
    assert.deepEqual(neutral.source_weights, atFloor.source_weights);
    assert.deepEqual(apply(neutral, "undo_not_interested", 8).topic_weights, atFloor.topic_weights);
  });

  it("undo_not_interested removes Edge dismissal and reverses the matching negative signal weight", () => {
    const url = "https://example.com/evergreen-ai-classic";
    const dismissed = applySignalToProfile(null, "user-1", {
      item_url: url,
      signal: "thumbs_down",
      source_domain: "example.com",
      topics: ["ai"],
      recorded_at: "2026-12-10T00:00:00Z",
    });
    assert.deepEqual(dismissed.dismissed_urls, [url]);
    assert.equal(dismissed.topic_weights.ai, -1.4);
    assert.equal(dismissed.source_weights["example.com"], -0.84);

    const restored = applySignalToProfile(dismissed, "user-1", {
      item_url: url,
      signal: "undo_not_interested",
      source_domain: "example.com",
      topics: ["ai"],
      recorded_at: "2026-12-10T00:01:00Z",
    });
    assert.deepEqual(restored.dismissed_urls, []);
    assert.equal(restored.topic_weights.ai, 0);
    assert.equal(restored.source_weights["example.com"], 0);
    assert.equal(
      restored.recent_signals.some((record) => record.signal === "thumbs_down" && record.item_url === url),
      false
    );
  });

  it("authenticated POST /v1/discover/signals replicates canonical URL activity to Django PostgreSQL", async () => {
    const bucket = makeMemoryR2Bucket();
    const replicationSeen = [];
    try {
      setClerkJwtVerifierForTests(async token=>({ok:["clerk-test-token","clerk-local-fixture"].includes(token),sub:"synthetic-reader"}));
      setContainerFetchForTests(async (request) => {
        replicationSeen.push({
          path: new URL(request.url).pathname,
          authorization: request.headers.get("Authorization"),
          body: await request.text(),
        });
        return Response.json({ accepted: true }, { status: 202 });
      });
      const resp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer clerk-test-token",
          },
          body: JSON.stringify({
            user_id: "clerk-user-1",
            item_url: "https://example.com/evergreen-ai-classic?utm_source=readerpod",
            signal: "open",
            section: "for_you",
          }),
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 202);
      await new Promise((resolve) => setTimeout(resolve, 0));
      assert.equal(replicationSeen.length, 1);
      assert.equal(replicationSeen[0].path, "/v1/discover/signals");
      assert.equal(replicationSeen[0].authorization, "Bearer clerk-test-token");
      const replicatedBody = JSON.parse(replicationSeen[0].body);
      assert.equal(replicatedBody.signal, "open");
      assert.match(replicatedBody.item_url, /evergreen-ai-classic/);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("keeps first-party Discover feedback while Edge never emits client signal analytics", async () => {
    const sent = [], queued = [], tasks = [];
    const realFetch = globalThis.fetch;
    const bucket = makeMemoryR2Bucket();
    const env = {
      CONTENT_BUCKET: bucket,
      DJANGO_BACKEND: {},
      IMPORT_QUEUE: { async send(m) { queued.push(m); } },
      POSTHOG_PROJECT_TOKEN: "synthetic",
      POSTHOG_HOST: "https://telemetry.invalid",
    };
    try {
      globalThis.fetch = async (url, init) => {
        sent.push([String(url), JSON.parse(init.body)]);
        return new Response(null, { status: 204 });
      };
      setClerkJwtVerifierForTests(async () => ({ ok: true, sub: "test-reader-only" }));
      setContainerFetchForTests(async () => { throw Error("no secondary sync"); });
      for (const section of ["top_picks", "because_you_read", "custom-author-label", null]) {
        const response = await worker.fetch(
          new Request("https://api.readerpod.app/v1/discover/signals", {
            method: "POST",
            headers: { "Content-Type": "application/json", Authorization: "Bearer clerk-test-token" },
            body: JSON.stringify({
              item_url: "https://article.example/first-party-path", source_domain: "source.example",
              topics: ["sensitive-label"], signal: "save", section,
            }),
          }),
          env, { waitUntil(t) { tasks.push(t); } }
        );
        assert.equal(response.status, 202);
        assert.match((await response.json()).item_url, /first-party-path/);
        await Promise.all(tasks);
        assert.equal(sent.length, 0);
        assert.equal(queued.at(-1).api_user_id, "test-reader-only");
        assert.match(queued.at(-1).item_url, /first-party-path/);
        assert.equal(queued.at(-1).source_domain, "source.example");
        assert.deepEqual(queued.at(-1).topics, ["sensitive-label"]);
      }
      const guest = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ signal: "open", item_url: "https://article.example/guest" }),
        }),
        env, { waitUntil(t) { tasks.push(t); } }
      );
      assert.equal(guest.status, 401);
      await Promise.all(tasks);
      assert.equal(sent.length, 0);
      assert.equal(queued.length, 4);
      assert.match(bucket.store.get("discover/signals/test-reader-only.json"), /first-party-path/);
    } finally {
      globalThis.fetch = realFetch;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("authenticated POST /v1/discover/signals durably queues verified user activity for PostgreSQL replication", async () => {
    const bucket = makeMemoryR2Bucket();
    const queuedMessages = [];
    const replicationSeen = [];
    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-test-token" ? { ok: true, sub: "clerk-user-1" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async (request) => {
        replicationSeen.push(new URL(request.url).pathname);
        return Response.json({ accepted: true }, { status: 202 });
      });
      const resp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/signals", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer clerk-test-token",
          },
          body: JSON.stringify({
            user_id: "spoofed-user-id",
            item_url: "https://example.com/evergreen-ai-classic?utm_source=readerpod",
            signal: "save",
            section: "for_you",
          }),
        }),
        {
          CONTENT_BUCKET: bucket,
          DJANGO_BACKEND: {},
          IMPORT_QUEUE: {
            async send(message) {
              queuedMessages.push(message);
            },
          },
        },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 202);
      assert.equal(queuedMessages.length, 1);
      assert.equal(queuedMessages[0].kind, "discover_user_signal");
      assert.equal(queuedMessages[0].api_user_id, "clerk-user-1");
      assert.ok(bucket.store.has("discover/signals/clerk-user-1.json"));
      assert.equal(bucket.store.has("discover/signals/spoofed-user-id.json"), false);
      assert.equal(queuedMessages[0].signal, "save");
      assert.match(queuedMessages[0].item_url, /evergreen-ai-classic/);
      assert.equal(replicationSeen.length, 0, "durable queueing must not duplicate via immediate forwarding");
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("discover user signal queue posts worker-authenticated canonical activity and retries backend failure", async () => {
    const requests = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      requests.push({ url: String(url), init });
      return Response.json({ accepted: true }, { status: 202 });
    };
    const events = [];
    const message = {
      body: {
        kind: "discover_user_signal",
        queued_at: new Date().toISOString(),
        api_user_id: "clerk-user-1",
        item_url: "https://example.com/evergreen-ai-classic",
        signal: "open",
        section: "for_you",
      },
      ack() {
        events.push("ack");
      },
      retry() {
        events.push("retry");
      },
    };
    try {
      await handleDiscoverUserSignalQueue([message], {
        BACKEND_ORIGIN: "https://django.internal",
        WORKER_SHARED_SECRET: "worker-secret",
      });
      assert.deepEqual(events, ["ack"]);
      assert.equal(requests.length, 1);
      assert.equal(requests[0].url, "https://django.internal/v1/discover/signals");
      assert.equal(requests[0].init.headers["X-ReaderPod-Api-User-Id"], "clerk-user-1");
      assert.equal(requests[0].init.headers["X-Worker-Secret"], "worker-secret");
      const firstBody = JSON.parse(requests[0].init.body);
      assert.equal(firstBody.item_url, "https://example.com/evergreen-ai-classic");
      assert.equal(firstBody.timestamp, message.body.queued_at);

      globalThis.fetch = async () => Response.json({ accepted: false }, { status: 202 });
      events.length = 0;
      await handleDiscoverUserSignalQueue([message], {
        BACKEND_ORIGIN: "https://django.internal",
        WORKER_SHARED_SECRET: "worker-secret",
      });
      assert.deepEqual(events, ["retry"], "unsynced catalog items must be retried instead of acked");

      globalThis.fetch = async () => new Response("backend unavailable", { status: 503 });
      events.length = 0;
      await handleDiscoverUserSignalQueue([message], {
        BACKEND_ORIGIN: "https://django.internal",
        WORKER_SHARED_SECRET: "worker-secret",
      });
      assert.deepEqual(events, ["retry"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("GET /v1/discover/related ranks related articles by lexical/topic overlap and excludes the anchor URL", async () => {
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const resp = await editorialOnly(
      new Request(
        "https://api.readerpod.app/v1/discover/related?url=https://quantamagazine.org/articles/ai-models-1&title=AI+models+reasoning&limit=4"
      ),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.items.length, 4);
    assert.equal(
      data.items.some((i) => i.canonical_url === "https://quantamagazine.org/articles/ai-models-1"),
      false,
      "Anchor URL must be excluded from related items"
    );
    assert.ok(
      data.items[0].topics.includes("ai"),
      `Top related item should be AI-related, got: ${data.items[0].title}`
    );

    // Searching for a similar article proves no reading history.
    assert.ok(data.items.every(c => ["topic_match", "lexical_interest_match"].includes(c.reason.reason_type)));

    // Direct unit check on rankRelatedArticles
    const direct = rankRelatedArticles(snapshot.items, { title: "AI models", limit: 3 });
    assert.equal(direct.length, 3);
    assert.ok(direct[0].title.toLowerCase().includes("ai"));
  });

  it("NEVER calls Google Ranking API even when legacy credentials are present, and routes TypeSafe Jev via native Cloudflare env.AI binding", async () => {
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    let googleCalled = false;
    let jevCalls = 0;
    const bindingCalls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("discoveryengine.googleapis.com")) {
        googleCalled = true;
        return Response.json({ records: [] });
      }
      return new Response("unexpected", { status: 500 });
    };

    const mockAiBinding = {
      async run(model, inputs, options) {
        jevCalls += 1;
        bindingCalls.push({ model, inputs, options });
        const candidates = inputs?.state?.candidates || {};
        const answers = {};
        for (const [key, cand] of Object.entries(candidates)) {
          const title = String(cand.title || "").toLowerCase();
          const high = title.includes("consciousness");
          answers[`rel_${key}`] = { type: "noul", noul: high ? 0.96 : 0.45 };
          answers[`standalone_${key}`] = { type: "noul", noul: 0.94 };
        }
        return {
          model: "jev-1.14.0",
          answers,
          usage: { input_tokens: 950, output_tokens: 0 },
        };
      },
    };

    try {
      // 1. Even with Google credentials set, Google Ranking API MUST NOT be invoked
      const rulesResp = await editorialOnly(
        new Request("https://api.readerpod.app/v1/discover/feed?topics=philosophy"),
        {
          CONTENT_BUCKET: bucket,
          GOOGLE_DISCOVERY_ENGINE_PROJECT_ID: "legacy-project",
          GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN: "ya29.legacy-token",
          GOOGLE_RANKING_API_KEY: "legacy-key",
        },
        { waitUntil() {} }
      );
      assert.equal(rulesResp.status, 200);
      const rulesData = await rulesResp.json();
      assert.equal(rulesData.ranking_engine, "sql_rules_hybrid");
      assert.equal(googleCalled, false, "Google Ranking API must NEVER be called in Discover V2");

      // 2. When opted into Jev personalized rerank with native env.AI binding, routes via readerpod-ai-gateway
      //    using ONE single batched shortlist request (not N separate requests)
      const jevResp = await editorialOnly(
        new Request("https://api.readerpod.app/v1/discover/feed?topics=philosophy"),
        {
          AI: mockAiBinding,
          CONTENT_BUCKET: bucket,
          CF_AIG_GATEWAY_ID: "readerpod-ai-gateway",
          DISCOVER_JEV_PERSONALIZED_RERANK: "true",
          JEV_MONTHLY_BUDGET_USD: "5.0",
        },
        { waitUntil() {} }
      );
      assert.equal(jevResp.status, 200);
      const jevData = await jevResp.json();
      assert.equal(jevData.ranking_engine, "jev_system_one");
      assert.equal(jevCalls, 1, "Shortlist rerank must pack candidates into ONE single Jev request");
      assert.equal(bindingCalls[0].model, "typesafe/jev-1.14.0");
      assert.equal(bindingCalls[0].options.gateway.id, "readerpod-ai-gateway");
      assert.deepEqual(bindingCalls[0].options.gateway.metadata, {
        action: "discover:jev_personalized_rerank",
        trigger: "system_discover_jev",
        surface: "edge_worker",
      });
      const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket });
      assert.equal(ledger.calls, 1);
      assert.ok(ledger.estimated_cost_usd > 0 && ledger.estimated_cost_usd < 0.01);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("enables XWorkMind parsing, Apple Podcasts episode parsing, 24h daily cron idempotency, and zero paid search", async (t) => {
    const authorization = useProductFixture(t);
    const xwm = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "xworkmind-overseas");
    assert.ok(xwm, "XWorkMind should be registered in source catalog");
    assert.equal(xwm.isActive, true);
    assert.equal(Object.hasOwn(xwm, "licenseStatus"), false);
    assert.equal(
      CURATED_DISCOVER_SOURCES.some((source) => Object.hasOwn(source, "licenseStatus")),
      false,
      "Discover sources must not carry license metadata or license gates"
    );
    assert.equal(DISCOVER_CADENCE_HOURS, 24);

    const sampleXwmHtml = `
      <li data-card="article"><a title="How to get dangerously good with AI agents" href="/en/rankings/articles/overseas/2128546860163879229">Title</a>
      <img src="https://pbs.twimg.com/media/HYodiixXkAAIgGf?format=jpg&amp;name=small"/>
      <span title="Bookmarks 109,685">110K</span>
      <a href="https://x.com/gregisenberg/status/2128546860163879229">Open</a></li>
      <script>self.__next_f.push([1,"{\\"href\\":\\"/en/rankings/articles/overseas/2128550948322558103\\",\\"prefetch\\":false,\\"title\\":\\"$$4.6M of YouTube Scripting Knowledge\\"} Bookmarks 2,540 https://pbs.twimg.com/media/HYohqNcWkAApCxo?format=jpg https://x.com/FaradayYouTube/status/2128550948322558103"])</script>
    `;
    const xwmItems = parseXWorkMindRankingsHtml(sampleXwmHtml, xwm, "2026-12-09T05:00:00Z");
    assert.equal(xwmItems.length, 2);
    assert.equal(xwmItems[0].canonical_url, "https://x.com/gregisenberg/status/2128546860163879229");
    assert.equal(xwmItems[0].title, "How to get dangerously good with AI agents");
    assert.equal(xwmItems[0].external_bookmarks, 109685);
    assert.equal(xwmItems[0].content_kind, "x_article");
    assert.equal(xwmItems[0].published_at, null);
    assert.equal(xwmItems[0].word_count, 0);
    assert.equal(xwmItems[1].title, "$4.6M of YouTube Scripting Knowledge");
    assert.equal(xwmItems[1].external_bookmarks, 2540);

    // Parse Apple Podcasts Top Episodes JSON (episode-level only, no Top Shows, no STT/TTS)
    const appleSrc = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "apple-podcasts-top-episodes");
    assert.ok(appleSrc);
    const episodes = parseApplePodcastsTopEpisodesJson(
      {
        feed: {
          results: [
            {
              id: "1000806361452",
              name: "The Secret Money Behind D.C.",
              artistName: "The New York Times",
              kind: "podcast-episodes",
              artworkUrl100: "https://is1-ssl.mzstatic.com/100x100bb.png",
              genres: [{ name: "Daily News" }],
              url: "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000806361452",
            },
            {
              id: "99999",
              name: "Show Entry Should Be Ignored",
              artistName: "Show",
              kind: "podcasts",
              url: "https://podcasts.apple.com/us/podcast/show/id99999",
            },
          ],
        },
      },
      appleSrc,
      "2026-12-09T05:00:00Z"
    );
    assert.equal(episodes.length, 1);
    assert.equal(episodes[0].content_kind, "podcast_episode");
    assert.equal(episodes[0].external_guid, "apple-episode:1000806361452");
    assert.equal(episodes[0].summary, "");
    assert.equal(episodes[0].published_at, null);

    // Verify paid discovery search is disabled by default even when EXA_API_KEY/APIFY_API_TOKEN exist
    const originalFetch = globalThis.fetch;
    let outboundCalls = 0;
    globalThis.fetch = async () => {
      outboundCalls += 1;
      return new Response("unexpected", { status: 500 });
    };
    try {
      const searchResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discovery/search", {
          method: "POST",
          headers: { ...authorization, "Content-Type": "application/json" },
          body: JSON.stringify({ query: "robotics essays" }),
        }),
        { EXA_API_KEY: "exa_test", APIFY_API_TOKEN: "apify_test" },
        { waitUntil() {} }
      );
      assert.equal(searchResp.status, 200);
      const searchJson = await searchResp.json();
      assert.equal(searchJson.provider, "none");
      assert.equal(searchJson.disabled_by_policy, true);
      assert.equal(outboundCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }

    // Verify 24h daily run idempotency marker
    const bucket = makeMemoryR2Bucket();
    assert.equal(await isDailyDiscoverRunDue({ CONTENT_BUCKET: bucket }, "2026-12-09"), true);
    await bucket.put("discover/daily-run/v1/2026-12-09.json", JSON.stringify({ run_date: "2026-12-09" }));
    assert.equal(await isDailyDiscoverRunDue({ CONTENT_BUCKET: bucket }, "2026-12-09"), false);
  });

  it("extracts X Long Articles via free FxTwitter server adapter and blocks paid cloud fallbacks by default", async () => {
    assert.deepEqual(parseXStatusUrl("https://x.com/0xMovez/status/2129225587289890865"), {
      screenName: "0xMovez",
      statusId: "2129225587289890865",
    });
    assert.deepEqual(parseXStatusUrl("https://x.com/0xMovez/article/2129225587289890865"), {
      screenName: "0xMovez",
      statusId: "2129225587289890865",
    });
    assert.equal(parseXStatusUrl("https://x.com/i/article/2128139610777645056"), null);
    assert.deepEqual(parseXStatusUrl("https://x.com/article/status/2129225587289890865"), {
      screenName: "article",
      statusId: "2129225587289890865",
    });
    assert.equal(isFirecrawlCloudEndpoint("https://api.firecrawl.dev/v1/scrape"), true);
    assert.equal(isFirecrawlCloudEndpoint("http://firecrawl-local:3002"), false);

    const originalFetch = globalThis.fetch;
    const requestedUrls = [];
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      requestedUrls.push(target);
      if (target === "https://api.fxtwitter.com/0xMovez/status/2129225587289890865") {
        return Response.json({
          code: 200,
          tweet: {
            id: "2129225587289890865",
            created_timestamp: 1796481913,
            author: { name: "Movez", screen_name: "0xMovez", avatar_url: "https://pbs.twimg.com/avatar.jpg" },
            article: {
              id: "art_9001",
              title: "How to become a Robotics Engineer",
              preview_text: "A structured roadmap from kinematics to real hardware.",
              created_at: "2026-12-05T14:45:13.000Z",
              cover_media: { media_info: { original_img_url: "https://pbs.twimg.com/cover.jpg" } },
              content: {
                blocks: [
                  { type: "header-one", text: "Foundations" },
                  { type: "unstyled", text: "Start with linear algebra and rigid body dynamics." },
                  { type: "atomic", text: " ", entityRanges: [{ key: 0 }] },
                ],
                entityMap: [
                  { key: "0", value: { type: "MEDIA", data: { mediaItems: [{ mediaId: "m1" }] } } },
                ],
              },
              media_entities: [
                { media_id: "m1", media_info: { __typename: "ApiImage", original_img_url: "https://pbs.twimg.com/fig1.png" } },
              ],
            },
          },
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const direct = await extractXPostOrArticleViaFxTwitter("https://x.com/0xMovez/status/2129225587289890865");
      assert.ok(direct);
      assert.equal(direct.extractor_provider, "fxtwitter");
      assert.equal(direct.x_content_kind, "x_article");
      assert.equal(direct.x_identity, "article:art_9001");
      assert.equal(direct.title, "How to become a Robotics Engineer");
      assert.equal(direct.canonical_url, "https://x.com/0xMovez/article/2129225587289890865");
      assert.equal(direct.blocks.some((b) => b.block_type === "cover"), true);
      assert.equal(direct.blocks.some((b) => b.block_type === "heading"), true);
      assert.equal(direct.blocks.some((b) => b.block_type === "image"), true);

      const canonicalArticle = await extractXPostOrArticleViaFxTwitter("https://x.com/0xMovez/article/2129225587289890865");
      assert.ok(canonicalArticle);
      assert.equal(canonicalArticle.extractor_provider, "fxtwitter");
      assert.equal(canonicalArticle.x_content_kind, "x_article");
      assert.equal(canonicalArticle.canonical_url, "https://x.com/0xMovez/article/2129225587289890865");

      // Failure on FxTwitter MUST NOT escalate to paid Exa / Firecrawl Cloud / Apify even if keys are set
      const failResp = await handleWebExtract(
        new Request("https://api.readerpod.app/v1/extract", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://x.com/missing/status/999999", context: "discover" }),
        }),
        { EXA_API_KEY: "exa_k", FIRECRAWL_API_KEY: "fc_k", APIFY_API_TOKEN: "apify_k" }
      );
      assert.equal(failResp.status, 502);
      assert.equal(
        requestedUrls.some((u) => u.includes("api.exa.ai") || u.includes("api.firecrawl.dev") || u.includes("apify.com")),
        false,
        "Paid cloud extractors must never be invoked automatically on FxTwitter failure"
      );

      // Jev privacy guard rejects user_id in state
      const priv = await callJevSystemOne(
        { TYPESAFE_API_KEY: "ts_key" },
        { user_id: "usr_secret_123", title: "Test" },
        { q: { type: "noul", instructions: "Test?" } }
      );
      assert.equal(priv.ok, false);
      assert.equal(priv.unavailableReason, "privacy_violation");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("calls Firecrawl Local /v2/scrape with optional authorization on thin SPA pages and rejects cloud hosts", async t => {
    assert.equal(resolveFirecrawlLocalScrapeUrl("https://api.firecrawl.dev"), null);
    assert.equal(resolveFirecrawlLocalScrapeUrl("https://eu.firecrawl.dev/v2/scrape"), null);
    assert.equal(
      resolveFirecrawlLocalScrapeUrl("http://firecrawl-local.internal:3002"),
      "http://firecrawl-local.internal:3002/v2/scrape"
    );
    assert.equal(
      resolveFirecrawlLocalScrapeUrl("http://firecrawl-local.internal:3002/v2/"),
      "http://firecrawl-local.internal:3002/v2/scrape"
    );
    assert.equal(
      resolveFirecrawlLocalScrapeUrl("http://firecrawl-local.internal:3002/v2/scrape"),
      "http://firecrawl-local.internal:3002/v2/scrape"
    );
    assert.equal(
      resolveFirecrawlLocalScrapeUrl("http://firecrawl-local.internal:3002/v1/scrape"),
      "http://firecrawl-local.internal:3002/v2/scrape"
    );

    const calls = [];
    t.mock.method(globalThis, "fetch", async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push({ url: target, method: init?.method || "GET", headers: init?.headers || {}, body: init?.body });
      if (target === "https://spa-target.example.org/essay") {
        return new Response("<html><body><div id='root'>Loading...</div></body></html>", {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      if (target === "http://firecrawl-local.internal:3002/v2/scrape") {
        return Response.json({
          success: true,
          data: {
            html:
              "<html><head><title>Firecrawl Local V2 Rendered Essay</title></head>" +
              "<body><article><h1>Firecrawl Local V2 Rendered Essay</h1>" +
              `<p>${"Substantive long-form engineering essay rendered by Firecrawl Local v2. ".repeat(20)}</p>` +
              `<p>${"Second detailed paragraph confirming full body recovery after SPA shell. ".repeat(15)}</p>` +
              "</article></body></html>",
            metadata: {
              title: "Firecrawl Local V2 Rendered Essay",
              sourceURL: "https://spa-target.example.org/essay",
              statusCode: 200,
            },
          },
        });
      }
      return new Response("Not Found", { status: 404 });
    });

    for (const suffix of ["", "/v2/", "/v2/scrape", "/v1/scrape"]) {
      for (const token of ["local-container-token", undefined]) {
        calls.length = 0;
        const resp = await handleWebExtract(
          new Request("https://api.readerpod.app/v1/extract", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ url: "https://spa-target.example.org/essay", context: "discover" }),
          }),
          {
            FIRECRAWL_LOCAL_URL: "http://firecrawl-local.internal:3002" + suffix,
            FIRECRAWL_LOCAL_TOKEN: token,
          }
        );
        assert.equal(resp.status, 200);
        const data = await resp.json();
        assert.equal(data.extractor_provider, "firecrawl_local");
        assert.equal(data.title, "Firecrawl Local V2 Rendered Essay");
        assert.match(data.blocks.map(block => block.plain_text).join(" "), /full body recovery/);
        const [origin, localCall] = calls;
        assert.equal(calls.length, 2, suffix);
        assert.equal(origin.url, "https://spa-target.example.org/essay");
        assert.equal(new Headers(origin.headers).has("Authorization"), false);
        assert.equal(localCall.url, "http://firecrawl-local.internal:3002/v2/scrape");
        assert.equal(new Headers(localCall.headers).get("Authorization"), token ? "Bearer " + token : null);
        const parsedBody = JSON.parse(String(localCall.body));
        assert.equal(parsedBody.url, "https://spa-target.example.org/essay");
        assert.deepEqual(parsedBody.formats, ["html", "markdown"]);
        assert.equal(parsedBody.onlyMainContent, true);
      }
    }
  });

  it("pull-to-refresh (refresh=1) reloads fresh R2 snapshot without blocking on upstream source scrapes and returns Cache-Control: no-store", async () => {
    const bucket = makeMemoryR2Bucket();
    const nowIso = new Date().toISOString();
    const makeItem = (idx, title) => ({
      jev_assessed: true, jev_assessed_at: nowIso, jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
      id: `item_${idx}`,
      article_id: `art_${idx}`,
      canonical_url: `https://example.com/article-${idx}`,
      title,
      summary: `Substantive essay number ${idx} covering AI engineering and distributed systems.`,
      authors: ["Test Author"],
      source_slug: "test-source",
      source_name: "Test Source",
      source_domain: "example.com",
      cover_image_url: null,
      topics: ["ai", "engineering"],
      reading_time_minutes: 6,
      published_at: nowIso,
      discovered_at: nowIso,
      detected_language: "en",
      content_kind: "article",
      quality_weight: 0.9,
      is_classic: false,
    });

    await bucket.put(
      "discover/catalog_v1.json",
      JSON.stringify({
        version: 1,
        generated_at: nowIso,
        source_count: 1,
        synced_sources: 1,
        failed_sources: [],
        item_count: 2,
        items: [makeItem(1, "Old Cached Title"), makeItem(2, "Second Article")],
      })
    );

    const originalFetch = globalThis.fetch;
    let upstreamFetches = 0;
    globalThis.fetch = async () => {
      upstreamFetches += 1;
      throw new Error("Upstream feed scrape must NOT run synchronously on end-user refresh=1");
    };

    try {
      // Warm isolate memory first
      const r1 = await editorialOnly(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=ios_reader&topics=ai"),
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(r1.status, 200);
      assert.equal(upstreamFetches, 0);

      // Update R2 snapshot behind isolate memory
      await bucket.put(
        "discover/catalog_v1.json",
        JSON.stringify({
          version: 1,
          generated_at: nowIso,
          source_count: 1,
          synced_sources: 1,
          failed_sources: [],
          item_count: 2,
          items: [makeItem(1, "Updated R2 Daily Snapshot Title"), makeItem(2, "Second Article")],
        })
      );

      // End-user pull-to-refresh (?refresh=1) bypasses isolate memory, reads fresh R2, never crawls upstream, sets no-store
      const r2 = await editorialOnly(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=ios_reader&topics=ai&refresh=1"),
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(r2.status, 200);
      assert.equal(r2.headers.get("cache-control"), "no-store");
      assert.equal(upstreamFetches, 0);
      const body2 = await r2.json();
      const allTitles = body2.sections.flatMap((s) => s.cards.map((c) => c.title));
      assert.ok(
        allTitles.includes("Updated R2 Daily Snapshot Title"),
        "refresh=1 must pick up the latest R2 catalog snapshot immediately"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("overlapping refreshes serve their own saved edition regardless of read completion order", async t => {
    const fetch = t.mock.method(globalThis, "fetch", async () => assert.fail("refresh cannot collect"));
    for (const order of [[0, 1, 2], [2, 0, 1], [1, 2, 0]]) {
      const reads = order.map(() => Promise.withResolvers());
      const completed = [];
      const pending = reads.map(async (gate, edition) => {
        const snapshot = buildVariedSnapshot(edition + 2);
        for (const item of snapshot.items) item.title += " edition " + edition;
        const expected = snapshot.items.map(item => item.title).sort();
        const bucket = makeMemoryR2Bucket();
        const get = bucket.get;
        bucket.get = async key => {
          if (key !== "discover/catalog_v1.json") return get(key);
          await gate.promise;
          completed.push(edition);
          return { json: async () => snapshot };
        };
        const response = await editorialOnly(new Request("https://api.example/v1/discover/feed?refresh=1"),
          { CONTENT_BUCKET: bucket });
        assert.equal(response.status, 200);
        assert.equal(response.headers.get("Cache-Control"), "no-store");
        const titles = (await response.json()).sections.flatMap(section => section.cards.map(card => card.title));
        assert.deepEqual(titles.sort(), expected, "completion order " + order);
      });
      setImmediate(() => { for (const i of order) reads[i].resolve(); });
      await Promise.all(pending);
      assert.deepEqual(completed, order);
    }
    assert.equal(fetch.mock.callCount(), 0);
  });

  it("guards against module-scope Promise state in Discover/Jev Workers (Cloudflare Error 1101 prevention)", () => {
    for (const relPath of ["../discover.ts", "../jev.ts"]) {
      const src = readFileSync(fileURLToPath(new URL(relPath, import.meta.url)), "utf8");
      assert.equal(
        /^(?:export\s+)?(?:let|const|var)\s+\w+\s*(?::\s*Promise<|=\s*Promise\.)/m.test(src),
        false,
        `${relPath} must never declare module-level Promise variables (causes Cloudflare Error 1101 across requests)`
      );
    }
  });

  it("unwraps Techmeme RSS aggregator permalinks to real target article URLs, real publisher domains, and HTTPS covers", () => {
    const techmemeSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "techmeme");
    assert.ok(techmemeSource);
    const sampleXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel>
        <item>
          <title>The UK government launches its National Cyber Action Plan (Alexander Martin/The Record)</title>
          <link>https://www.techmeme.com/261209/p18#a261209p18</link>
          <description><![CDATA[<A HREF="https://therecord.media/uk-national-cyber-action-plan"><IMG SRC="http://www.techmeme.com/261209/i18.jpg"></A>
          <P><A HREF="https://www.techmeme.com/261209/p18#a261209p18"><IMG SRC="http://www.techmeme.com/img/pml.png"></A> Alexander Martin / <A HREF="https://therecord.media/">The Record</A>:<BR>
          <SPAN STYLE="font-size:1.3em;"><B><A HREF="https://therecord.media/uk-national-cyber-action-plan">The UK government launches its National Cyber Action Plan</A></B></SPAN>&nbsp; &mdash;&nbsp; The British government is launching its long-delayed National Cyber Action Plan on Wednesday.</P>]]></description>
          <pubDate>Wed, 09 Dec 2026 06:05:00 -0500</pubDate>
        </item>
        <item>
          <title>Techmeme self-only stub without destination link</title>
          <link>https://www.techmeme.com/261209/p99#a261209p99</link>
          <description><![CDATA[<A HREF="https://www.techmeme.com/261209/p99"><IMG SRC="http://www.techmeme.com/img/pml.png"></A>]]></description>
        </item>
      </channel></rss>`;

    const items = parseRssOrAtomFeed(sampleXml, techmemeSource);
    assert.equal(items.length, 1, "Techmeme items without external target URL must be skipped");
    assert.equal(items[0].canonical_url, "https://therecord.media/uk-national-cyber-action-plan");
    assert.equal(items[0].source_domain, "therecord.media");
    assert.equal(items[0].source_name, "The Record");
    assert.equal(items[0].author_name, "Alexander Martin");
    assert.equal(items[0].title, "The UK government launches its National Cyber Action Plan");
    // Tiny Techmeme 124x83 preview thumbnails must be rejected so high-res og:image enrichment runs instead
    assert.equal(items[0].cover_image_url, null);
    assert.ok(items[0].summary.startsWith("The British government is launching"));

    for (const domain of ["journal.example.org", "reporter.example.net"]) {
      const original = "https://" + domain + "/articles/weekly-notes";
      for (const tracking of ["?utm_source=feed", "#overview", "?utm_campaign=morning"]) {
        const item = (id, link) => `<item><title>Weekly notes on the public archives (Alice Reed/Journal)</title>
          <link>https://www.techmeme.com/261209/p${id}</link>
          <description><![CDATA[<a href="https://${domain}/">Journal</a>
          <span><b><a href="${link}">Weekly notes</a></b></span>]]></description></item>`;
        const rows = [item(1, original), item(2, original + tracking)];
        for (const order of [rows, rows.toReversed()]) {
          const result = parseRssOrAtomFeed('<rss version="2.0"><channel>' + order.join("") + "</channel></rss>", techmemeSource);
          assert.deepEqual(result.map(row => [row.canonical_url, row.source_domain, row.author_name]),
            [[original, domain, "Alice Reed"]], tracking);
        }
      }
    }

    // Verify ALDaily assigns the underlying essay's domain, not aldaily.com
    const aldailySource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "arts-and-letters-daily");
    assert.ok(aldailySource);
    const alXml = `<?xml version="1.0"?><rss version="2.0"><channel><item>
      <title>How Harold Bloom Got John Ashbery</title>
      <link>https://evankindley.substack.com/p/how-harold-bloom-got-john-ashbery</link>
      <description>A close reading of literary influence.</description>
    </item></channel></rss>`;
    const alItems = parseRssOrAtomFeed(alXml, aldailySource);
    assert.equal(alItems.length, 1);
    assert.equal(alItems[0].source_domain, "evankindley.substack.com");
  });

  it("upgrades Guardian 140px RSS thumbnails to 1200px clean master URLs, unwraps broken Longreads Jetpack CDN, while keeping no-cover articles eligible as text cards", () => {
    const guardianBlock = `
      <media:content width="140" url="https://i.guim.co.uk/img/media/fc36049038b01b422a04a8503af12536fe60e446/94_0_4018_3214/master/4018.jpg?width=140&amp;quality=85&amp;auto=format&amp;fit=max&amp;s=833f" />
      <media:content width="460" url="https://i.guim.co.uk/img/media/fc36049038b01b422a04a8503af12536fe60e446/94_0_4018_3214/master/4018.jpg?width=460&amp;quality=85&amp;auto=format&amp;fit=max&amp;s=999a" />
    `;
    const guardianCover = extractImageUrl(guardianBlock, []);
    assert.equal(
      guardianCover,
      "https://i.guim.co.uk/img/media/fc36049038b01b422a04a8503af12536fe60e446/94_0_4018_3214/master/4018.jpg?width=1200&dpr=1&s=none&crop=none"
    );

    // Unwraps broken Longreads i0.wp.com Jetpack proxy
    assert.equal(
      normalizeCoverImageUrl(
        "https://i0.wp.com/longreads.com/wp-content/uploads/2026/12/A-Year-in-Reading-Brendan.jpg?fit=1024%2C605&ssl=1"
      ),
      "https://longreads.com/wp-content/uploads/2026/12/A-Year-in-Reading-Brendan.jpg"
    );

    // Rejects tiny Techmeme preview thumbnails and small wordmarks
    assert.equal(isLowResOrRejectedCoverUrl("https://www.techmeme.com/261209/i15.jpg"), true);
    assert.equal(
      isLowResOrRejectedCoverUrl("https://i0.wp.com/stratechery.com/wp-content/uploads/2026/10/logo.png?resize=330%2C138&ssl=1"),
      true
    );

    // Parses PNG IHDR width/height from raw bytes
    const pngHeader = new Uint8Array(24);
    pngHeader.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
    pngHeader.set([0x00, 0x00, 0x04, 0xb0, 0x00, 0x00, 0x01, 0xe0], 16);
    assert.deepEqual(parseImageDimensionsFromBytes(pngHeader), { width: 1200, height: 480 });

    // Cover absence is not an article-quality gate: text cards stay eligible, while qualified covers only receive a ranking bonus.
    const syntheticItems = buildSyntheticSnapshot().items.slice(0, 6);
    const nowMs = Date.now();
    const mixedCatalog = [
      ...syntheticItems,
      {
        id: "no-cover-pg",
        jev_assessed: true, jev_assessed_at: new Date(nowMs).toISOString(), jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
        canonical_url: "https://paulgraham.com/ace.html",
        title: "Billionaires Build",
        summary: "No cover artwork essay",
        author_name: "Paul Graham",
        author_slug: "paul-graham",
        source_slug: "paul-graham",
        source_name: "Paul Graham",
        source_domain: "paulgraham.com",
        cover_image_url: null,
        detected_language: "en",
        topics: ["startups", "tech"],
        reading_time_minutes: 12,
        word_count: 2500,
        published_at: new Date(nowMs - 3600_000).toISOString(),
        quality_weight: 0.99,
      },
    ];
    assert.equal(hasQualifiedDiscoverCover(mixedCatalog[mixedCatalog.length - 1]), false);
    const ranked = buildSectionItems("top_picks", mixedCatalog, {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.equal(
      ranked.some((r) => r.item.canonical_url === "https://paulgraham.com/ace.html"),
      true,
      "Articles without qualified high-res cover images must remain eligible as text cards"
    );
    assert.equal(
      ranked[0].item.canonical_url === "https://paulgraham.com/ace.html",
      false,
      "Qualified illustrated articles should outrank otherwise comparable no-cover articles"
    );
  });

  it("uses Jev timeliness so evergreen essays remain competitive across years", () => {
    const nowMs = Date.parse("2026-12-10T12:00:00.000Z");
    const oldIso = new Date(nowMs - 5 * 365 * 24 * 3600_000).toISOString();
    const base = {
      id: "timeliness-test",
      title: "A deep systems essay",
      summary: "Enduring technical analysis with concrete evidence.",
      author_name: "Essay Author",
      author_slug: "essay-author",
      source_slug: "essay-source",
      source_name: "Essay Source",
      source_domain: "essays.example.org",
      cover_image_url: null,
      detected_language: "en",
      topics: ["engineering"],
      reading_time_minutes: 18,
      word_count: 4200,
      published_at: oldIso,
      discovered_at: oldIso,
      quality_weight: 0.9,
      jev_assessed: true,
      jev_assessed_at: new Date(nowMs).toISOString(),
      jev_intel_version: "article_intel_v3",
      jev_content_format: "standalone_essay_or_report",
      jev_standalone_prob: 0.94,
      jev_composite_score: 0.82,
      jev_triage_action: "pass",
    };
    const timelyOld = {
      ...base,
      id: "timely-old",
      canonical_url: "https://essays.example.org/timely-old",
      jev_timeliness_type: "timely_discussion",
    };
    const evergreenOld = {
      ...base,
      id: "evergreen-old",
      canonical_url: "https://essays.example.org/evergreen-old",
      jev_timeliness_type: "evergreen_deep",
    };

    const ranked = buildSectionItems("top_picks", [timelyOld, evergreenOld], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });

    assert.equal(ranked[0].item.id, "evergreen-old");
    assert.ok(
      ranked[0].score - ranked[1].score > 0.1 && ranked[0].score - ranked[1].score < 0.2,
      `evergreen score should retain a balanced advantage without permanently pinning Top Picks: ${ranked[0].score} vs ${ranked[1].score}`
    );
  });



  it("uses the 48-hour breaking-news half-life instead of the longer section half-life", () => {
    const nowMs = Date.parse("2026-12-10T12:00:00.000Z");
    const weekOldIso = new Date(nowMs - 7 * 24 * 3600_000).toISOString();
    const base = {
      id: "breaking-test",
      title: "Industry breaking news analysis",
      summary: "A current news event with substantive context.",
      author_name: "News Author",
      author_slug: "news-author",
      source_slug: "news-source",
      source_name: "News Source",
      source_domain: "news.example.org",
      cover_image_url: null,
      detected_language: "en",
      topics: ["news"],
      reading_time_minutes: 8,
      word_count: 1800,
      published_at: weekOldIso,
      discovered_at: weekOldIso,
      quality_weight: 0.9,
      jev_assessed: true,
      jev_assessed_at: new Date(nowMs).toISOString(),
      jev_intel_version: "article_intel_v3",
      jev_content_format: "standalone_essay_or_report",
      jev_standalone_prob: 0.94,
      jev_composite_score: 0.82,
      jev_triage_action: "pass",
    };
    const breakingOld = {
      ...base,
      id: "breaking-old",
      canonical_url: "https://news.example.org/breaking-old",
      jev_timeliness_type: "breaking_news",
    };
    const timelyOld = {
      ...base,
      id: "timely-old",
      canonical_url: "https://news.example.org/timely-old",
      jev_timeliness_type: "timely_discussion",
    };

    const ranked = buildSectionItems("top_picks", [breakingOld, timelyOld], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });

    assert.equal(ranked[0].item.id, "timely-old");
    assert.ok(
      ranked[0].score - ranked[1].score > 0.2,
      `week-old breaking news must not retain section-level freshness: ${ranked[0].score} vs ${ranked[1].score}`
    );
  });

  it("Layer 1 deterministically drops Open Thread 463, Hidden Open Threads, AMAs, Classifieds, Housekeeping, and Link Stubs without false positives on real essays", () => {
    // 1. Placeholder RSS descriptions ("...", "Comments") must be recognized so <content:encoded> is used
    assert.equal(isPlaceholderRssDescription("..."), true);
    assert.equal(isPlaceholderRssDescription("Comments"), true);
    assert.equal(isPlaceholderRssDescription("Read more"), true);
    assert.equal(isPlaceholderRssDescription("A thorough investigation of modern compilers."), false);

    // 2. Exact Astral Codex Ten RSS fixture (with <description><![CDATA[...]]></description>)
    const acxSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "astral-codex-ten");
    assert.ok(acxSource);
    const acxXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/">
        <channel>
          <title>Astral Codex Ten</title>
          <item>
            <title><![CDATA[Open Thread 463]]></title>
            <description><![CDATA[...]]></description>
            <link>https://www.astralcodexten.com/p/open-thread-463</link>
            <dc:creator><![CDATA[Scott Alexander]]></dc:creator>
            <pubDate>Sun, 06 Dec 2026 21:01:33 GMT</pubDate>
            <content:encoded><![CDATA[<p>This is the weekly visible open thread. Post about anything you want, ask random questions, whatever. ACX has an unofficial subreddit, Discord, and bulletin board, and in-person meetups around the world. Most content is free, some is subscriber only; you can subscribe here. Also: 1: Our World In Data is looking for a new writer to join their team.</p>]]></content:encoded>
          </item>
          <item>
            <title><![CDATA[Hidden Open Thread 463.5]]></title>
            <description><![CDATA[...]]></description>
            <link>https://www.astralcodexten.com/p/hidden-open-thread-463-5</link>
            <pubDate>Wed, 09 Dec 2026 02:00:00 GMT</pubDate>
            <content:encoded><![CDATA[<p>Subscriber hidden open thread for comments.</p>]]></content:encoded>
          </item>
          <item>
            <title><![CDATA[Testing The Multiple Stage Fallacy]]></title>
            <description><![CDATA[...]]></description>
            <link>https://www.astralcodexten.com/p/testing-the-multiple-stage-fallacy</link>
            <dc:creator><![CDATA[Scott Alexander]]></dc:creator>
            <pubDate>Mon, 07 Dec 2026 23:50:02 GMT</pubDate>
            <enclosure url="https://substack-post-media.s3.amazonaws.com/public/images/chart_1200x675.png" length="0" type="image/png"/>
            <content:encoded><![CDATA[<p>In clinical trials and multi-stage screening pipelines, researchers often assume false positives compound symmetrically. Here is an empirical test across twelve published cohorts showing why the true error rate behaves differently.</p>]]></content:encoded>
          </item>
        </channel>
      </rss>`;

    const parsedAcx = parseRssOrAtomFeed(acxXml, acxSource, "2026-12-09T12:00:00Z");
    assert.equal(parsedAcx.length, 1, "Open Thread 463 and Hidden Open Thread must be dropped at RSS ingestion");
    assert.equal(parsedAcx[0].title, "Testing The Multiple Stage Fallacy");
    assert.ok(
      parsedAcx[0].summary.startsWith("In clinical trials and multi-stage screening"),
      `ACX essay summary must fall back to <content:encoded> instead of '...', got: ${parsedAcx[0].summary}`
    );

    // 3. Comprehensive negative (must-drop) non-essay cases
    const mustDrop = [
      {
        title: "Open Thread 463",
        summary: "This is the weekly visible open thread. Post about anything you want, ask random questions, whatever.",
        canonical_url: "https://www.astralcodexten.com/p/open-thread-463",
      },
      { title: "Hidden Open Thread", summary: "" },
      { title: "Subscriber Open Thread #14", summary: "" },
      { title: "Subscriber AMA Thread", summary: "Ask me anything in the comments below!" },
      { title: "Ask Me Anything: December 2026", summary: "" },
      { title: "Weekly Discussion Thread", summary: "" },
      { title: "Monthly Discussion", summary: "" },
      { title: "Thread #88", summary: "" },
      { title: "ACX Classifieds", summary: "" },
      { title: "Job Board: Fall 2026", summary: "" },
      { title: "GMU assistant professor of economics advertisement", summary: "Two tenure-track slots, here is the ad." },
      { title: "Housekeeping: New Newsletter Schedule", summary: "" },
      { title: "Vote In The 2026 Book Review Contest", summary: "" },
      { title: "Monday assorted links", summary: "1. Link one. 2. Link two." },
      { title: "Reading List 12/05/2026", summary: "Links for this week." },
      { title: "datasette-llm 0.3a0", summary: "Release: datasette-llm 0.3a0" },
      {
        title: "Nothing but highlights: is Power Slap the sport we deserve? – podcast",
        canonical_url: "https://www.theguardian.com/news/audio/2026/dec/07/power-slap-podcast",
        content_kind: "article",
      },
      {
        title: "December Community Catchup",
        summary: "Drop your questions in the comments and we will answer them all afternoon!",
      },
    ];
    for (const bad of mustDrop) {
      assert.equal(
        isNonEssayDiscoverCandidate(bad),
        true,
        `Expected non-essay candidate to be dropped: ${bad.title}`
      );
    }
    assert.equal(classifyNonEssayDiscoverReason({ title: "Open Thread 463" }), "community_open_thread");
    assert.equal(classifyNonEssayDiscoverReason({ title: "ACX Classifieds" }), "classifieds_or_job_board");

    // 4. False-positive protection: legitimate essays with words like "open", "thread", "classified", "AMA", "reading list"
    const mustKeep = [
      { title: "The Open-Source AI Revolution", summary: "Why open-weight models reshaped inference economics." },
      { title: "Pulling the Thread on Subsea Cables", summary: "Inside the fragile fiber network beneath the oceans." },
      { title: "A Classified History of Cold War Satellites", summary: "Declassified reconnaissance archives from 1962." },
      { title: "The AMA's Role in Modern Medical Licensing", summary: "How physician credentialing evolved over a century." },
      { title: "Python 3.14 Introduces a New Tail-Call Interpreter", summary: "Compiler engineering benchmarks and bytecode design." },
      { title: "A Reading List for Understanding Quantum Computing", summary: "An annotated essay guiding readers through key textbooks." },
      { title: "Why Software Threads Are Hard to Debug", summary: "Race conditions, lock contention, and structured concurrency." },
      { title: "Opening a New Chapter in Fusion Energy", summary: "Magnetic confinement milestones at ITER and Commonwealth Fusion." },
    ];
    for (const good of mustKeep) {
      assert.equal(
        isNonEssayDiscoverCandidate(good),
        false,
        `Legitimate essay must NEVER be false-positive filtered: ${good.title}`
      );
    }
  });

  it("defensively hides cached Open Thread 463 and Jev-suppressed items from stale R2 snapshots across all sections and related", async () => {
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    const nowIso = new Date().toISOString();
    snapshot.items.unshift(
      {
        id: "stale-open-thread-463",
        canonical_url: "https://www.astralcodexten.com/p/open-thread-463",
        title: "Open Thread 463",
        summary: "...",
        author_name: "Scott Alexander",
        author_slug: "scott-alexander",
        source_slug: "astral-codex-ten",
        source_name: "Astral Codex Ten",
        source_domain: "astralcodexten.com",
        cover_image_url: "https://substack-post-media.s3.amazonaws.com/public/images/hero_1200x675.png",
        detected_language: "en",
        topics: ["science", "psychology", "economics"],
        reading_time_minutes: 14,
        word_count: 3150,
        published_at: nowIso,
        quality_weight: 0.99,
      },
      {
        id: "jev-suppressed-meta",
        canonical_url: "https://example.com/articles/sneaky-housekeeping",
        title: "Spring Community Check-in Notes",
        summary: "Quick meta update about our upcoming member survey and meetup schedule.",
        author_name: "Editor",
        author_slug: "editor",
        source_slug: "example",
        source_name: "Example",
        source_domain: "example.com",
        cover_image_url: "https://example.com/img/checkin_1200x675.jpg",
        detected_language: "en",
        topics: ["science", "psychology"],
        reading_time_minutes: 12,
        word_count: 2400,
        published_at: nowIso,
        quality_weight: 0.99,
        jev_assessed: true, jev_assessed_at: new Date().toISOString(),
        jev_triage_action: "suppress_from_discover",
      }
    );
    snapshot.item_count = snapshot.items.length;
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const resp = await editorialOnly(
      new Request("https://api.readerpod.app/v1/discover/feed?topics=science,psychology"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 200);
    const feed = await resp.json();
    const servedUrls = feed.sections.flatMap((s) => s.cards.map((c) => c.canonical_url));
    assert.equal(
      servedUrls.includes("https://www.astralcodexten.com/p/open-thread-463"),
      false,
      "Stale cached Open Thread 463 must be excluded immediately at serving time across all sections"
    );
    assert.equal(
      servedUrls.includes("https://example.com/articles/sneaky-housekeeping"),
      false,
      "Jev-suppressed item must be excluded across all sections"
    );

    const related = rankRelatedArticles(snapshot.items, {
      title: "Science psychology open discussion",
      topics: ["science", "psychology"],
      limit: 10,
    });
    assert.equal(
      related.some((c) => c.canonical_url === "https://www.astralcodexten.com/p/open-thread-463"),
      false,
      "Related articles must also exclude Open Thread 463"
    );
    assert.equal(
      related.some((c) => c.canonical_url === "https://example.com/articles/sneaky-housekeeping"),
      false,
      "Related articles must also exclude Jev-suppressed items"
    );
  });

  it("audits 100% of catalog items (>24, zero arbitrary cap) via batched Jev calls, caches v2 assessments, and gates unaudited items fail-closed", async () => {
    const bucket = makeMemoryR2Bucket();
    const nowIso = new Date().toISOString();

    // Generate 30 RSS items (> old 24 cap) from two mocked feeds + 1 Open Thread + 1 sneaky housekeeping post
    let revisedExcerpt = false;
    const makeRss = (prefix, count, includeSpecials) => {
      const entries = [];
      if (includeSpecials) {
        entries.push(`
          <item>
            <title><![CDATA[Open Thread 463]]></title>
            <description><![CDATA[...]]></description>
            <link>https://${prefix}.example.org/p/open-thread-463</link>
            <pubDate>${new Date().toUTCString()}</pubDate>
            <content:encoded><![CDATA[<p>This is the weekly visible open thread. Post about anything you want.</p>]]></content:encoded>
          </item>
          <item>
            <title><![CDATA[December Community Note]]></title>
            <description><![CDATA[Quick scheduling note about subscriber meetups and comment guidelines for next week.]]></description>
            <link>https://${prefix}.example.org/p/december-community-note</link>
            <pubDate>${new Date().toUTCString()}</pubDate>
            <media:content url="https://${prefix}.example.org/img/note_1200x675.jpg" width="1200" height="675" />
          </item>
        `);
      }
      for (let i = 1; i <= count; i += 1) {
        entries.push(`
          <item>
            <title><![CDATA[${prefix} Deep Engineering Essay ${i}]]></title>
            <description><![CDATA[${revisedExcerpt && prefix==="alpha" && i===1 ? "Revised" : "Detailed"} analysis number ${i} examining distributed consensus, memory ordering, and production benchmarks.]]></description>
            <link>https://${prefix}.example.org/essays/essay-${i}</link>
            <pubDate>${new Date(Date.now() - i * 3600_000).toUTCString()}</pubDate>
            <media:content url="https://${prefix}.example.org/img/essay-${i}_1200x675.jpg" width="1200" height="675" />
          </item>
        `);
      }
      return `<?xml version="1.0" encoding="UTF-8"?><rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:media="http://search.yahoo.com/mrss/"><channel><title>${prefix}</title>${entries.join("")}</channel></rss>`;
    };

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("feed-alpha")) {
        return new Response(makeRss("alpha", 16, true), { status: 200 });
      }
      if (target.includes("feed-beta")) {
        return new Response(makeRss("beta", 16, false), { status: 200 });
      }
      return new Response("Not Found", { status: 404 });
    };

    let jevBatchCalls = 0;
    const mockAiBinding = {
      async run(_model, inputs) {
        jevBatchCalls += 1;
        const articles = inputs?.state?.articles || {};
        const answers = {};
        for (const [key, art] of Object.entries(articles)) {
          const isHousekeeping = String(art.title || "").includes("Community Note");
          answers[`${key}_content_format`] = {
            type: "choice",
            choice: isHousekeeping ? "housekeeping_or_announcement" : "standalone_essay_or_report",
            confidence: 0.95,
            probabilities: {
              [isHousekeeping ? "housekeeping_or_announcement" : "standalone_essay_or_report"]: 0.95,
            },
          };
          answers[`${key}_is_standalone_reading`] = {
            type: "noul",
            noul: isHousekeeping ? 0.08 : 0.94,
          };
          answers[`${key}_is_promotional_dominant`] = { type: "noul", noul: 0.03 };
          answers[`${key}_is_seo_filler_or_repetitive`] = { type: "noul", noul: 0.04 };
          answers[`${key}_has_substantive_information`] = {
            type: "noul",
            noul: isHousekeeping ? 0.25 : 0.91,
          };
          answers[`${key}_fits_canonical_topic`] = { type: "noul", noul: isHousekeeping ? 0.2 : 0.93 };
          answers[`${key}_primary_topic`] = {
            type: "choice",
            choice: "engineering",
            confidence: 0.88,
            probabilities: { engineering: 0.88, tech: 0.24 },
          };
          answers[`${key}_timeliness_type`] = {
            type: "choice",
            choice: "timely_discussion",
            confidence: 0.86,
            probabilities: { timely_discussion: 0.86, evergreen_deep: 0.1 },
          };
          answers[`${key}_substantive_depth_score`] = {
            type: "score",
            score: isHousekeeping ? 0.3 : 2.6,
            confidence: 0.88,
            legend: { "0": "non-standalone", "1": "brief", "2": "solid", "3": "deep" },
            probabilities: isHousekeeping
              ? { "0": 0.85, "1": 0.1, "2": 0.04, "3": 0.01 }
              : { "0": 0.02, "1": 0.08, "2": 0.3, "3": 0.6 },
          };
        }
        return {
          model: "jev-1.14.0",
          answers,
          usage: { input_tokens: 2200, output_tokens: 0 },
        };
      },
    };

    const twoSources = [
      {
        slug: "alpha-src",
        name: "Alpha Journal",
        domain: "alpha.example.org",
        feedUrl: "https://feed-alpha.example.org/rss",
        topics: ["engineering", "tech"],
        kind: "publisher",
        qualityWeight: 0.94,
        typicalReadMinutes: 10,
      },
      {
        slug: "beta-src",
        name: "Beta Review",
        domain: "beta.example.org",
        feedUrl: "https://feed-beta.example.org/rss",
        topics: ["engineering", "ai"],
        kind: "publisher",
        qualityWeight: 0.93,
        typicalReadMinutes: 11,
      },
    ];

    try {
      const snap1 = await refreshDiscoverCatalog(
        { AI: mockAiBinding, CONTENT_BUCKET: bucket },
        undefined,
        twoSources,
        { enrichCovers: false }
      );
      // 32 essays + 1 sneaky Community Note = 33 items (Open Thread 463 already dropped by Layer 1!)
      assert.equal(snap1.item_count, 33);
      assert.equal(snap1.jev_enriched_count, 33, "ALL 33 items (> old 24 cap) must be Jev-audited in one sync");
      assert.equal(snap1.jev_total_assessed_count, 33);
      assert.equal(jevBatchCalls, 4, "33 items should run in ceil(33/10)=4 batched Jev calls");
      assert.equal(
        snap1.items.some((i) => i.title === "Open Thread 463"),
        false,
        "Open Thread 463 must not enter the catalog"
      );
      const communityNote = snap1.items.find((i) => i.title === "December Community Note");
      assert.ok(communityNote);
      assert.equal(communityNote.jev_triage_action, "suppress_from_discover");

      // Second sync with identical URLs must reuse persisted article_intel_v3 assessments (0 extra Jev calls)
      jevBatchCalls = 0;
      const snap2 = await refreshDiscoverCatalog(
        { AI: mockAiBinding, CONTENT_BUCKET: bucket },
        undefined,
        twoSources,
        { enrichCovers: false }
      );
      assert.equal(jevBatchCalls, 0, "Persisted article_intel_v3 items must not be re-scored on next sync");
      assert.equal(snap2.jev_total_assessed_count, 33);
      const reusedDecisionItem = snap2.items.find((i) => i.jev_assessed === true);
      assert.ok(reusedDecisionItem);
      assert.equal(typeof reusedDecisionItem.jev_evidence_hash, "string");
      assert.equal(reusedDecisionItem.jev_evidence_hash.length, 64);
      assert.equal(reusedDecisionItem.jev_answers?.content_format?.type, "choice");
      assert.equal(typeof reusedDecisionItem.jev_request_correlation_id, "string");

      revisedExcerpt = true;
      const snap3 = await refreshDiscoverCatalog(
        { AI: mockAiBinding, CONTENT_BUCKET: bucket }, undefined, twoSources, { enrichCovers: false }
      );
      assert.equal(jevBatchCalls, 1, "one changed excerpt must invalidate the prior score even at the same URL");
      assert.equal(snap3.jev_enriched_count, 1);
      const revised = snap3.items.find(i => i.summary.startsWith("Revised analysis"));
      assert.ok(revised);
      assert.notEqual(revised.jev_evidence_hash, snap2.items.find(i=>i.canonical_url===revised.canonical_url).jev_evidence_hash);

      // Fail-closed gating: inject an unaudited high-weight item into a catalog with >=10 Jev-audited items;
      // Discover sections MUST hold back the unaudited item rather than letting it leak fail-open.
      const withUnauditedLeak = [
        ...snap1.items,
        {
          id: "unaudited-leak",
          canonical_url: "https://unverified.example.org/mystery-post",
          title: "Mystery Unaudited Post",
          summary: "Not yet audited by Jev due to a transient failure.",
          author_name: "Unknown",
          author_slug: "unknown",
          source_slug: "unverified",
          source_name: "Unverified",
          source_domain: "unverified.example.org",
          cover_image_url: "https://unverified.example.org/hero_1200x675.jpg",
          detected_language: "en",
          topics: ["engineering", "ai"],
          reading_time_minutes: 12,
          word_count: 2500,
          published_at: nowIso,
          quality_weight: 0.99,
          jev_assessed: false,
        },
      ];
      const topPicks = buildSectionItems("top_picks", withUnauditedLeak, {
        nowMs: Date.now(),
        preferredTopics: new Set(),
        profile: null,
      });
      assert.equal(
        topPicks.some((e) => e.item.canonical_url === "https://unverified.example.org/mystery-post"),
        false,
        "Unaudited item must be held back fail-closed when Jev-audited items are available"
      );
      assert.equal(
        topPicks.some((e) => e.item.title === "December Community Note"),
        false,
        "Jev-suppressed housekeeping post must never appear in top_picks"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("unwraps Mediagazer headline links and Longreads editor picks to original publisher articles", () => {
    const mediagazerSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "mediagazer");
    assert.ok(mediagazerSource);
    const mediagazerXml = `<?xml version="1.0"?><rss version="2.0"><channel><item>
      <title>OpenAI expands its Axios deal to fund 14 new local markets (Sara Fischer/Axios)</title>
      <link>https://mediagazer.com/261209/p23#a261209p23</link>
      <description><![CDATA[<A HREF="https://www.axios.com/2026/12/09/openai-axios-local-expansion-14-new-markets"><IMG SRC="http://mediagazer.com/261209/i23.jpg"></A>
      <P>Sara Fischer / <A HREF="https://www.axios.com/">Axios</A>:<BR><SPAN><B><A HREF="https://www.axios.com/2026/12/09/openai-axios-local-expansion-14-new-markets">OpenAI expands its Axios deal</A></B></SPAN> &mdash; OpenAI is funding the launch.</P>]]></description>
      <pubDate>Wed, 09 Dec 2026 19:55:01 -0500</pubDate>
    </item></channel></rss>`;
    const mediaItems = parseRssOrAtomFeed(mediagazerXml, mediagazerSource);
    assert.equal(mediaItems.length, 1);
    assert.equal(mediaItems[0].canonical_url, "https://www.axios.com/2026/12/09/openai-axios-local-expansion-14-new-markets");
    assert.equal(mediaItems[0].source_domain, "axios.com");
    assert.equal(mediaItems[0].author_name, "Sara Fischer");
    assert.equal(mediaItems[0].source_name, "Axios");

    const longreadsSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "longreads");
    assert.ok(longreadsSource);
    const longreadsXml = `<?xml version="1.0"?><rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><item>
      <title>What Can We Learn From the Absurdity of Boltzmann Brains?</title>
      <link>https://longreads.com/2026/12/09/boltzmann-brains-quanta/</link>
      <dc:creator><![CDATA[Peter Rubin]]></dc:creator>
      <pubDate>Wed, 09 Dec 2026 13:00:00 +0000</pubDate>
      <description><![CDATA[“Statistical mechanics suggests that we could be disembodied brains at the end of the universe.”]]></description>
      <content:encoded><![CDATA[<p>Curator note about the article.</p><div><a class="wp-block-button__link" href="https://www.quantamagazine.org/what-can-we-learn-from-the-absurdity-of-boltzmann-brains-20261207/?src=longreads">Read the story</a></div>]]></content:encoded>
    </item></channel></rss>`;
    const longreadItems = parseRssOrAtomFeed(longreadsXml, longreadsSource);
    assert.equal(longreadItems.length, 1);
    assert.equal(longreadItems[0].canonical_url, "https://www.quantamagazine.org/what-can-we-learn-from-the-absurdity-of-boltzmann-brains-20261207");
    assert.equal(longreadItems[0].source_domain, "quantamagazine.org");
    assert.equal(longreadItems[0].published_at, null);
    assert.equal(longreadItems[0].curation_at, "2026-12-09T13:00:00.000Z");
    assert.notEqual(longreadItems[0].author_name, "Peter Rubin", "Curator byline must not be misrepresented as original author");
  });

  it("curation handles, dates and popularity never turn into a publisher byline or publication date", async t => {
    const stories = ["Alice Lee", "editor", "李明", "reporter-17"].map((by, i) => ({
      id: 600 + i, by, title: "A detailed history of science volume " + i,
      url: "https://journal.example.org/reports/" + i, time: 1_700_000_000 + i, score: 100 + i,
    }));
    const api = "https://hacker-news.firebaseio.com/v0/topstories.json";
    const search = "https://hn.algolia.com/api/v1/search?tags=story";
    const requested = [];
    t.mock.method(globalThis, "fetch", async input => {
      const url = String(input);
      requested.push(url);
      if (url === api) return Response.json(stories.map(s => s.id));
      if (url === search) return Response.json({ hits: [...stories].reverse().map(s => ({
        objectID: String(s.id), title: s.title, author: s.by, points: s.score, url: s.url, created_at_i: s.time,
      })) });
      const entry = stories.find(s => url === "https://hacker-news.firebaseio.com/v0/item/" + s.id + ".json");
      return entry ? Response.json(entry) : new Response(null, { status: 404 });
    });
    for (const [adapter, feedUrl] of [["hn_api", api], ["hn_algolia", search]]) {
      resetDiscoverCacheForTests();
      const source = {
        slug: "hn-" + adapter, name: "HN", domain: "news.ycombinator.com", feedUrl, adapter,
        topics: ["tech"], kind: "curator", qualityWeight: 0.9, typicalReadMinutes: 7,
        sourceCategory: "tech_community", isActive: true, isLinkAggregator: true, dailyCandidateBudget: 4,
      };
      const snapshot = await refreshDiscoverCatalog({ CONTENT_BUCKET: makeMemoryR2Bucket() },
        undefined, [source], { enrichCovers: false });
      assert.equal(snapshot.item_count, stories.length);
      for (const story of stories) {
        const item = snapshot.items.find(i => i.canonical_url === story.url);
        assert.ok(item);
        assert.equal(item.author_name, "");
        assert.equal(item.author_slug, "");
        assert.equal(item.published_at, null);
        assert.equal(item.curation_at, new Date(story.time * 1000).toISOString());
        assert.equal(item.external_guid, "hn:" + story.id);
        assert.equal(item.external_bookmarks, story.score);
      }
    }
    assert.equal(requested.length, stories.length + 2);
  });

  it("hydrates HN Algolia historical best articles as free evergreen supply", async () => {
    const bucket = makeMemoryR2Bucket();
    const hnSource = {
      slug: "hn-algolia-test",
      name: "HN Algolia Test",
      domain: "news.ycombinator.com",
      feedUrl: "https://hn.algolia.com/api/v1/search?tags=story&hitsPerPage=2&numericFilters=points%3E500",
      topics: ["tech"],
      kind: "curator",
      qualityWeight: 0.9,
      typicalReadMinutes: 7,
      adapter: "hn_algolia",
      sourceCategory: "tech_community",
      isActive: true,
      isLinkAggregator: true,
      dailyCandidateBudget: 2,
    };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (url) => {
      assert.ok(String(url).startsWith("https://hn.algolia.com/api/v1/search"));
      return new Response(JSON.stringify({
        hits: [
          {
            objectID: "16582136",
            title: "Stephen Hawking has died",
            url: "https://www.bbc.com/news/uk-43396008?utm_source=hn",
            author: "Cogito",
            points: 6015,
            created_at_i: 1520999430,
          },
        ],
      }), { status: 200, headers: { "content-type": "application/json" } });
    };
    try {
      const snapshot = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, [hnSource], { enrichCovers: false });
      assert.equal(snapshot.item_count, 1);
      assert.equal(snapshot.items[0].canonical_url, "https://www.bbc.com/news/uk-43396008");
      assert.equal(snapshot.items[0].source_domain, "bbc.com");
      assert.equal(snapshot.items[0].external_guid, "hn:16582136");
      assert.equal(snapshot.items[0].external_bookmarks, 6015);
      assert.equal(snapshot.items[0].published_at, null);
      assert.equal(snapshot.items[0].curation_at, "2018-03-14T03:50:30.000Z");
      assert.equal(snapshot.items[0].author_name, "", "HN submitters must not be presented as publisher bylines");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prevents cross-section duplicate articles when the catalog has enough distinct qualified candidates", async () => {
    const bucket = makeMemoryR2Bucket();
    const now = Date.now();
    const items = [];
    for (let i = 0; i < 72; i += 1) {
      const minutes = i % 2 === 0 ? 14 + (i % 5) : 3 + (i % 3);
      items.push({
        id: `dedup-${i}`,
        canonical_url: `https://publisher-${i}.example.com/articles/story-${i}`,
        title: `Distinct high quality public essay number ${i}`,
        summary: `Detailed reporting and analysis for essay ${i}.`,
        author_name: `Author ${i}`,
        author_slug: `author-${i}`,
        source_slug: `source-${i}`,
        source_name: `Publisher ${i}`,
        source_domain: `publisher-${i}.example.com`,
        cover_image_url: `https://publisher-${i}.example.com/cover-${i}.jpg`,
        cover_image_width: 1200,
        cover_image_height: 675,
        cover_image_probed: true,
        detected_language: "en",
        topics: [i % 3 === 0 ? "ai" : i % 3 === 1 ? "science" : "culture"],
        reading_time_minutes: minutes,
        word_count: minutes * 225,
        published_at: new Date(now - (i + 1) * 3_600_000).toISOString(),
        quality_weight: 0.95,
      });
    }
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: new Date(now).toISOString(),
      items,
    }));
    const response = await editorialOnly(
      new Request("https://api.readerpod.app/v1/discover/feed"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(response.status, 200);
    const body = await response.json();
    const seen = new Map();
    for (const section of body.sections) {
      for (const card of section.cards) {
        assert.equal(
          seen.has(card.canonical_url),
          false,
          `${card.canonical_url} duplicated in ${seen.get(card.canonical_url)} and ${section.slug}`
        );
        seen.set(card.canonical_url, section.slug);
      }
    }
  });

});

it("applies public eligibility before ranking without modifying the source catalog", async () => {
  resetDiscoverCacheForTests();
  const {readingKey} = await import("../public-reading.ts");
  const bucket = makeMemoryR2Bucket();
  const catalog = buildSyntheticSnapshot();
  const url = "https://aeon.co/essays/verified-public-article";
  catalog.items[0].canonical_url = url;
  await bucket.put("discover/catalog_v1.json", JSON.stringify(catalog));
  bucket.list = async () => ({objects:[{key:readingKey(url),uploaded:new Date()}],truncated:false});
  const env = {CONTENT_BUCKET:bucket, DISCOVER_PUBLIC_READING:"true"};
  const response = await editorialOnly(new Request("https://api.readerpod.app/v1/discover/feed"),env,{waitUntil(){}});
  const payload = await response.json();
  const cards = payload.sections.flatMap(s=>s.cards);
  assert.equal(payload.item_count,1);
  assert.deepEqual([...new Set(cards.map(c=>c.canonical_url))],[url]);
  assert.equal((await (await bucket.get("discover/catalog_v1.json")).json()).items.length,catalog.items.length);
  resetDiscoverCacheForTests();
});

// Reserve the original 12-item fixture for strict sparse-feed tests. Six distinct
// shelves of four or more cards require more than twelve canonical stories.
function buildVariedSnapshot(count = 84) {
  const original = buildSyntheticSnapshot();
  const items = Array.from({ length: count }, (_, i) => {
    if (count >= 60 && i === 0) return original.items[0];
    const domain = "journal-" + i + ".example.org";
    const item = original.items[i % original.items.length];
    return { ...item, id: "story-" + i, source_domain: domain, source_slug: "journal-" + i,
      canonical_url: "https://" + domain + "/articles/" + i,
      title: item.title + " " + i, topics: i % 3 === 0 ? ["ai"] : ["history"],
      reading_time_minutes: i % 2 ? 4 : 18 };
  });
  return { ...original, items, item_count: items.length };
}

async function syntheticFeed(snapshot, tail, extra = {}) {
  resetDiscoverCacheForTests();
  const bucket = makeMemoryR2Bucket();
  await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
  const response = await worker.fetch(
    new Request("https://api.readerpod.app/v1/discover/" + tail, extra),
    { CONTENT_BUCKET: bucket }, { waitUntil() {} }
  );
  return { status: response.status, body: await response.json() };
}

async function syntheticEditorial(snapshot, tail) {
  resetDiscoverCacheForTests();
  const bucket=makeMemoryR2Bucket();
  await bucket.put("discover/catalog_v1.json",JSON.stringify(snapshot));
  const response=await editorialOnly(new Request("https://api.readerpod.app/v1/discover/"+tail),
    {CONTENT_BUCKET:bucket},{waitUntil(){}});
  return {status:response.status,body:await response.json()};
}

describe("D-S01 • truthful selection and continuation", () => {
  it("keeps other subjects eligible at either side of the four-match cliff and explains each match", () => {
    const seed = buildVariedSnapshot(6).items;
    const options = { profile: null, preferredTopics: new Set(["ai", "ethics"]), nowMs: Date.now() };
    for (const n of [3, 4]) {
      const articles = seed.map((item, i) => ({ ...item, topics: i < n ? ["ai"] : ["history"] }));
      for (const slug of ["for_you", "topics"]) {
        const result = buildSectionItems(slug, articles, options);
        assert.equal(result.length, 6, "an affinity is not an only-this-topic filter");
        for (const row of result) {
          const matches = row.item.topics.includes("ai");
          if (!matches) assert.notEqual(row.reasonType, "topic_match");
          if (slug === "for_you" && matches) assert.match(row.reasonLabel, /ai/i);
          if (!matches) assert.doesNotMatch(row.reasonLabel, /matches|your interests|artificial intelligence/i);
          assert.doesNotMatch(row.reasonLabel, /ethics/i);
        }
      }
      const shared = buildSectionItems("top_picks", articles, options);
      const neutral = buildSectionItems("top_picks", articles, { ...options, preferredTopics: new Set() });
      assert.deepEqual(shared, neutral, "shared rank should not use an inferred profile");
    }
  });

  it("never borrows a long read for a quick shelf, a short read for a deep shelf, or an episode for either", () => {
    const seed = buildVariedSnapshot(9).items;
    const articles = seed.map((item, i) => ({ ...item, reading_time_minutes: [0, 1, 6, 7, 9, 10, 23, 4, 5][i],
      ...(i === 6 ? { content_kind: "podcast_episode" } : {}),
      ...(i === 7 ? { canonical_url: "https://www.youtube.com/watch?v=12345" } : {}),
    }));
    const opts = { nowMs: Date.now(), preferredTopics: new Set(), profile: null };
    const minutes = (slug, pool) => buildSectionItems(slug, pool, opts).map(s => s.item.reading_time_minutes).sort((a,b) => a-b);
    assert.deepEqual(minutes("five_min_reads", articles), [1, 5]);
    assert.deepEqual(minutes("deep_reads", articles), [10]);
    assert.deepEqual(minutes("deep_reads", articles.slice(0, 3)), []);
    assert.deepEqual(minutes("five_min_reads", articles.slice(5, 8)), []);
  });

  it("returns exactly the 5-Min Reads the app can display across page sizes and input orders", async () => {
    const examples = JSON.parse(readFileSync(new URL("../../../ios/Tests/DiscoverReadingTime.json", import.meta.url), "utf8"));
    for (const cards of [examples.cards, [...examples.cards].reverse()]) {
      const snapshot = buildVariedSnapshot(cards.length);
      snapshot.items = cards.map((card, index) => ({
        ...snapshot.items[index], id: card.id, content_kind: "article", reading_time_minutes: card.reading_time_minutes,
      }));
      const general = buildSectionItems("for_you", snapshot.items, {
        nowMs: Date.now(), preferredTopics: new Set(), profile: null,
      });
      assert.deepEqual(general.map(row => row.item.id).sort(), cards.map(card => card.id).sort());

      for (const limit of [1, 3, 20]) {
        const ids = [];
        let cursor = null;
        do {
          const path = "sections/five_min_reads?limit=" + limit + (cursor ? "&cursor=" + encodeURIComponent(cursor) : "");
          const page = await syntheticEditorial(snapshot, path);
          assert.equal(page.status, 200);
          assert.equal(page.body.total_count, examples.quick.length);
          assert.ok(page.body.cards.length > 0 && page.body.cards.length <= limit);
          ids.push(...page.body.cards.map(card => card.id));
          assert.ok(ids.length <= examples.quick.length, "pagination must terminate without duplicate stories");
          cursor = page.body.next_cursor;
        } while (cursor);
        assert.deepEqual(ids.sort(), [...examples.quick].sort());
      }
    }
  });

  it("keeps 5-Min Reads honest on the first feed and throughout a home scan without losing stories", async () => {
    for (const minutes of [0, 5, 6]) {
      const snapshot = buildVariedSnapshot(52);
      for (const item of snapshot.items) item.reading_time_minutes = minutes;
      const first = await syntheticEditorial(snapshot, "feed?limit_per_section=4");
      assert.equal(first.status, 200);
      const short = body => body.sections.find(section => section.slug === "five_min_reads")?.cards ?? [];
      assert.equal(short(first.body).length > 0, minutes === 5, "first feed, minutes=" + minutes);

      resetDiscoverCacheForTests();
      const bucket = makeMemoryR2Bucket();
      await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
      const ids = [];
      let cursor = "start", pages = 0, quickCount = 0;
      while (cursor) {
        assert.ok(++pages <= snapshot.items.length, "home scan must finish");
        const response = await handleDiscoverFeed(
          new Request("https://api.example/v1/discover/feed?user_id=reader-52&limit_per_section=4", {
            headers: { Authorization: "Bearer synthetic-reader", "X-ReaderPod-Discover-Scan": cursor },
          }),
          { CONTENT_BUCKET: bucket }, undefined,
          async () => Response.json({ sections: [] }, { headers: {
            "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-",
          } }),
        );
        assert.equal(response.status, 200);
        const body = await response.json();
        quickCount += short(body).length;
        ids.push(...body.sections.flatMap(section => section.cards.map(card => card.id)));
        cursor = body.home_scan?.next_cursor;
      }
      assert.ok(pages > 1);
      assert.equal(quickCount > 0, minutes === 5, "home scan, minutes=" + minutes);
      assert.deepEqual(ids.sort(), snapshot.items.map(item => item.id).sort());
    }
  });

  it("does not pad sparse shelves or resurrect a disabled article through a canonical alias", async () => {
    const snap = buildVariedSnapshot(3);
    const a = snap.items[0];
    snap.items.push({ ...a, id: "same", canonical_url: a.canonical_url + "/?utm_source=feed#read" });
    snap.item_count = 4;
    const { status, body } = await syntheticEditorial(snap, "feed?topics=ai");
    assert.equal(status, 200);
    const keys = body.sections.flatMap(s => s.cards.map(c => canonicalizeUrl(c.canonical_url)));
    assert.equal(keys.length, 3);
    assert.equal(new Set(keys).size, 3);
    const result = buildSectionItems("top_picks", snap.items, {
      nowMs: Date.now(), preferredTopics: new Set(), profile: null, excludeUrls: new Set([a.canonical_url]),
    });
    assert.equal(result.length, 2);
  });

  it("keeps the hybrid overlay, explicit dismissals and late shared shelves disjoint", () => {
    const [a,b,c,d,e] = buildVariedSnapshot(5).items;
    const shelf = (section_key, cards) => ({ section_key, cards, has_more: false });
    const alias = { ...a, canonical_url: a.canonical_url + "?utm_source=mail#same" };
    const feed = { sections: [shelf("top_picks", [a]), shelf("for_you", [b]), shelf("deep_reads", [c,d,e])] };
    const merge = cards => mergeBackendPersonalizedDiscoverFeed(feed, {
      sections: [shelf("for_you", cards), shelf("because_you_read", [c,d])],
      dismissed_article_urls: [d.canonical_url],
    });
    for (const cards of [[alias], [alias, c, d]]) {
      const selected = merge(cards).sections.flatMap(s => s.cards.map(c => canonicalizeUrl(c.canonical_url)));
      assert.deepEqual(new Set(selected), new Set([a,b,c,e].map(c => c.canonical_url)));
      assert.equal(selected.length, 4);
    }
  });

  it("defers publisher overflow instead of dropping it, and rejects stale continuations rather than replaying page one", async () => {
    const snap = buildVariedSnapshot(5);
    snap.items = snap.items.map((a, i) => ({ ...a, source_domain: "single.example.org",
      canonical_url: "https://single.example.org/articles/" + i }));
    const feed = await syntheticEditorial(snap, "feed");
    const top = feed.body.sections.find(s => s.slug === "top_picks");
    assert.equal(top.cards.length, 1);
    assert.equal(top.has_more, true);
    const path = "sections/top_picks?limit=6";
    const walk = async () => {
      const ids = [], seen = new Set();
      let cursor = "", first;
      for (let n = 0; n < 5; n += 1) {
        const page = await syntheticEditorial(snap, path + (cursor ? "&cursor=" + encodeURIComponent(cursor) : ""));
        assert.equal(page.status, 200);
        assert.equal(page.body.total_count, 5);
        assert.ok(page.body.cards.length > 0 && page.body.cards.length <= 2);
        for (const card of page.body.cards) {
          assert.ok(!seen.has(card.canonical_url));
          seen.add(card.canonical_url); ids.push(card.canonical_url);
        }
        cursor = page.body.next_cursor;
        if (n === 0) first = cursor;
        if (cursor == null) break;
      }
      assert.equal(cursor, null);
      assert.equal(ids.length, 5);
      return { ids, first };
    };
    const original = await walk();
    assert.deepEqual(await walk(), original);
    const changed = { ...snap, items: snap.items.filter(i => i.canonical_url !== original.ids[0]) };
    assert.equal((await syntheticEditorial(changed, path + "&cursor=" + encodeURIComponent(original.first))).status, 400);
    assert.equal((await syntheticEditorial(snap, path + "&cursor=1junk")).status, 400);
    for (const legacy of ["5", "2", Buffer.from(JSON.stringify({offset: 2})).toString("base64url")]) {
      const refused = await syntheticEditorial(snap, path + "&cursor=" + legacy);
      assert.equal(refused.status, 400);
      assert.equal(refused.body.code, "invalid_cursor");
      assert.equal(refused.body.cards, undefined);
    }
  });

  it("requires an explicit refresh for offsets from another generation or provider", async () => {
    const snap = buildVariedSnapshot(8);
    const auth = { headers: { Authorization: "Bearer clerk-test-token" } };
    const old = [
      "2",
      Buffer.from(JSON.stringify({offset: 2})).toString("base64url"),
      Buffer.from(JSON.stringify({offset: 2, edition: "0123456789abcdef01234567"})).toString("base64url"),
    ];
    let calls = 0;
    try {
      setClerkJwtVerifierForTests(async token=>({ok:["clerk-test-token","clerk-local-fixture"].includes(token),sub:"synthetic-reader"}));
      setContainerFetchForTests(async () => { calls++; return Response.json({cards:[]}); });
      const refused = async (slug, token, opts = auth) => {
        const result = await syntheticFeed(snap, "sections/" + slug + "?limit=2&cursor=" + token, opts);
        assert.equal(result.status, opts.headers?.Authorization ? 400 : 401);
        if (opts.headers?.Authorization) assert.equal(result.body.code, "invalid_cursor");
        assert.equal(result.body.cards, undefined);
      };
      for (const slug of ["top_picks", "for_you", "because_you_read"]) {
        for (const token of old) await refused(slug, token);
      }
      await refused("for_you", "pg.1.0123456789abcdef01234567.2", {});
      await refused("top_picks", "pg.1.0123456789abcdef01234567.2");
      await refused("because_you_read", "edge.1.0123456789abcdef01234567.2");
      assert.equal(calls, 0);
    } finally {
      setClerkJwtVerifierForTests(null); setContainerFetchForTests(null); }
  });

  it("does not turn a successful empty Django page, invalid continuation or upstream failure into unrelated stories", async () => {
    const snap = buildSyntheticSnapshot();
    const auth = { headers: { Authorization: "Bearer clerk-test-token" } };
    const cursor = "pg.1.0123456789abcdef01234567.3";
    const get = slug => syntheticFeed(snap, "sections/" + slug + "?limit=3&cursor=" + cursor, auth);
    try {
      setClerkJwtVerifierForTests(async token=>({ok:["clerk-test-token","clerk-local-fixture"].includes(token),sub:"synthetic-reader"}));
      setContainerFetchForTests(async req => privateSelectionFixture({
        section_key: new URL(req.url).pathname.split("/").at(-1),
        title: "Finished", cards: [], next_cursor: null,
      }));
      for (const slug of ["for_you", "because_you_read"]) {
        const page = await get(slug);
        assert.equal(page.status, 200);
        assert.deepEqual(page.body.cards, []);
        assert.equal(page.body.next_cursor, null);
      }
      setContainerFetchForTests(async () => Response.json({code:"invalid_cursor"}, {status:400}));
      assert.equal((await get("for_you")).status, 400);
      setContainerFetchForTests(async () => Response.json({code:"cold"}, {status:503}));
      assert.equal((await get("for_you")).status, 503);
      const unavailable = await syntheticFeed(snap, "sections/for_you?limit=3", auth);
      assert.equal(unavailable.status, 503);
      assert.equal(unavailable.body.next_cursor, undefined);
      assert.equal((await syntheticFeed(snap,"sections/for_you?limit=3")).status,401);
      const fallback = await syntheticEditorial(snap, "sections/for_you?limit=3");
      assert.equal(fallback.status, 200);
      const continuation = fallback.body.next_cursor;
      assert.ok(continuation);
      let unexpected = 0;
      setContainerFetchForTests(async () => { unexpected += 1; return Response.json({cards:[]}); });
      const resume = "sections/for_you?limit=3&cursor=" + encodeURIComponent(continuation);
      assert.equal((await syntheticFeed(snap, resume, auth)).status, 400, "do not carry a guest selection across login");
      assert.equal((await syntheticFeed(snap,resume)).status,401);
      const next = await syntheticEditorial(snap, resume);
      assert.equal(next.status, 200);
      assert.equal(unexpected, 0, "an Edge continuation stays on Edge");
      assert.ok(next.body.cards.every(c => !fallback.body.cards.some(f => c.canonical_url === f.canonical_url)));
    } finally {
      setClerkJwtVerifierForTests(null); setContainerFetchForTests(null); }
  });
});

describe("D-O02 • one terminal observation per reviewed Discover request", () => {
  const anonymousId = /^[\da-f]{8}-[\da-f]{4}-4[\da-f]{3}-[89ab][\da-f]{3}-[\da-f]{12}$/i;
  const ordinary = ["ordinary", "ordinary-guest", "ordinary-disabled",
    "ordinary-interrupted", "ordinary-cycle", "ordinary-missing", "ordinary-expired"];
  const allowed = new Set([
    "$lib", "$process_person_profile", "$geoip_disable", "schema_version", "request_kind",
    "outcome", "response_path", "response_grade", "status_class", "catalog_cache", "public_proof",
    "projection", "proof_list_attempts", "proof_list_rows", "projection_calls", "candidate_window",
    "authorized_count", "card_count", "reserve_count", "wall_ms", "duration_capped", "count_capped",
    "catalog_ms", "proof_ms", "projection_ms", "rerank_ms", "registry_ms",
  ]);
  const call = async (mode = "normal") => {
    const { createReaderPodWorker } = await import("../index.ts");
    const { reviewPostHogSink } = await import("../discover-observability.ts");
    const { PUBLISHED_READING_KEY, readingKey } = await import("../public-reading.ts");
    const tasks = [], captured = [];
    const reset = globalThis.fetch;
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildVariedSnapshot(mode === "empty" ? 0 : 12);
    snapshot.items = snapshot.items.map((item, i) => ({
      ...item, title: "PRIVATE-FIXTURE-title-" + i, author_name: "PRIVATE-FIXTURE-writer-" + i,
      content_kind: "article", jev_assessed: true, jev_assessed_at: snapshot.generated_at,
      jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
    }));
    snapshot.automated = true;
    snapshot.run_completed_at = snapshot.generated_at;
    const grant = servingFixture(snapshot.items);
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snapshot));
    if (mode === "failed-proof" || mode === "proof-timeout") {
      const get = bucket.get.bind(bucket);
      bucket.get = async key => key !== PUBLISHED_READING_KEY ? get(key) : {
        key, json:async () => { throw new DOMException("PRIVATE-FIXTURE-publication", mode === "proof-timeout" ? "TimeoutError" : "NetworkError"); },
      };
    }
    const objects = snapshot.items.map(row => ({
      key: readingKey(row.canonical_url), uploaded: new Date(Date.now() - 60_000),
    }));
    const byKey = new Map(objects.map(obj => [obj.key, obj]));
    let headIdx = 0;
    bucket.list = async () => {
      throw Error("PRIVATE-FIXTURE-home-must-not-list");
    };
    bucket.head = async key => {
      headIdx++;
      if (mode === "ordinary-interrupted" && headIdx > 3) throw Error("PRIVATE-FIXTURE-proof");
      if (mode === "ordinary-cycle") return { key: "PRIVATE-FIXTURE-wrong-key", uploaded: new Date(Date.now() - 60_000) };
      if (mode === "ordinary-missing") return { key, uploaded: "invalid-date" };
      if (mode === "ordinary-expired") return { key, uploaded: new Date(0) };
      if (mode === "failed-proof" || mode === "proof-timeout") {
        throw new DOMException("PRIVATE-FIXTURE-proof", mode === "proof-timeout" ? "TimeoutError" : "NetworkError");
      }
      return byKey.get(key) ?? null;
    };
    const env = { CONTENT_BUCKET: bucket, DISCOVER_AUTOMATIC_READING: "true", DISCOVER_PUBLIC_READING: "true" };
    Object.assign(env, grant.env);
    if (mode === "legacy" || ordinary.includes(mode)) Object.assign(env, {
      POSTHOG_PROJECT_TOKEN: "legacy-test", POSTHOG_HOST: "https://legacy.invalid",
    });
    const health = [];
    const sink = mode === "broken-sink" ? () => { throw Error("telemetry"); } :
      reviewPostHogSink(async (event, signal) => {
        captured.push(["mock-review", event]);
        if (mode === "late-sink") await barrier;
        if (mode === "lost-sink") throw Error("PRIVATE-FIXTURE-transport");
        if (mode === "rejected-sink") return new Response("PRIVATE-FIXTURE-rejected", { status: 429 });
        if (mode === "fault-sink") return new Response("PRIVATE-FIXTURE-fault", { status: 503 });
        if (mode === "timeout-sink") await new Promise((_, reject) => {
          signal.addEventListener("abort", () => reject(Error("PRIVATE-FIXTURE-abort")), { once: true });
        });
        return new Response(null, { status: 204 });
      }, code => health.push(code));
    const gateway = ordinary.includes(mode) ? worker : createReaderPodWorker(sink);
    let release;
    const barrier = new Promise(resolve => { release = resolve; });
    let outcome, body;
    try {
      resetDiscoverCacheForTests();
      setClerkJwtVerifierForTests(async () => {
        if (mode === "exception" || mode === "timeout") {
          throw new DOMException("PRIVATE-FIXTURE-error", mode === "timeout" ? "TimeoutError" : "NetworkError");
        }
        return { ok: true, sub: "PRIVATE-FIXTURE-reader" };
      });
      setContainerFetchForTests(async () => {
        if (mode === "denied") return Response.json({}, { status: 403 });
        if (mode === "unavailable") return Response.json({}, { status: 503 });
        if (mode === "upstream-timeout") return Response.json({}, { status: 504 });
        if (mode === "malformed") return Response.json({});
        const headers = { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "0" };
        return Response.json({ sections: [], ...(mode === "ordinary-disabled"
          ? { personalization_state: "personalization_disabled" } : {}) }, { headers });
      });
      globalThis.fetch = async (url, init) => {
        if (String(url).startsWith(grant.env.BACKEND_ORIGIN + "/")) return grant.verify(url, init);
        captured.push([String(url), JSON.parse(init.body)]);
        return new Response("PRIVATE-FIXTURE-legacy-error", { status: 429 });
      };
      const query = mode === "operator" ? "force_sync=1" : "refresh=1&top_reserve=1&limit_per_section=4";
      const path = mode === "health" ? "/health" : "/v1/discover/feed?" + query + "&diagnostic=PRIVATE-FIXTURE-query";
      const request = new Request("https://api.readerpod.app" + path, {
        headers: mode === "guest" || mode === "ordinary-guest" ? {} : { Authorization: "Bearer PRIVATE-FIXTURE-token" },
      });
      try {
        const response = await gateway.fetch(request, env, { waitUntil(t) { tasks.push(t); } });
        outcome = response.status;
        body = await response.json();
        if (outcome === 503) {
          assert.equal(response.headers.get("Cache-Control"), "private, no-store");
          assert.equal(response.headers.get("Vary"), "Authorization");
          assert.deepEqual(body, { code: "discover_selection_unavailable" });
        }
      } catch (err) {
        if (!["exception", "timeout"].includes(mode)) throw err;
        outcome = err.name;
      }
      if (mode === "late-sink") {
        assert.equal(outcome, 200);
        assert(tasks.length > 0, "transport is registered without blocking the response");
      }
      release();
      await Promise.allSettled(tasks);
      const terminal = captured.filter(([url]) => url === "mock-review");
      assert.equal(captured.filter(([url]) => url !== "mock-review").length, 0, "no real transport");
      const expected = ordinary.includes(mode) || ["broken-sink", "health"].includes(mode) ? 0 : 1;
      assert.equal(terminal.length, expected);
      const healthCode = {
        "lost-sink": "unreachable", "rejected-sink": "http_rejected",
        "fault-sink": "http_rejected", "timeout-sink": "timeout",
      }[mode] ?? "http_2xx";
      assert.deepEqual(health, expected ? [healthCode] : []);
      const event = terminal[0]?.[1];
      if (event) {
        assert.equal(event.event, "discover_feed_response_v1");
        assert.match(event.distinct_id, anonymousId);
        assert.equal(event.properties.$process_person_profile, false);
        assert.equal(event.properties.$geoip_disable, true);
        assert(Object.keys(event.properties).every(k => allowed.has(k)));
        assert.doesNotMatch(JSON.stringify(event), /PRIVATE-FIXTURE|https?:|articles\/|eyJ|\.example\./i);
        assert.equal(event.properties.schema_version, 1);
        if (body?.sections) {
          assert.equal(event.properties.card_count, body.sections.reduce((n, row) => n + row.cards.length, 0));
          assert.equal(event.properties.reserve_count, body.top_pick_refill?.cards.length ?? 0);
        }
      }
      return { outcome, body, fields: event?.properties, key: event?.distinct_id };
    } finally {
      release();
      globalThis.fetch = reset;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  };

  it("counts the finished payload with zero full-directory proof lists; default deployments send no new event", async () => {
    const signed = await call("legacy");
    assert.equal(signed.outcome, 200);
    assert.equal(signed.fields.authorized_count, 12);
    assert.equal(signed.fields.card_count, 11);
    assert.equal(signed.fields.projection, "merged");
    assert.equal(signed.fields.request_kind, "pull");
    assert.equal(signed.fields.public_proof, "available");
    assert.equal(signed.fields.proof_list_attempts, 0);
    assert.equal(signed.fields.proof_list_rows, 0);
    assert.equal(signed.fields.projection_calls, 1);
    assert.equal(signed.fields.candidate_window, 12);
    assert.equal(signed.fields.rerank_ms, undefined);
    assert.equal(signed.fields.outcome, "success");
    assert.equal(signed.fields.response_grade, "complete");
    for (const name of ["catalog_ms", "proof_ms", "projection_ms", "registry_ms"]) {
      assert(signed.fields[name] >= 0 && signed.fields.wall_ms >= signed.fields[name]);
    }
    const guest = await call("guest");
    assert.equal(guest.fields.projection_calls, 0);
    assert.equal(guest.fields.projection_ms, undefined);
    assert.equal(guest.outcome,401);
    assert.equal(guest.fields.card_count,undefined);
    assert.notEqual(guest.key, signed.key);
    assert.notEqual((await call("legacy")).key, signed.key);
    for (const mode of ["ordinary", "ordinary-guest", "ordinary-disabled"]) {
      const result = await call(mode);
      assert.equal(result.fields, undefined);
      assert.equal(result.outcome, mode === "ordinary-guest" ? 401 : 200);
      if (mode === "ordinary-disabled") assert.equal(result.body.personalization_state, "personalization_disabled");
    }
    assert.equal((await call("health")).fields, undefined);
  });

  it("keeps genuine empty, missing proof, early refusal, upstream error and timeout distinct", async () => {
    for (const [mode, status, outcome, grade, path] of [
      ["empty", 200, "empty", "complete", "final"],
      ["failed-proof", 503, "error", "failed", "early"],
      ["proof-timeout", 503, "timeout", "failed", "early"],
      ["operator", 401, "error", "failed", "early"],
      ["denied", 403, "error", "failed", "early"],
      ["unavailable", 503, "error", "failed", "early"],
      ["malformed", 503, "error", "failed", "early"],
      ["upstream-timeout", 503, "timeout", "failed", "early"],
      ["exception", "NetworkError", "error", "failed", "exception"],
      ["timeout", "TimeoutError", "timeout", "failed", "exception"],
    ]) {
      const result = await call(mode);
      assert.equal(result.outcome, status, mode);
      assert.equal(result.fields.outcome, outcome, mode);
      assert.equal(result.fields.response_grade, grade, mode);
      assert.equal(result.fields.response_path, path, mode);
      if (path !== "final") assert.equal(result.fields.card_count, undefined);
      if (mode === "failed-proof" || mode === "proof-timeout") {
        assert.equal(result.fields.projection_calls, 0);
        assert.equal(result.fields.authorized_count, undefined);
      }
      if (mode === "upstream-timeout") assert.equal(result.fields.projection, "timeout");
      if (mode === "operator") assert.equal(result.fields.catalog_ms, undefined);
    }
  });

  it("ignores interrupted, malformed, missing and old body metadata while displaying a valid edition", async () => {
    for (const mode of ["ordinary-missing", "ordinary-interrupted", "ordinary-cycle"]) {
      const result = await call(mode);
      assert.equal(result.outcome,200,mode);
      assert.equal(result.body.sections.flatMap(s => s.cards).length,11);
    }
    const expired = await call("ordinary-expired");
    assert.equal(expired.outcome, 200);
    assert.equal(expired.body.sections.flatMap(s => s.cards).length, 11);
    const retry = await call("ordinary");
    assert.equal(retry.outcome, 200);
    assert.equal(retry.body.sections.flatMap(s => s.cards).length, 11);
  });

  it("does not block, retry, change success or send a second terminal event on capture failure", async () => {
    for (const mode of ["late-sink", "lost-sink", "broken-sink", "rejected-sink", "fault-sink", "timeout-sink"]) {
      const result = await call(mode);
      assert.equal(result.outcome, 200);
      assert.equal(result.body.sections.reduce((n, row) => n + row.cards.length, 0), 11);
    }
  });

  it("projects only bounded allowlisted values at the actual review transport boundary", async () => {
    const { reviewPostHogSink, DiscoverResponseObservation } = await import("../discover-observability.ts");
    const sent = [], tasks = [];
    const realFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (_url, init) => {
        sent.push(JSON.parse(init.body));
        return new Response(null, { status: 204 });
      };
      const health = [];
      const sink = reviewPostHogSink(async envelope => {
        sent.push(envelope);
        return new Response(null, { status: 202 });
      }, status => health.push(status));
      const context = { waitUntil(t) { tasks.push(t); } };
      let fields;
      const observer = new DiscoverResponseObservation(record => { fields = record; }, "pull");
      observer.serialized(1, 0);
      observer.finish(context, 200);
      sink({ ...fields, wall_ms: 41, catalog_ms: 8, distinct_id: "unwanted", url: "https://example.invalid/path", title: "unwanted" }, context);
      sink({ ...fields, projection: "unwanted" }, context);
      sink({ ...fields, wall_ms: Infinity }, context);
      sink({ ...fields, proof_list_rows: -1 }, context);
      sink({ ...fields, outcome: "no-raw-reasons" }, context);
      await Promise.allSettled(tasks);
      assert.equal(sent.length, 1);
      assert.doesNotMatch(JSON.stringify(sent[0]), /unwanted|https?:|no-raw-reasons/);
      assert.match(sent[0].distinct_id, anonymousId);
      assert.deepEqual(health, ["http_2xx"]);
      sink(fields, { waitUntil() { throw Error("PRIVATE-FIXTURE"); } });
      await Promise.resolve();
      assert.equal(sent.length, 1);
      assert.deepEqual(health, ["http_2xx", "unregistered"]);
      assert.equal(sent[0].properties.wall_ms, 50);
      assert.equal(sent[0].properties.catalog_ms, 25);
    } finally {
      globalThis.fetch = realFetch;
    }
  });

  it("prefers unlinked, allowlisted Worker metrics over an ingestion transport", async () => {
    const { reviewWorkerMetricsSink, DiscoverResponseObservation } = await import("../discover-observability.ts");
    const local = [], pending = [];
    const sink = reviewWorkerMetricsSink((id, fields) => local.push([id, fields]));
    const context = { waitUntil(t) { pending.push(t); } };
    const observer = new DiscoverResponseObservation((fields, ctx) => {
      sink({ ...fields, url: "PRIVATE-FIXTURE", token: "PRIVATE-FIXTURE", distinct_id: "PRIVATE-FIXTURE" }, ctx);
    }, "pull");
    observer.serialized(0, 0);
    observer.finish(context, 200);
    observer.finish(context, 500);
    assert.equal(local.length, 1);
    assert.equal(local[0][0], "discover_feed_response_v1");
    assert.equal(local[0][1].outcome, "empty");
    assert.equal(pending.length, 0);
    assert.doesNotMatch(JSON.stringify(local), /PRIVATE-FIXTURE|distinct_id|process_person|geoip|token|url/i);
  });

  it("bounds monotonic wall time and counts, never fabricates a CPU measurement or two terminal states", async () => {
    const { DiscoverResponseObservation } = await import("../discover-observability.ts");
    const events = [];
    let now = 100;
    const a = new DiscoverResponseObservation(fields => events.push(fields), "pull", () => now);
    await a.time("catalog", async () => { now = 140; });
    await a.time("proof", async () => { now = 102; });
    a.listStarted();
    a.listed(300_000);
    a.serialized(7, 2);
    now = 221_000;
    a.finish({}, 200);
    a.finish({}, 503);
    assert.equal(events.length, 1);
    assert.equal(events[0].wall_ms, 120_000);
    assert.equal(events[0].duration_capped, true);
    assert.equal(events[0].catalog_ms, 40);
    assert.equal(events[0].proof_ms, 0);
    assert.equal(events[0].proof_list_rows, 100_000);
    assert.equal(events[0].count_capped, true);
    assert(!Object.keys(events[0]).some(k => /cpu|sort/i.test(k)));
  });
});

function privateSelectionFixture(payload) {
  return Response.json(payload, {headers: {"X-ReaderPod-Discover-Policy": "completed-v3"}});
}

describe("D-A16 • honest personal pagination", () => {
  it("tracks actual public projection, not upstream count or raw page length", async () => {
    const snap = buildVariedSnapshot(12);
    const path = "sections/for_you?limit=4";
    const auth = {headers:{ Authorization:"Bearer clerk-local-fixture" }};
    const token = "pg.1.0123456789abcdef01234567.4";
    const older = "pg.1.0123456789abcdef01234567.2";
    const rows = snap.items.slice(0, 4);
    for (const item of rows) item.jev_assessed_at = new Date(Date.now() - 15 * 86400_000).toISOString();
    const page = (body, cursor="") => {
      setContainerFetchForTests(async () => privateSelectionFixture(body));
      return syntheticFeed(snap, path + (cursor ? "&cursor=" + cursor : ""), auth);
    };
    try {
      setClerkJwtVerifierForTests(async token=>({ok:["clerk-test-token","clerk-local-fixture"].includes(token),sub:"synthetic-reader"}));
      const base = {total_count:12,has_more:true,cards:rows};
      const start = await page({...base,next_cursor:token});
      assert.equal(start.status, 200);
      assert.equal(start.body.cards.length, 0);
      assert.equal(start.body.next_cursor, token);
      assert.equal(start.body.continuation_state, "scan");
      assert.equal(start.body.has_more, undefined);
      assert.equal(start.body.total_count, undefined);
      const done = {...base, cards:snap.items.slice(4,7),next_cursor:null};
      const last = await page(done, token);
      assert.equal(last.body.cards.length, 3);
      assert.equal(last.body.continuation_state, "end");
      assert.equal(last.body.has_more, false);
      assert.equal(last.body.total_count, undefined);
      assert.equal((await page(done)).body.total_count, 3);
      for (const invalid of [undefined, older, token]) {
        const refused = await page({...base,next_cursor:invalid},token);
        assert.equal(refused.status, 503);
        assert.equal(refused.body.next_cursor, undefined);
      }
    } finally {
      setClerkJwtVerifierForTests(null); setContainerFetchForTests(null); }
  });
});

describe("D-A15 • private completion stays effective beyond Home and Top Picks", () => {
  const policy = "X-ReaderPod-Discover-Policy";
  const sealed = { [policy]: "completed-v3" };
  const window = "X-ReaderPod-Discover-Window";
  const completed = "X-ReaderPod-Discover-Completed-V3";
  const signed = { headers: { Authorization: "Bearer clerk-local-fixture", ...sealed,
    "X-ReaderPod-Discover-Projection-Version": "2", "X-ReaderPod-Discover-Completed": "-", [completed]: "-" } };
  const verify = async token => token === "clerk-local-fixture"
    ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" };

  for (const slug of ["deep_reads", "five_min_reads", "rising", "topics"]) {
    it("checks a private bounded window for " + slug + " and never degrades to unchecked", async () => {
      const snap = buildVariedSnapshot(95);
      const path = "sections/" + slug + "?limit=4";
      const lookup = () => syntheticFeed(snap, path, signed);
      let requests = 0, mode = "all";
      try {
        setClerkJwtVerifierForTests(verify);
        setContainerFetchForTests(async req => {
          requests++;
          assert.equal(req.headers.has(policy), false);
          assert.equal(req.headers.has(completed), false);
          assert.equal(req.headers.has("X-ReaderPod-Discover-Completed"), false);
          assert.equal(req.headers.get("X-ReaderPod-Discover-Projection-Version"), "3");
          assert.equal(new URL(req.url).pathname, "/v1/discover/sections/top_picks");
          assert.equal(new URL(req.url).search, "");
          assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"), "completed");
          const cohort = req.headers.get(window).split(",");
          assert.ok(cohort.length > 0 && cohort.length <= 96);
          if (mode === "down") return new Response(null, { status: 503 });
          if (mode === "old") return Response.json({ cards: [] });
          if (mode === "denied") return new Response(null, { status: 403 });
          if (mode === "legacy") return new Response(null, { status: 204, headers: { [policy]: "completed-v2", "X-ReaderPod-Discover-Completed": "-" } });
          if (mode === "oldPolicy") return new Response(null, { status: 204, headers: { [policy]: "completed-v2", [completed]: "-" } });
          if (mode === "oldOrdinals") return new Response(null, { status: 204, headers: { ...sealed, "X-ReaderPod-Discover-Completed": "-" } });
          return new Response(null, { status: 204, headers: {
            "X-ReaderPod-Discover-Policy": "completed-v3", [completed]: mode === "all" ? cohort.map((_, i) => i).join(",") : "-",
          } });
        });
        const result = await lookup();
        assert.equal(requests, 1);
        assert.equal(result.status, 200);
        assert.deepEqual(result.body.cards, []);
        assert.equal(result.body.total_count, 0);
        assert.equal(result.body.continuation_state, "end");
        assert.equal(result.body.next_cursor, null);
        mode = "none";
        const unseen = await lookup();
        assert.equal(unseen.status, 200);
        assert.ok(unseen.body.cards.length > 0);
        assert.equal(requests, 2);
        const guest = await syntheticFeed(snap, path);
        assert.equal(guest.status, 401);
        assert.equal(requests, 2, "guest does not query the reading account");
        for (const [state, status] of [["down",503], ["old",503], ["legacy",503], ["oldPolicy",503], ["oldOrdinals",503], ["denied",403]]) {
          mode = state;
          const failed = await lookup();
          assert.equal(failed.status, status);
          assert.equal(failed.body.cards, undefined);
          assert.equal(failed.body.next_cursor, undefined);
        }
      } finally {
        setClerkJwtVerifierForTests(null);
        setContainerFetchForTests(null);
      }
    });
  }

  for (const path of ["sections/for_you?limit=4", "sections/because_you_read?limit=4", "related?topics=ai&limit=4"]) {
    it("refuses first-page fallback and old " + path + " even when a legacy 200 looks healthy", async () => {
      const snap = buildVariedSnapshot(10);
      const cards = snap.items.slice(0, 2);
      const lookup = () => syntheticFeed(snap, path, signed);
      try {
        setClerkJwtVerifierForTests(verify);
        for (const [status, headers, expected] of [
          [503, {}, 503], [401, {}, 401], [403, {}, 403], [200, {}, 503],
          [200, { [policy]: "not-supported" }, 503], [200, { [policy]: "completed-v1" }, 503],
          [200, sealed, 200],
        ]) {
          setContainerFetchForTests(async req => {
            assert.equal(req.headers.has(policy), false);
            return Response.json({cards,...(path.startsWith("sections/") ? {next_cursor:null} : {})}, {status,headers});
          });
          const page = await lookup();
          assert.equal(page.status, expected);
          assert.equal(page.body.cards?.length, expected === 200 ? 2 : undefined);
          assert.equal(page.body.next_cursor, expected === 200 && path.startsWith("sections/") ? null : undefined);
        }
        setContainerFetchForTests(async () => Response.json({wrong:true}, {headers:sealed}));
        assert.equal((await lookup()).status, 503);
        if (path.startsWith("sections/")) {
          setContainerFetchForTests(async () =>
            Response.json({cards,next_cursor:"eyJvZmZzZXQiOjJ9"}, {headers:sealed}));
          assert.equal((await lookup()).status, 503, "do not issue a cursor this Worker cannot resume");
        }
        setContainerFetchForTests(null);
        assert.equal((await lookup()).status, 503, "no binding is not anonymous success");
      } finally {
        setClerkJwtVerifierForTests(null);
        setContainerFetchForTests(null);
      }
    });
  }

  it("keeps guest controls separate, binds filter to continuation and reaches a late unread item", async () => {
    const snap = buildVariedSnapshot(213);
    const path = "sections/topics?limit=4";
    const get = (cursor, auth = signed, more = "") =>
      syntheticFeed(snap, path + "&cursor=" + encodeURIComponent(cursor) + more, auth);
    const seen = [];
    let mask = false;
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => {
        const keys = req.headers.get(window).split(",");
        seen.push(keys);
        const done = mask ? keys.map((_,i) => i).filter(i => keys.length === 96 || i > 0) : [];
        return new Response(null,{status:204,headers:{"X-ReaderPod-Discover-Policy": "completed-v3", [completed]:done.join(",") || "-"}});
      });
      const first = await get("0");
      const guest = await get("0", {});
      assert.ok(first.body.next_cursor);
      assert.equal(guest.status,401);
      assert.equal(guest.body.next_cursor,undefined);
      assert.equal((await get(first.body.next_cursor, {})).status, 401);
      assert.equal((await get(first.body.next_cursor, signed, "&topics=ai")).status, 400);
      assert.equal((await get(first.body.next_cursor, signed, "&preferred_lang=zh")).status, 400);
      assert.equal((await get(first.body.next_cursor)).status, 200);
      seen.length = 0;
      mask = true;
      let cursor = "0";
      for (const count of [96, 96, 21]) {
        const page = await get(cursor);
        assert.equal(page.status, 200);
        assert.equal(page.body.cards.length, count === 21 ? 1 : 0);
        assert.equal(page.body.continuation_state, count === 21 ? "end" : "scan");
        assert.equal(page.body.total_count, undefined);
        assert.equal(seen.at(-1).length, count);
        cursor = page.body.next_cursor;
      }
      assert.equal(cursor, null);
      assert.equal(seen.length, 3);
      assert.equal(new Set(seen.flat()).size, 213);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("never converts unavailable publication proof to empty, stale cursor or a successful advancement", async () => {
    const { PUBLISHED_READING_KEY } = await import("../public-reading.ts");
    const snap = buildVariedSnapshot(32);
    snap.automated = true;
    // Make one exact nominated article genuinely eligible for a keyed proof read.
    snap.items[0].content_kind = "article";
    const headCalls = [];
    const bucket = makeMemoryR2Bucket();
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snap));
    const get = bucket.get.bind(bucket);
    bucket.get = async key => {
      if (key === PUBLISHED_READING_KEY) throw new Error("synthetic publication outage");
      return get(key);
    };
    bucket.list = async () => { throw new Error("synthetic"); };
    bucket.head = async key => {
      headCalls.push(key);
      throw new Error("synthetic");
    };
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async () => Response.json({cards:snap.items.slice(0,4),
        next_cursor:"pg.1.0123456789abcdef01234567.4"}, {headers:sealed}));
      for (const path of ["sections/top_picks", "sections/top_picks?cursor=edge.1.0123456789abcdef01234567.4",
        "sections/deep_reads", "sections/for_you", "related?topics=ai"]) {
        headCalls.length = 0;
        resetDiscoverCacheForTests();
        const response = await worker.fetch(new Request("https://api.readerpod.app/v1/discover/" + path, signed),
          {CONTENT_BUCKET:bucket, DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true"}, {waitUntil(){}});
        assert.equal(response.status, 503, path);
        assert.deepEqual(headCalls,[],path);
        assert.equal(response.headers.get("Cache-Control"), "private, no-store");
        assert.equal(response.headers.has(policy), false);
        const error = await response.json();
        assert.equal(error.cards, undefined);
        assert.equal(error.next_cursor, undefined);
      }
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });
});

describe("D-A14 • signed-in home cohort membership", () => {
  const scan = "X-ReaderPod-Discover-Scan";
  const field = "X-ReaderPod-Discover-Window";
  const receipt = "X-ReaderPod-Discover-Completed-V3";
  const headers = { Authorization: "Bearer clerk-local-fixture" };
  const verify = async token => token === "clerk-local-fixture"
    ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" };
  const path = "feed?limit_per_section=4&top_reserve=1";
  const cards = response => response.body.sections.flatMap(s => s.cards);

  for (const count of [95, 96, 97, 213]) {
    it("never promotes the first unchecked of " + count + " completed articles", async () => {
      const { readingDigest } = await import("../public-reading.ts");
      const snap = buildVariedSnapshot(count);
      const done = new Set(snap.items.map(item => readingDigest(canonicalizeUrl(item.canonical_url))));
      const lookedUp = [];
      let calls = 0;
      try {
        setClerkJwtVerifierForTests(verify);
        setContainerFetchForTests(async req => {
          calls++;
          assert.equal(req.headers.has(scan), false);
          const keys = req.headers.get(field).split(",");
          assert.ok(keys.length <= 96 && keys.every(k => done.has(k)));
          lookedUp.push(...keys);
          // Even an out-of-window remote duplicate must not re-enter a later or earlier rail.
          return Response.json({ sections: [{ section_key: "for_you", cards: [
            snap.items[0], snap.items.at(-1),
          ] }] }, { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [receipt]: keys.map((_, i) => i).join(",") } });
        });
        const guest = await syntheticFeed(snap, path);
        assert.equal(guest.status, 401);
        assert.equal(guest.body.home_scan, undefined);
        assert.equal(calls, 0);
        let token = "start";
        for (let i = 0; i < Math.ceil(count / 96); i++) {
          const r = await syntheticFeed(snap, path, { headers: { ...headers, [scan]: token } });
          assert.equal(r.status, 200);
          assert.equal(calls, i + 1, "one existing private projection per request");
          assert.equal(cards(r).length, 0);
          assert.deepEqual(r.body.top_pick_refill, { order: [], cards: [] });
          assert.equal(r.body.item_count, count);
          assert.equal(r.body.home_scan.state, lookedUp.length < count ? "more" : "end");
          token = r.body.home_scan.next_cursor;
          if (lookedUp.length < count) assert.match(token, /^home\.1\.[0-9a-f]{24}\.[1-9][0-9]*$/);
          else assert.equal(token, null);
          assert.ok(!JSON.stringify(r.body).includes("user_fixture"));
        }
        assert.equal(lookedUp.length, count);
        assert.deepEqual(new Set(lookedUp), done);
        const oldClient = await syntheticFeed(snap, path, { headers });
        assert.equal(oldClient.status, count > 96 ? 503 : 200);
        if (count > 96) assert.deepEqual(oldClient.body, { code: "discover_selection_unavailable" });
      } finally {
        setClerkJwtVerifierForTests(null);
        setContainerFetchForTests(null);
      }
    });
  }

  it("reaches sparse later work once; rejects new editions, withdrawals and changed preferences", async () => {
    const { readingDigest } = await import("../public-reading.ts");
    const snap = buildVariedSnapshot(213);
    const windows = [];
    let disabled = false;
    const visit = (token, edition = snap, url = path) =>
      syntheticFeed(edition, url, { headers: { ...headers, [scan]: token } });
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => {
        const keys = req.headers.get(field).split(",");
        windows.push(keys);
        const completed = keys.flatMap((_, i) => i === keys.length - 1 ? [] : [i]);
        return Response.json({ sections: [], personalization_state: disabled ? "personalization_disabled" : "personalized" },
          { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [receipt]: completed.join(",") || "-" } });
      });
      const first = await visit("start");
      const firstCursor = first.body.home_scan.next_cursor;
      const second = await visit(firstCursor);
      const third = await visit(second.body.home_scan.next_cursor);
      assert.deepEqual(windows.map(x => x.length), [96, 96, 21]);
      assert.equal(new Set(windows.flat()).size, 213);
      for (const [i, r] of [first, second, third].entries()) {
        assert.equal(r.status, 200);
        assert.deepEqual(cards(r).map(c => readingDigest(canonicalizeUrl(c.canonical_url))), [windows[i].at(-1)]);
      }
      assert.equal(third.body.home_scan.next_cursor, null);
      assert.equal((await visit(firstCursor, snap, path + "&topics=ai")).status, 400);
      assert.equal((await visit(firstCursor, snap, path + "&preferred_lang=zh-Hans")).status, 400);
      assert.equal((await visit(firstCursor, snap, path.replace("limit_per_section=4","limit_per_section=5"))).status, 400);
      assert.equal((await visit(firstCursor, snap, path + "&refresh=1")).status, 400);
      assert.equal((await visit(firstCursor, { ...snap, generated_at: new Date(Date.now() - 1000).toISOString() })).status, 400);
      assert.equal((await visit(firstCursor, { ...snap, items: snap.items.slice(1) })).status, 400);
      assert.equal((await visit(firstCursor.replace(/\.96$/, ".192"))).status, 400);
      assert.equal((await visit("0")).status, 400);
      disabled = true;
      assert.equal((await visit(firstCursor)).status, 400);
      const guest = await syntheticFeed(snap, path, { headers: { [scan]: firstCursor } });
      assert.equal(guest.status, 401);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });
});

describe("D-A08 • signed-in Top Picks continuation", () => {
  const auth = { headers: { Authorization: "Bearer clerk-local-fixture" } };
  const path = "sections/top_picks?limit=17";
  const field = "X-ReaderPod-Discover-Window";
  const receipt = "X-ReaderPod-Discover-Completed-V3";
  const answer = value => new Response(null, { status: 204, headers: value === null ? {} : { "X-ReaderPod-Discover-Policy": "completed-v3", [receipt]: value } });
  const verify = async token => token === "clerk-local-fixture"
    ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" };

  it("continues through two fully completed windows and reaches every unread item only once", async () => {
    const { readingDigest } = await import("../public-reading.ts");
    const snap = buildVariedSnapshot(213);
    const expected = new Set(snap.items.map(i => readingDigest(canonicalizeUrl(i.canonical_url))));
    const windows = new Map();
    let read = new Set();
    let calls = 0;
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => {
        const proof=existingOwnerReceipt(req,auth.headers.Authorization);
        if (proof) return proof;
        calls++;
        assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"), "completed");
        assert.equal(req.headers.has(receipt), false);
        assert.equal(new URL(req.url).search, "");
        const keys = req.headers.get(field).split(",");
        assert(keys.length > 0 && keys.length <= 96 && keys.every(k => expected.has(k)));
        assert.equal(new Set(keys).size, keys.length);
        windows.set(keys.join(), keys);
        return answer(keys.flatMap((key, i) => read.has(key) ? [i] : []).join(",") || "-");
      });
      const guest = await syntheticFeed(snap, path);
      assert.equal(calls, 0);
      assert.equal(guest.status, 401);
      assert.equal(guest.body.cards, undefined);
      const walk = async () => {
        const pages = [];
        const found = [];
        let next = "";
        do {
          assert(pages.length < 18);
          const before = calls;
          const r = await syntheticFeed(snap, path + (next ? "&cursor=" + next : ""), auth);
          assert.equal(r.status, 200);
          assert.equal(calls - before, 1);
          const { cards, next_cursor, continuation_state, total_count, has_more } = r.body;
          assert.equal(total_count, undefined);
          assert.equal(has_more, continuation_state === "scan" ? undefined : continuation_state === "ready");
          assert.equal(next_cursor === null, continuation_state === "end");
          assert.notEqual(next_cursor, next);
          next = next_cursor;
          found.push(...cards.map(c => readingDigest(canonicalizeUrl(c.canonical_url))));
          pages.push([cards.length, continuation_state]);
        } while (next);
        assert.equal(new Set(found).size, found.length);
        assert.deepEqual(new Set(found), new Set([...expected].filter(key => !read.has(key))));
        return pages;
      };
      await walk();
      const order = [...windows.values()].flat();
      assert.equal(order.length, 213);
      read = new Set(order.slice(0, 192));
      assert.deepEqual(await walk(), [[0, "scan"], [0, "scan"], [17, "ready"], [4, "end"]]);
      read = new Set([...order.slice(0, 95), ...order.slice(96, 160), order[191], order[192]]);
      assert.equal((await walk())[0][0], 1);
      read = new Set(order);
      assert.deepEqual(await walk(), [[0, "scan"], [0, "scan"], [0, "end"]]);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });

  it("rechecks completion on continuation and never replaces a failed private check with a public page", async () => {
    const snap = buildVariedSnapshot(25);
    const get = (cursor = "") => syntheticFeed(snap, path + (cursor ? "&cursor=" + cursor : ""), auth);
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => existingOwnerReceipt(req,auth.headers.Authorization) ?? answer("-"));
      const initial = await get();
      assert.equal(initial.body.total_count, 25);
      const token = initial.body.next_cursor;
      const initialSecond = await get(token);
      assert.equal(initialSecond.body.cards.length, 8);
      setContainerFetchForTests(async req => existingOwnerReceipt(req,auth.headers.Authorization) ?? answer("0"));
      assert.equal((await get(token)).status, 400);
      const fresh = await get();
      assert.equal(fresh.body.total_count, 24);
      assert.equal(fresh.body.cards[0].canonical_url, initial.body.cards[1].canonical_url);
      for (const issue of [401, 403, 503, 200, null, "", "oops", "99", "0,0", "1,0"]) {
        setContainerFetchForTests(async req => existingOwnerReceipt(req,auth.headers.Authorization) ?? (typeof issue === "number"
          ? Response.json({ detail: "unknown" }, { status: issue }) : answer(issue)));
        const r = await get();
        assert.equal(r.status, issue === 401 || issue === 403 ? issue : 503);
        assert.deepEqual(Object.keys(r.body), ["code"]);
      }
      setContainerFetchForTests(null);
      assert.equal((await get()).status, 503);
      const refused = await syntheticFeed(snap, path, { headers: { Authorization: "Bearer invalid-token" } });
      assert.equal(refused.status, 401);
      assert.equal(refused.body.cards, undefined);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });
});

describe("D-R02 • private refresh", () => {
  const windowHeader = "X-ReaderPod-Discover-Window";
  const completedHeader = "X-ReaderPod-Discover-Completed-V3";
  async function refresh(snapshot, projection, suffix = "") {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
    let calls = 0;
    const requests = [];
    try {
      setClerkJwtVerifierForTests(async token =>
        token === "clerk-local-fixture" ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" });
      setContainerFetchForTests(async request => {
        calls++;
        requests.push(request);
        return projection(request);
      });
      const response = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=4&topics=ai" + suffix,
          { headers: { Authorization: "Bearer clerk-local-fixture" } }),
        { CONTENT_BUCKET: bucket }, { waitUntil() {} }
      );
      assert.equal(calls, 1, "no second library request");
      assert.equal(response.headers.has(windowHeader), false);
      assert.equal(response.headers.has(completedHeader), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Completed"), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Policy"), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Projection-Version"), false);
      assert.equal(requests[0].headers.get("X-ReaderPod-Discover-Projection-Version"), "3");
      return { response, request: requests[0], payload: await response.json() };
    } finally {
      setContainerFetchForTests(null);
      setClerkJwtVerifierForTests(null);
    }
  }

  it("keeps a refused session distinct from successful recommendations", async () => {
    for (const status of [401, 403]) {
      const { response, payload } = await refresh(buildVariedSnapshot(), () =>
        Response.json({ detail: "fixture diagnostic" }, { status }));
      assert.equal(response.status, status);
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      assert.equal(payload.sections, undefined);
      assert.ok(!JSON.stringify(payload).includes("fixture diagnostic"));
    }
  });

  it("keeps shared recommendations, but no inferred rail or explanations, when opt-out is authoritative", async () => {
    const { payload } = await refresh(buildVariedSnapshot(), () =>
      Response.json({ personalization_state: "personalization_disabled", sections: [] },
        { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [completedHeader]: "-" } }));
    assert.equal(payload.personalization_state, "personalization_disabled");
    assert.ok(payload.sections.some(s => s.slug === "top_picks" && s.cards.length));
    assert.ok(!payload.sections.some(s => ["for_you", "because_you_read"].includes(s.slug)));
    assert.ok(!payload.sections.flatMap(s => s.cards).some(c => c.reason?.reason_type === "topic_match"));
  });

  it("rejects cross-generation and unpaired completion receipts, even with valid ordinals", async () => {
    const policy = "X-ReaderPod-Discover-Policy";
    const old = "X-ReaderPod-Discover-Completed";
    for (const headers of [
      { [old]: "-", [policy]: "completed-v2" },
      { [completedHeader]: "-" },
      { [completedHeader]: "-", [policy]: "completed-v2" },
      { [old]: "-", [policy]: "completed-v3" },
    ]) {
      const { response, payload } = await refresh(buildVariedSnapshot(2), () =>
        Response.json({ personalization_state: "personalized", sections: [] }, { headers }));
      assert.equal(response.status, 503);
      assert.deepEqual(payload, { code: "discover_selection_unavailable" });
    }
  });

  it("refuses unconfirmed, stale-version or inconsistent home receipts without reviving read stories", async () => {
    for (const receipt of [undefined, "", "0,0", "-1", "1,0", "01", "2", "0,3", "1,", "9".repeat(288)]) {
      const headers = receipt === undefined ? {} : { "X-ReaderPod-Discover-Policy": "completed-v3", [completedHeader]: receipt };
      const { response, payload } = await refresh(buildVariedSnapshot(2), () =>
        Response.json({ personalization_state: "personalized", sections: [] }, { headers }));
      assert.equal(response.status, 503);
      assert.deepEqual(payload, { code: "discover_selection_unavailable" });
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      assert.equal(response.headers.get("Vary"), "Authorization");
    }
  });

  it("uses public shortlist completion before diversity, not open or raw history; no receipt leaves the request", async () => {
    const { readingDigest } = await import("../public-reading.ts");
    const snapshot = buildVariedSnapshot(2);
    const [a, b] = snapshot.items;
    b.source_domain = a.source_domain;
    b.canonical_url = "https://" + a.source_domain + "/articles/other";
    const duplicate = { ...a, id: "duplicate", canonical_url: a.canonical_url + "/?utm_source=feed#again" };
    snapshot.items.push(duplicate);
    snapshot.item_count = 3;
    const digest = readingDigest(canonicalizeUrl(a.canonical_url));
    for (const suffix of ["", "&refresh=1"]) {
      const { response, request, payload } = await refresh(snapshot, req => {
        const hashes = (req.headers.get(windowHeader) || "").split(",");
        const index = hashes.indexOf(digest);
        return Response.json({
          personalization_state: "personalized",
          sections: [{ section_key: "for_you", cards: [a, duplicate] }],
        }, { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [completedHeader]: String(index) } });
      }, suffix);
      assert.equal(response.status, 200);
      const sent = request.headers.get(windowHeader);
      assert.ok(sent && sent.split(",").length === 2);
      assert.ok(sent.split(",").every(v => /^[0-9a-f]{64}$/.test(v)));
      assert.equal(request.headers.has("X-Worker-Secret"), false);
      assert.equal(request.headers.has("X-ReaderPod-Api-User-Id"), false);
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      const cards = payload.sections.flatMap(s => s.cards);
      assert.deepEqual(cards.map(c => c.canonical_url), [b.canonical_url]);
      assert.equal(payload.sections[0].slug, "top_picks");
      assert.ok(!JSON.stringify(payload).includes(digest));
      assert.ok(!JSON.stringify(payload).includes("completed"));
      assert.ok(!JSON.stringify(payload).includes(a.canonical_url));
    }
  });

  it("refills locally completed Top Picks from pre-cap alternatives without duplicating card payloads", async () => {
    const snapshot = buildVariedSnapshot(24);
    snapshot.items.forEach((item, index) => {
      item.source_domain = "weekly.example.org";
      item.canonical_url = "https://weekly.example.org/work-" + index;
    });
    const project = () => Response.json({ personalization_state: "personalized", sections: [] },
      { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [completedHeader]: "-" } });
    const normal = (await refresh(snapshot, project)).payload;
    assert.ok(!("top_pick_refill" in normal));
    const { payload } = await refresh(snapshot, project, "&top_reserve=1");
    const picks = payload.sections.find(s => s.slug === "top_picks").cards;
    assert.equal(picks.length, 1);
    const { order, cards } = payload.top_pick_refill;
    assert.equal(order.length, 8);
    assert.equal(new Set(order).size, 8);
    assert.ok(!order.includes(picks[0].canonical_url));
    const visible = payload.sections.flatMap(s => s.cards);
    const all = [...visible, ...cards].map(c => c.canonical_url);
    assert.equal(new Set(all).size, all.length);
    assert.ok(order.every(url => all.includes(url)));
    assert.ok(order.some(url => visible.some(c => c.canonical_url === url)));
  });

  it("bounds the private intersection and requires a real negative receipt", async () => {
    const { payload, request } = await refresh(buildVariedSnapshot(160), () =>
      Response.json({ personalization_state: "cold_start_new_user", sections: [] },
        { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", [completedHeader]: "-" } }));
    assert.equal(request.headers.get(windowHeader)?.split(",").length, 96);
    assert.ok(payload.sections[0].cards.length > 0);
    assert.ok(!JSON.stringify(payload).includes("read_window"));
  });
});

describe("D-A02 • review is not a user-specific threshold", () => {
  function reviewCases(count = 10) {
    const snap = buildVariedSnapshot(count + 1);
    snap.items = snap.items.map((item, i) => ({
      ...item,
      content_kind: "article",
      topics: ["ai"],
      author_name: "Writer " + i,
      author_slug: "writer-" + i,
      jev_assessed: i < count,
      jev_triage_action: i < count ? "pass" : "unassessed",
      jev_content_format: "standalone_essay_or_report",
    }));
    return snap;
  }

  async function reviewResult(snap, hide, path, extras = {}, reply, guest = false) {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snap));
    const reset = globalThis.fetch;
    const grant = extras.DISCOVER_AUTOMATIC_READING === "true" ? servingFixture(snap.items) : null;
    if (extras.DISCOVER_AUTOMATIC_READING === "true") {
      const { readingKey, PUBLISHED_READING_KEY, READING_TTL } = await import("../public-reading.ts");
      await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snap));
      const bodyProof = snap.items.map((row, i) => ({
        key: readingKey(row.canonical_url),
        uploaded: new Date(Date.now() - (i === 1 ? READING_TTL + 3600_000 : 3600_000)),
      }));
      bucket.list = async () => ({ truncated: false, objects: bodyProof });
      bucket.head = async key => bodyProof.find(proof => proof.key === key) ?? null;
    }
    if (hide) {
      await bucket.put("discover/signals/user_fixture.json", JSON.stringify({
        user_id: "user_fixture",
        dismissed_urls: [snap.items[0].canonical_url],
        saved_urls: [],
        topic_weights: {},
        source_weights: {},
        author_weights: {},
        event_count: 1,
        recent_signals: [],
      }));
    }
    let calls = 0;
    try {
      if (grant) globalThis.fetch = grant.verify;
      setClerkJwtVerifierForTests(async token =>
        token === "clerk-local-fixture" ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async request => {
        calls++;
        if (!reply && path.startsWith("feed")) {
          return Response.json({ sections: [] }, { headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } });
        }
        if (!reply && request.headers.get("X-ReaderPod-Discover-Projection") === "completed") {
          return new Response(null, { status: 204, headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } });
        }
        return reply ? reply(request) : Response.json({}, { status: 503 });
      });
      const response = await (guest ? editorialOnly : worker.fetch.bind(worker))(
        new Request("https://api.readerpod.app/v1/discover/" + path, {
          headers: guest ? {} : { Authorization: "Bearer clerk-local-fixture" },
        }),
        { CONTENT_BUCKET: bucket, ...extras, ...grant?.env },
        { waitUntil() {} }
      );
      const body = await response.json();
      const cards = body.sections?.flatMap(s => s.cards) ?? body.cards ?? [];
      const urls = new Set(cards.map(c => c.canonical_url));
      return {
        status: response.status,
        calls,
        visible: cards.length,
        pending: urls.has(snap.items.at(-1).canonical_url),
        first: urls.has(snap.items[0].canonical_url),
        distinct: urls.size,
        total: body.total_count ?? body.item_count,
      };
    } finally {
      globalThis.fetch = reset;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  }

  for (const count of [10, 9, 3, 0]) {
    it("screens before reader exclusions even with " + count + " approvals", async () => {
      const snap = reviewCases(count);
      for (const hide of count > 0 ? [false, true] : [false]) {
        const desired = count - Number(hide);
        const expected = snap.items.slice(Number(hide), count).map(row => row.canonical_url).sort();
        const picked = buildSectionItems("top_picks", snap.items, {
          nowMs: Date.now(),
          preferredTopics: new Set(),
          profile: null,
          excludeUrls: hide ? new Set([snap.items[0].canonical_url]) : new Set(),
        });
        assert.deepEqual(picked.map(row => row.item.canonical_url).sort(), expected);
        for (const path of [
          "feed?limit_per_section=15", "sections/top_picks?limit=20",
          "sections/for_you?limit=20", "related?topics=ai&limit=20",
        ]) {
          const signedProjection = path.startsWith("sections/for_you") || path.startsWith("related");
          const result = await reviewResult(snap, hide, path, {}, signedProjection
            ? () => privateSelectionFixture({cards: snap.items, next_cursor:null}) : undefined);
          assert.equal(result.status, 200, path);
          if (signedProjection || path.startsWith("feed") || (path.startsWith("sections/top_picks") && desired > 0)) {
            const unavailable = await reviewResult(snap, hide, path, {}, () => Response.json({}, { status: 503 }));
            assert.equal(unavailable.status, 503);
            assert.equal(unavailable.visible, 0);
            assert.equal(unavailable.pending, false);
          }
          assert.equal(result.calls, path.startsWith("sections/top_picks") && !desired ? 0 : 1, path);
          assert.equal(result.pending, false, path);
          assert.equal(result.distinct, desired, path);
          assert.equal(result.first, !hide && count > 0, path);
          if (path.startsWith("feed")) assert.equal(result.total, count, "same global count");
          if (path.startsWith("sections")) assert.equal(result.total, desired, "reachable personal count");
        }
      }
    });
  }

  it("does not revive a disputed canonical URL through a second alias or an unresolved anchor", async () => {
    const snap = reviewCases(2);
    snap.items[2].canonical_url = snap.items[0].canonical_url + "?utm_source=alias#old";
    const anchor = encodeURIComponent(snap.items[0].canonical_url);
    for (const path of ["feed", "sections/top_picks", "related?topics=ai"]) {
      const result = await reviewResult(snap, false, path, {}, undefined, path.startsWith("related"));
      assert.equal(result.status, 200);
      assert.equal(result.first, false);
      assert.equal(result.visible, 1);
    }
    const related = await reviewResult(snap, false, "related?url=" + anchor, {}, undefined, true);
    assert.equal(related.visible, 0);
  });

  it("does not describe an unrelated fallback as a related recommendation", async () => {
    const result=await reviewResult(reviewCases(2),false,"related?topics=archeomycology&limit=20",{},undefined,true);
    assert.equal(result.status,200);
    assert.equal(result.distinct,0);
  });

  it("honors a successful empty related result and refusal while preserving old approved articles", async () => {
    const snapshot = reviewCases(4);
    snapshot.automated = true;
    const flags = { DISCOVER_AUTOMATIC_READING: "true", DISCOVER_PUBLIC_READING: "true" };
    const path = "related?topics=ai";
    const empty = await reviewResult(snapshot, false, path, flags, () => privateSelectionFixture({cards: []}));
    assert.equal(empty.status, 200);
    assert.equal(empty.visible, 0);
    const refused = await reviewResult(snapshot, true, path, flags, () => Response.json({}, {status: 403}));
    assert.equal(refused.status, 403);
    assert.equal(refused.visible, 0);
    const outage = await reviewResult(snapshot, true, path, flags);
    assert.equal(outage.status, 503);
    assert.equal(outage.visible, 0);
    const confirmed = await reviewResult(snapshot, true, path, flags, () => privateSelectionFixture({cards:snapshot.items}));
    // The first URL is hidden and the last is pending. An old accepted body stays eligible.
    assert.equal(confirmed.status, 200);
    assert.equal(confirmed.visible, 3);
    assert.equal(confirmed.pending, false);
    assert.equal(confirmed.first, false);
  });

  it("a valid projection cannot restore a pending or hidden row or treat viewing as an approval", async () => {
    const snapshot = reviewCases(3);
    const [dismissed, ok, expired, pending] = snapshot.items;
    expired.jev_assessed_at = new Date(Date.now() - 8 * 86400_000).toISOString();
    const alias = {...dismissed, canonical_url: dismissed.canonical_url + "?utm_source=test#top"};
    const answer = () => privateSelectionFixture({cards: [alias, ok, expired, pending], next_cursor:null});
    for (const path of ["related?topics=ai", "sections/for_you"]) {
      const result = await reviewResult(snapshot, true, path, {}, answer);
      assert.equal(result.status, 200);
      assert.equal(result.visible, 1);
      assert.equal(result.pending, false);
    }
    const candidates = buildSectionItems("for_you", snapshot.items, {
      nowMs: Date.now(), profile: null, preferredTopics: new Set(["ai"]),
      excludeUrls: new Set([dismissed.canonical_url]),
    });
    assert.deepEqual(candidates.map(r => r.item.canonical_url), [ok.canonical_url]);
  });

  it("no completed signal alters the number of globally approved articles", async () => {
    const snapshot = reviewCases(10);
    const {readingDigest} = await import("../public-reading.ts");
    const first = readingDigest(snapshot.items[0].canonical_url);
    const result = await reviewResult(snapshot, false, "feed?limit_per_section=15", {}, request => {
      const ids = request.headers.get("X-ReaderPod-Discover-Window").split(",");
      assert.equal(ids.length, 10);
      const done = ids.indexOf(first);
      assert.ok(done >= 0);
      return Response.json({sections: []}, {headers: {"X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": String(done)}});
    });
    assert.equal(result.total, 10);
    assert.equal(result.visible, 9);
    assert.equal(result.first, false);
    assert.equal(result.pending, false);
  });
});

describe("D-A20 • unsaved reading reaches the right work, never via display UUID", () => {
  it("forwards a current published card projection, not its body, URL, display ID or another reader", async () => {
    const { PUBLISHED_READING_KEY, readingDigest, readingKey, READING_TTL } = await import("../public-reading.ts");
    const bucket = makeMemoryR2Bucket();
    const env = { CONTENT_BUCKET: bucket, DISCOVER_PUBLIC_READING: "true", DISCOVER_AUTOMATIC_READING: "true",
      WORKER_SHARED_SECRET: "only-a-synthetic-fixture" };
    const snap = { ...buildVariedSnapshot(3), automated: true, run_completed_at: new Date().toISOString() };
    const article = { ...snap.items[0], content_kind: "article", rights_state: "metadata_only" };
    article.canonical_url += "/";
    const grant = servingFixture([article], env.WORKER_SHARED_SECRET);
    Object.assign(env, grant.env);
    const reset = globalThis.fetch;
    const publish = async (...items) => bucket.put(PUBLISHED_READING_KEY, JSON.stringify({ ...snap, items }));
    await publish(article);
    let access = "current", receipts = 0, lists = 0;
    const key = readingKey(article.canonical_url);
    bucket.list = async () => {
      ++lists;
      return { objects: [{ key, uploaded: new Date() }], truncated: false };
    };
    const get = bucket.get.bind(bucket);
    bucket.head = async asked => (asked === key ? { key, uploaded: new Date() } : null);
    bucket.get = async asked => {
      if (asked !== key) return get(asked);
      ++receipts;
      if (access === "offline") throw Error("offline fixture");
      if (access === "deleted") return null;
      const articleText = {
        canonical_url: access === "alias" ? article.canonical_url.slice(0, -1) : article.canonical_url,
        access_state: access === "preview" ? "paywall_preview" : access === "personal" ? "authorized_full" : "public_full",
        quality_signals: {word_count: access === "teaser" ? 40 : 300},
        markdown_body: access === "empty" ? "" : "prose ".repeat(300),
        blocks: Array.from({length: access === "few" ? 1 : 3}, () => ({plain_text:"prose ".repeat(100)})),
      };
      return { key: access === "wrong" ? "unrelated" : key,
        size: access === "oversized" ? 20_000_000 : 4096,
        uploaded: new Date(Date.now() - (access === "expired" ? READING_TTL : access === "future" ? -100000 : 1000)),
        json: async () => {
          if (access === "malformed") throw Error("bad fixture format");
          return articleText;
        } };
    };
    const url = "https://api.readerpod.app/v1/discover/";
    const requests = [];
    const post = async (payload, token = "validated-reader", config = env) => {
      const response = await worker.fetch(new Request(url + "reading-events?user_id=untrusted-identity", {
        method: "POST", headers: { ...(token ? {Authorization: "Bearer " + token} : {}),
          "Content-Type": "application/json", "X-ReaderPod-Api-User-Id": "wrong-user",
          "X-ReaderPod-Discover-Window":"wrong-window", "X-Worker-Secret":"untrusted",
          "X-ReaderPod-Discover-Projection-Version":"1" }, body: JSON.stringify(payload)
      }), config, {waitUntil(){throw Error("no background events");}});
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      assert.equal(response.headers.get("Vary"), "Authorization");
      for (const name of ["X-Worker-Secret", "X-ReaderPod-Discover-Policy", "X-ReaderPod-Discover-Window",
         "X-ReaderPod-Api-User-Id"]) assert.equal(response.headers.has(name), false);
      return {status:response.status, body:await response.json()};
    };
    try {
      resetDiscoverCacheForTests();
      globalThis.fetch = grant.verify;
      const shelf = await editorialOnly(new Request(url + "sections/top_picks?limit=4"), env, {waitUntil(){}});
      assert.equal(shelf.status, 200);
      assert.equal(lists, 0, "sections/top_picks must not scan body storage");
      const card = (await shelf.json()).cards[0];
      assert.equal(card.canonical_url, article.canonical_url);
      bucket.head = async () => { throw Error("HEAD is not full body proof"); };
      const listStart = lists;
      setClerkJwtVerifierForTests(async token => token === "validated-reader"
        ? {ok:true, sub:"bound-reader"} : {ok:false, reason:"invalid"});
      let mode = "positive";
      setContainerFetchForTests(async request => {
        const body = await request.json();
        requests.push({body,headers:request.headers,url:new URL(request.url)});
        if (mode === "outage") throw Error("offline");
        return Response.json({accepted:mode !== "refused", event_type:mode === "swapped" ? "valid_read" : body.event_type,
          session_id: mode === "lost-session" ? undefined : body.session_id,
          content_source: mode === "no-source" ? undefined : "published_public_prose_v1", extra: "must-vanish"}, {status:mode === "legacy" ? 200 : 202,
          headers: mode === "no-pair" ? {} : {"X-ReaderPod-Discover-Policy":"completed-v3"}});
      });
      const sample = { item_url:card.canonical_url, event_type:"completion", dwell_seconds:42 };
      for (const event_type of ["completion", "valid_read"]) {
        assert.deepEqual(await post({...sample,event_type}), {status:202,body:{accepted:true,event_type}});
        const last = requests.at(-1);
        assert.equal(last.url.search, "");
        assert.equal(last.url.pathname, "/v1/discover/reading-receipts-v1");
        assert.equal(last.headers.get("X-ReaderPod-Api-User-Id"), "bound-reader");
        assert.equal(last.headers.get("X-Worker-Secret"), env.WORKER_SHARED_SECRET);
        assert.equal(last.headers.get("X-ReaderPod-Discover-Window"), readingDigest(canonicalizeUrl(card.canonical_url)));
        assert.equal(last.headers.get("X-ReaderPod-Discover-Projection-Version"), "3");
        assert.deepEqual(last.body, {event_type, dwell_seconds:42});
      }
      assert.equal(requests.length,2);
      assert.equal(receipts,2);
      for (const extra of [{dwell_seconds:14}, {dwell_seconds:86401}, {dwell_seconds:"18"},
        {event_type:"open"}, {catalog_item_id:card.catalog_item_id}, {item_url:"a".repeat(5000)}]) {
        assert.equal((await post({...sample,...extra})).status,422);
      }
      assert.equal((await post(sample, "")).status,401);
      assert.equal((await post(sample, "invalid-token")).status,401);
      for (const value of [{DISCOVER_PUBLIC_READING:"false"},{DISCOVER_AUTOMATIC_READING:"false"},
        {WORKER_SHARED_SECRET:""}]) assert.equal((await post(sample, "validated-reader", {...env,...value})).status,503);
      assert.equal((await post({...sample,item_url:sample.item_url.slice(0,-1)})).status,409);
      await publish(article,{...article,canonical_url:sample.item_url.slice(0,-1),jev_triage_action:"uncertain"});
      assert.equal((await post(sample)).status,409);
      await publish({...article,content_kind:"podcast_episode"});
      assert.equal((await post(sample)).status,409);
      await publish();
      assert.equal((await post(sample)).status,409);
      assert.equal(receipts,2);
      for (const run_completed_at of ["", new Date(Date.now() + 100000).toISOString()]) {
        await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({...snap, run_completed_at, items:[article]}));
        assert.equal((await post(sample)).status,409);
      }
      assert.equal(receipts,2);
      await publish(article);
      for (access of ["deleted","wrong","future","offline","alias","preview","personal",
        "teaser","empty","few","malformed","oversized"]) {
        assert.equal((await post(sample)).status,["offline","malformed"].includes(access) ? 503 : 409);
      }
      assert.equal(requests.length,2);
      access = "current";
      for (mode of ["legacy","swapped","no-pair","no-source","outage","refused"]) {
        assert.equal((await post(sample)).status,mode === "refused" ? 409 : 503);
      }
      assert.equal(requests.length,8);
      mode = "positive";
      access = "expired";
      await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({...snap, run_completed_at:new Date(Date.now()-READING_TTL).toISOString(), items:[article]}));
      assert.equal((await post(sample)).status,202);
      assert.equal(requests.length,9);
      assert.deepEqual(grant.calls,[]);
      assert.equal(lists,listStart);
      mode = "positive";
      const session_id = "71ea0eb4-5129-41c0-a5b3-e2904c3501e4";
      const occurred_at = "2026-12-13T09:00:00Z";
      assert.equal((await post({...sample,session_id})).status,422);
      assert.equal((await post({...sample,session_id,occurred_at:"yesterday"})).status,422);
      const event = {...sample,session_id,occurred_at};
      assert.deepEqual(await post(event),{status:202,body:{accepted:true,event_type:"completion",session_id}});
      assert.deepEqual(requests.at(-1).body,{event_type:"completion",dwell_seconds:42,session_id,occurred_at});
      mode = "lost-session";
      assert.equal((await post(event)).status,503);
    } finally {
      globalThis.fetch = reset;
      setContainerFetchForTests(null);
      setClerkJwtVerifierForTests(null);
      resetDiscoverCacheForTests();
    }
  });

  it("defers non-critical author & publisher-brand enqueueMissing work to ctx.waitUntil AFTER returning hydrated Discover cards", async () => {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    snapshot.items = snapshot.items.map((item, idx) => ({
      ...item,
      author_name: `Clara Henderson ${idx + 1}`,
      author_slug: `clara-henderson-${idx + 1}`,
    }));
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    let dedupReadsBeforeResponse = 0;
    let dedupWritesBeforeResponse = 0;
    let responseReturned = false;
    const origGet = bucket.get.bind(bucket);
    const origPut = bucket.put.bind(bucket);
    bucket.get = async (key) => {
      if (!responseReturned && String(key).startsWith("authors/enqueue-dedup/")) {
        dedupReadsBeforeResponse += 1;
      }
      return origGet(key);
    };
    bucket.put = async (key, value, opts) => {
      if (!responseReturned && String(key).startsWith("authors/enqueue-dedup/")) {
        dedupWritesBeforeResponse += 1;
      }
      return origPut(key, value, opts);
    };

    let releaseQueueGate;
    const queueGate = new Promise((resolve) => {
      releaseQueueGate = resolve;
    });
    const sentMessages = [];
    let queueSendStartedBeforeResponse = 0;
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: {
        async send(message) {
          if (!responseReturned) queueSendStartedBeforeResponse += 1;
          await queueGate;
          sentMessages.push(message);
        },
      },
    };
    const waitUntilTasks = [];
    const ctx = {
      waitUntil(promise) {
        waitUntilTasks.push(promise);
      },
    };

    try {
      const resp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed"),
        env,
        ctx
      );
      responseReturned = true;

      assert.equal(resp.status, 200);
      const body = await resp.json();
      const cards = body.sections.flatMap((s) => s.cards);
      assert.ok(cards.length > 0, "Expected hydrated Discover cards in response");
      assert.ok(cards[0].primary_author_id, "Expected author registry IDs hydrated before returning response");

      // Critical latency guarantee: ZERO enqueueMissing queue sends or dedup R2 I/O before HTTP response returns!
      assert.equal(queueSendStartedBeforeResponse, 0, "enqueueMissing must not start queue.send before HTTP response returns");
      assert.equal(dedupReadsBeforeResponse, 0, "enqueueMissing must not read authors/enqueue-dedup/* before HTTP response returns");
      assert.equal(dedupWritesBeforeResponse, 0, "enqueueMissing must not write authors/enqueue-dedup/* before HTTP response returns");
      assert.ok(waitUntilTasks.length >= 1, "Expected deferred enqueueMissing work scheduled on ctx.waitUntil");

      // Unblock background queue and verify background enqueue completes cleanly inside waitUntil
      releaseQueueGate();
      await Promise.all(waitUntilTasks);
      assert.ok(
        sentMessages.some((m) => m.kind === "author_enrich"),
        "Expected deferred author_enrich jobs to enqueue cleanly in ctx.waitUntil"
      );
      assert.ok(
        [...bucket.store.keys()].some((k) => k.startsWith("authors/enqueue-dedup/")),
        "Expected authors/enqueue-dedup/* R2 markers written cleanly in ctx.waitUntil"
      );

      // Without ctx, handleDiscoverFeed still returns immediately without blocking on IMPORT_QUEUE.send
      const noCtxResp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed"),
        {
          CONTENT_BUCKET: bucket,
          IMPORT_QUEUE: {
            async send() {
              assert.fail("handleDiscoverFeed without ExecutionContext must not synchronously block on enqueueMissing");
            },
          },
        }
      );
      assert.equal(noCtxResp.status, 200);
    } finally {
      resetDiscoverCacheForTests();
    }
  });
});

describe("Discover Impression Fatigue, Full-Pool Rotation & Freshness Balance", () => {
  function buildRotationCatalog(count, nowMs, options = {}) {
    const nowIso = new Date(nowMs).toISOString();
    const items = [];
    for (let i = 0; i < count; i += 1) {
      const isDominant = options.dominantFirst !== false && i === 0;
      const domain = isDominant ? "themarginalian.org" : `essay-site-${i}.example.org`;
      const ageHours = isDominant ? 96 : 6 + (i % 72);
      const publishedAt = new Date(nowMs - ageHours * 3_600_000).toISOString();
      const quality = isDominant
        ? 0.96
        : Number((0.89 - (i / Math.max(1, count)) * 0.14).toFixed(4));
      items.push({
        id: `rot-story-${i}`,
        canonical_url: isDominant
          ? "https://themarginalian.org/2026/12/16/the-madman-who-saved-mothers"
          : `https://${domain}/essays/article-${i}`,
        title: isDominant
          ? "The Madman Who Saved Mothers"
          : `Deep Analytical Essay Number ${i}`,
        summary: `Substantive long-form reporting and analysis covering essay ${i}.`,
        author_name: isDominant ? "Maria Popova" : `Author ${i}`,
        author_slug: isDominant ? "maria-popova" : `author-${i}`,
        source_slug: isDominant ? "the-marginalian" : `site-${i}`,
        source_name: isDominant ? "The Marginalian" : `Journal ${i}`,
        source_domain: domain,
        cover_image_url: `https://cdn.example.org/covers/story-${i}.jpg`,
        detected_language: "en",
        topics: i % 4 === 0 ? ["science", "history"] : i % 4 === 1 ? ["ai", "tech"] : i % 4 === 2 ? ["culture", "philosophy"] : ["economics", "policy"],
        reading_time_minutes: i % 3 === 0 ? 15 : i % 3 === 1 ? 5 : 9,
        word_count: i % 3 === 0 ? 3400 : i % 3 === 1 ? 1100 : 2100,
        published_at: publishedAt,
        discovered_at: nowIso,
        quality_weight: quality,
        jev_assessed: true,
        jev_assessed_at: nowIso,
        jev_intel_version: "article_intel_v3",
        jev_content_format: "standalone_essay_or_report",
        jev_standalone_prob: 0.95,
        jev_composite_score: quality,
        jev_triage_action: "pass",
        jev_timeliness_type: isDominant ? "evergreen_deep" : i % 2 === 0 ? "timely_discussion" : "evergreen_deep",
      });
    }
    return {
      version: 1,
      generated_at: nowIso,
      run_completed_at: nowIso,
      daily_run_date: nowIso.slice(0, 10),
      synced_sources: count,
      item_count: items.length,
      items,
    };
  }

  it("rotates dominant evergreen #1 out across 5 consecutive authenticated Home loads over a 200-item catalog and surfaces unseen items past index 96", async () => {
    resetDiscoverCacheForTests();
    const baseNow = Date.parse("2026-12-20T12:00:00.000Z");
    const realNow = Date.now;
    let clockMs = baseNow;
    Date.now = () => clockMs;

    const snapshot = buildRotationCatalog(200, baseNow);
    const dominantUrl = snapshot.items[0].canonical_url;
    const baselineOrder = buildSectionItems("top_picks", snapshot.items, {
      nowMs: baseNow,
      preferredTopics: new Set(),
      profile: null,
      preFiltered: true,
    });
    const baselineRankByUrl = new Map(
      baselineOrder.map((row, idx) => [canonicalizeUrl(row.item.canonical_url), idx])
    );
    assert.equal(baselineRankByUrl.get(dominantUrl), 0, "Dominant evergreen_deep item must start at #1 before fatigue");

    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    let releasePutGate = () => {};
    let putGate = Promise.resolve();
    let putCompletedCount = 0;
    const origPut = bucket.put.bind(bucket);
    bucket.put = async (key, value, opts) => {
      if (String(key).startsWith("discover/signals/")) {
        await putGate;
        putCompletedCount += 1;
      }
      return origPut(key, value, opts);
    };

    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-rotation-user" ? { ok: true, sub: "reader_rot_200" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async () =>
        Response.json(
          { sections: [], personalization_state: "personalized" },
          {
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          }
        )
      );

      const topPickFirstUrls = [];
      const allSurfacedUrls = new Set();
      let surfacedBeyondIndex96 = 0;

      for (let visit = 1; visit <= 5; visit += 1) {
        const waitTasks = [];
        putGate = new Promise((resolve) => {
          releasePutGate = resolve;
        });
        const putsBeforeVisit = putCompletedCount;
        const resp = await worker.fetch(
          new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
            headers: { Authorization: "Bearer clerk-rotation-user" },
          }),
          { CONTENT_BUCKET: bucket },
          {
            waitUntil(p) {
              waitTasks.push(p);
            },
          }
        );
        assert.equal(resp.status, 200, `Visit ${visit} must succeed`);
        assert.equal(
          putCompletedCount,
          putsBeforeVisit,
          `Visit ${visit} must return HTTP 200 without waiting for R2 impression put`
        );
        const body = await resp.json();
        const topPicks = body.sections.find((s) => s.slug === "top_picks");
        assert.ok(topPicks && topPicks.cards.length > 0, `Visit ${visit} must return Top Picks`);
        topPickFirstUrls.push(topPicks.cards[0].canonical_url);
        for (const section of body.sections) {
          for (const card of section.cards) {
            const canon = canonicalizeUrl(card.canonical_url);
            allSurfacedUrls.add(canon);
            if ((baselineRankByUrl.get(canon) ?? -1) >= 96) {
              surfacedBeyondIndex96 += 1;
            }
          }
        }
        assert.ok(waitTasks.length > 0, `Visit ${visit} must schedule impression persistence via ctx.waitUntil`);
        releasePutGate();
        await Promise.all(waitTasks);
        assert.equal(
          putCompletedCount,
          putsBeforeVisit + 1,
          `Visit ${visit} deferred waitUntil must persist seen_impressions once released`
        );
        clockMs += 15 * 60_000;
      }

      assert.equal(topPickFirstUrls[0], dominantUrl, "Visit 1 must surface dominant #1");
      for (let i = 1; i < topPickFirstUrls.length; i += 1) {
        assert.notEqual(
          topPickFirstUrls[i],
          dominantUrl,
          `Visit ${i + 1} must rotate dominant #1 out of Top Picks position 0`
        );
      }
      assert.ok(
        surfacedBeyondIndex96 > 0,
        `Expected unseen items from beyond index 96 to surface across 5 visits (saw ${surfacedBeyondIndex96})`
      );
      assert.ok(
        allSurfacedUrls.size >= 120,
        `Expected broad catalog exploration across 5 visits, got ${allSurfacedUrls.size} distinct items`
      );
      const savedProfile = JSON.parse(bucket.store.get("discover/signals/reader_rot_200.json"));
      assert.ok(savedProfile.seen_impressions && savedProfile.seen_impressions[dominantUrl]?.count >= 1);
      assert.ok(Object.keys(savedProfile.seen_impressions).length <= 400);
    } finally {
      Date.now = realNow;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetDiscoverCacheForTests();
    }
  });

  it("immediately demotes an article behind fresh unread items after signal: open or signal: save", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-20T12:00:00.000Z");
    const realNow = Date.now;
    Date.now = () => nowMs;

    const snapshot = buildRotationCatalog(40, nowMs);
    const dominant = snapshot.items[0];

    try {
      for (const signalType of ["open", "save"]) {
        const bucket = makeMemoryR2Bucket();
        await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
        const userSub = `reader_sig_${signalType}`;

        setClerkJwtVerifierForTests(async (token) =>
          token === `token-${signalType}` ? { ok: true, sub: userSub } : { ok: false, reason: "invalid" }
        );
        setContainerFetchForTests(async () =>
          Response.json(
            { sections: [], personalization_state: "personalized" },
            {
              headers: {
                "X-ReaderPod-Discover-Policy": "completed-v3",
                "X-ReaderPod-Discover-Completed-V3": "-",
              },
            }
          )
        );

        const sigResp = await worker.fetch(
          new Request("https://api.readerpod.app/v1/discover/signals", {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: `Bearer token-${signalType}`,
            },
            body: JSON.stringify({
              item_url: dominant.canonical_url,
              signal: signalType,
              topics: dominant.topics,
              source_domain: dominant.source_domain,
              timestamp: new Date(nowMs).toISOString(),
            }),
          }),
          { CONTENT_BUCKET: bucket },
          { waitUntil() {} }
        );
        assert.equal(sigResp.status, 202);

        const storedProfile = JSON.parse(bucket.store.get(`discover/signals/${userSub}.json`));
        if (signalType === "open") {
          assert.ok(storedProfile.opened_urls?.[dominant.canonical_url], "open signal must record opened_urls");
        } else {
          assert.ok(storedProfile.saved_urls.includes(dominant.canonical_url), "save signal must record saved_urls");
        }

        const feedResp = await worker.fetch(
          new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
            headers: { Authorization: `Bearer token-${signalType}` },
          }),
          { CONTENT_BUCKET: bucket },
          { waitUntil() {} }
        );
        assert.equal(feedResp.status, 200);
        const body = await feedResp.json();
        const topPicks = body.sections.find((s) => s.slug === "top_picks").cards;
        const forYou = body.sections.find((s) => s.slug === "for_you").cards;
        assert.notEqual(
          topPicks[0].canonical_url,
          dominant.canonical_url,
          `signal=${signalType} must immediately demote dominant article out of Top Picks #1`
        );
        assert.equal(
          topPicks.some((c) => c.canonical_url === dominant.canonical_url),
          false,
          `signal=${signalType} must sink dominant article behind fresh unread Top Picks`
        );
        assert.notEqual(
          forYou[0].canonical_url,
          dominant.canonical_url,
          `signal=${signalType} must demote dominant article behind unread items in For You`
        );
      }
    } finally {
      Date.now = realNow;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetDiscoverCacheForTests();
    }
  });

  it("never produces an empty feed on a tiny 6-article catalog across 10 consecutive visits", async () => {
    resetDiscoverCacheForTests();
    const baseNow = Date.parse("2026-12-20T12:00:00.000Z");
    const realNow = Date.now;
    let clockMs = baseNow;
    Date.now = () => clockMs;

    const snapshot = buildRotationCatalog(6, baseNow);
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-tiny-pool" ? { ok: true, sub: "reader_tiny_6" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async () =>
        Response.json(
          { sections: [], personalization_state: "personalized" },
          {
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          }
        )
      );

      for (let visit = 1; visit <= 10; visit += 1) {
        const waitTasks = [];
        const resp = await worker.fetch(
          new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
            headers: { Authorization: "Bearer clerk-tiny-pool" },
          }),
          { CONTENT_BUCKET: bucket },
          {
            waitUntil(p) {
              waitTasks.push(p);
            },
          }
        );
        assert.equal(resp.status, 200);
        const body = await resp.json();
        const visibleCards = body.sections.flatMap((s) => s.cards);
        assert.equal(
          visibleCards.length,
          6,
          `Visit ${visit} on 6-article catalog must stay non-empty and retain all 6 cards`
        );
        await Promise.all(waitTasks);
        clockMs += 10 * 60_000;
      }

      const profile = JSON.parse(bucket.store.get("discover/signals/reader_tiny_6.json"));
      assert.equal(profile.seen_impressions[snapshot.items[0].canonical_url].count, 10);
    } finally {
      Date.now = realNow;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetDiscoverCacheForTests();
    }
  });

  it("strictly isolates guest, personalization_disabled (including pre-existing R2 fatigue), Home Scan, and imp5 viewport from applying or writing impression fatigue", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-20T12:00:00.000Z");
    const nowIso = new Date(nowMs).toISOString();
    const realNow = Date.now;
    Date.now = () => nowMs;

    const snapshot = buildRotationCatalog(140, nowMs);
    const dominantUrl = snapshot.items[0].canonical_url;

    try {
      // 1. Guest (!userId): zero writes to discover/signals/* and identical #1 across repeated calls.
      const guestBucket = makeMemoryR2Bucket();
      await guestBucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
      for (let i = 0; i < 3; i += 1) {
        const tasks = [];
        const resp = await handleDiscoverFeed(
          new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8"),
          { CONTENT_BUCKET: guestBucket },
          { waitUntil(p) { tasks.push(p); } }
        );
        assert.equal(resp.status, 200);
        const body = await resp.json();
        assert.equal(body.sections.find((s) => s.slug === "top_picks").cards[0].canonical_url, dominantUrl);
        await Promise.all(tasks);
      }
      assert.equal(
        [...guestBucket.store.keys()].some((k) => k.startsWith("discover/signals/")),
        false,
        "Guest requests must never write discover/signals/*"
      );

      // 2. personalization_disabled: never writes when empty AND ignores legacy R2 fatigue even on >96-item catalog.
      const optOutBucket = makeMemoryR2Bucket();
      await optOutBucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-iso-user" ? { ok: true, sub: "reader_iso" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async () =>
        Response.json(
          { sections: [], personalization_state: "personalization_disabled" },
          {
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          }
        )
      );
      const optOutTasks1 = [];
      const optOutResp1 = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
          headers: { Authorization: "Bearer clerk-iso-user" },
        }),
        { CONTENT_BUCKET: optOutBucket },
        { waitUntil(p) { optOutTasks1.push(p); } }
      );
      assert.equal(optOutResp1.status, 200);
      await Promise.all(optOutTasks1);
      assert.equal(
        optOutBucket.store.has("discover/signals/reader_iso.json"),
        false,
        "personalization_disabled must never create/write seen_impressions"
      );

      // Pre-populate heavy legacy R2 fatigue for reader_iso — personalization_disabled must STILL serve dominant #1 unmodified.
      const preExistingFatigue = {
        user_id: "reader_iso",
        updated_at: nowIso,
        saved_urls: [dominantUrl],
        dismissed_urls: [],
        topic_weights: {},
        source_weights: {},
        recent_signals: [],
        opened_urls: { [dominantUrl]: nowIso },
        seen_impressions: { [dominantUrl]: { count: 5, last_seen_at: nowIso } },
      };
      const preExistingRaw = JSON.stringify(preExistingFatigue);
      await optOutBucket.put("discover/signals/reader_iso.json", preExistingRaw);
      const optOutTasks2 = [];
      const optOutResp2 = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
          headers: { Authorization: "Bearer clerk-iso-user" },
        }),
        { CONTENT_BUCKET: optOutBucket },
        { waitUntil(p) { optOutTasks2.push(p); } }
      );
      assert.equal(optOutResp2.status, 200);
      const optOutBody2 = await optOutResp2.json();
      assert.equal(optOutBody2.personalization_state, "personalization_disabled");
      assert.equal(
        optOutBody2.sections.find((s) => s.slug === "top_picks").cards[0].canonical_url,
        dominantUrl,
        "personalization_disabled must ignore pre-existing seen/opened/saved fatigue even on >96-item catalog"
      );
      await Promise.all(optOutTasks2);
      assert.equal(
        optOutBucket.store.get("discover/signals/reader_iso.json"),
        preExistingRaw,
        "personalization_disabled must not mutate R2 signal profile"
      );

      // 3. Home Scan (X-ReaderPod-Discover-Scan) must never apply or write seen_impressions.
      setContainerFetchForTests(async () =>
        Response.json(
          { sections: [], personalization_state: "personalized" },
          {
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          }
        )
      );
      const scanTasks = [];
      const scanResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8", {
          headers: {
            Authorization: "Bearer clerk-iso-user",
            "X-ReaderPod-Discover-Scan": "start",
          },
        }),
        { CONTENT_BUCKET: optOutBucket },
        { waitUntil(p) { scanTasks.push(p); } }
      );
      assert.equal(scanResp.status, 200);
      const scanBody = await scanResp.json();
      assert.equal(
        scanBody.sections.find((s) => s.slug === "top_picks").cards[0].canonical_url,
        dominantUrl,
        "X-ReaderPod-Discover-Scan must not apply impression fatigue"
      );
      await Promise.all(scanTasks);
      assert.equal(
        optOutBucket.store.get("discover/signals/reader_iso.json"),
        preExistingRaw,
        "X-ReaderPod-Discover-Scan must not write seen_impressions"
      );

      // 4. Explicit imp5 viewport mode (X-ReaderPod-Discover-Viewport) must never apply or write seen_impressions.
      const impTasks = [];
      const impResp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=reader_iso&limit_per_section=8", {
          headers: {
            Authorization: "Bearer clerk-iso-user",
            "X-ReaderPod-Discover-Scan": "start",
            "X-ReaderPod-Discover-Viewport": "start",
          },
        }),
        { CONTENT_BUCKET: optOutBucket, WORKER_SHARED_SECRET: "synthetic-imp5-secret" },
        { waitUntil(p) { impTasks.push(p); } },
        async () =>
          Response.json(
            { sections: [], personalization_state: "personalized" },
            {
              headers: {
                "X-ReaderPod-Discover-Policy": "completed-v3",
                "X-ReaderPod-Discover-Completed-V3": "-",
              },
            }
          ),
        undefined,
        true,
        {
          async acknowledgeAndIntersect() {
            return { state: "current", seen: [] };
          },
        }
      );
      assert.equal(impResp.status, 200);
      const impBody = await impResp.json();
      assert.ok(impBody.home_viewport?.ticket?.startsWith("imp5."));
      assert.equal(
        impBody.sections.find((s) => s.slug === "top_picks").cards[0].canonical_url,
        dominantUrl,
        "imp5 viewport mode must not apply seen_impressions fatigue"
      );
      await Promise.all(impTasks);
      assert.equal(
        optOutBucket.store.get("discover/signals/reader_iso.json"),
        preExistingRaw,
        "imp5 viewport mode must not write seen_impressions"
      );
    } finally {
      Date.now = realNow;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetDiscoverCacheForTests();
    }
  });

  it("lets fresh today timely_discussion essays compete with 4-day-old evergreen_deep essays in Top 25 and expands pull-to-refresh exploration to idx < 96", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-20T12:00:00.000Z");
    const nowIso = new Date(nowMs).toISOString();
    const mixed = [];
    for (let i = 0; i < 25; i += 1) {
      const evergreenPub = new Date(nowMs - (4 + (i % 10)) * 24 * 3_600_000).toISOString();
      const freshPub = new Date(nowMs - (i % 12) * 3_600_000).toISOString();
      mixed.push({
        id: `evergreen-${i}`,
        canonical_url: `https://evergreen-${i}.example.org/essay`,
        title: `Timeless Reflection ${i}`,
        summary: "Enduring philosophical analysis.",
        author_name: `Classic Writer ${i}`,
        author_slug: `classic-${i}`,
        source_slug: `evergreen-${i}`,
        source_name: `Evergreen ${i}`,
        source_domain: `evergreen-${i}.example.org`,
        cover_image_url: `https://cdn.example.org/ev-${i}.jpg`,
        detected_language: "en",
        topics: ["philosophy"],
        reading_time_minutes: 16,
        word_count: 3600,
        published_at: evergreenPub,
        discovered_at: nowIso,
        quality_weight: 0.87,
        jev_assessed: true,
        jev_assessed_at: nowIso,
        jev_intel_version: "article_intel_v3",
        jev_content_format: "standalone_essay_or_report",
        jev_standalone_prob: 0.94,
        jev_composite_score: 0.86,
        jev_triage_action: "pass",
        jev_timeliness_type: "evergreen_deep",
      });
      mixed.push({
        id: `fresh-today-${i}`,
        canonical_url: `https://today-${i}.example.org/report`,
        title: `Fresh Today Investigation ${i}`,
        summary: "Deep reporting published today.",
        author_name: `Reporter ${i}`,
        author_slug: `reporter-${i}`,
        source_slug: `today-${i}`,
        source_name: `Today ${i}`,
        source_domain: `today-${i}.example.org`,
        cover_image_url: `https://cdn.example.org/td-${i}.jpg`,
        detected_language: "en",
        topics: ["science"],
        reading_time_minutes: 9,
        word_count: 2000,
        published_at: freshPub,
        discovered_at: nowIso,
        quality_weight: 0.86,
        jev_assessed: true,
        jev_assessed_at: nowIso,
        jev_intel_version: "article_intel_v3",
        jev_content_format: "standalone_essay_or_report",
        jev_standalone_prob: 0.94,
        jev_composite_score: 0.85,
        jev_triage_action: "pass",
        jev_timeliness_type: "timely_discussion",
      });
    }

    const topPicks = buildSectionItems("top_picks", mixed, {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    const top25 = topPicks.slice(0, 25);
    const freshInTop25 = top25.filter((row) => row.item.jev_timeliness_type === "timely_discussion").length;
    assert.ok(
      freshInTop25 >= 15,
      `Fresh today timely_discussion essays must compete in Top 25 (got ${freshInTop25}/25, not 0/25)`
    );

    // Timeless classics (>= 10 min) continue to thrive in deep_reads.
    const deepReads = buildSectionItems("deep_reads", mixed, {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.equal(deepReads.length, 25);
    assert.ok(deepReads.every((row) => row.item.jev_timeliness_type === "evergreen_deep"));

    // Pull-to-refresh exploration reaches items ranked in indices 32..95 (beyond the old 32-article bubble).
    const liveNowMs = Date.now();
    const snapshot = buildRotationCatalog(120, liveNowMs, { dominantFirst: false });
    const baseRanked = buildSectionItems("top_picks", snapshot.items, {
      nowMs: liveNowMs,
      preferredTopics: new Set(),
      profile: null,
      preFiltered: true,
    });
    const rankIndex = new Map(baseRanked.map((row, idx) => [row.item.canonical_url, idx]));
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    let surfacedFrom32To95 = 0;
    for (let attempt = 0; attempt < 8; attempt += 1) {
      const resp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed?refresh=1&limit_per_section=8"),
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resp.status, 200);
      const body = await resp.json();
      const topCards = body.sections.find((s) => s.slug === "top_picks").cards;
      for (const card of topCards) {
        const idx = rankIndex.get(card.canonical_url) ?? -1;
        if (idx >= 32 && idx < 96) surfacedFrom32To95 += 1;
      }
    }
    assert.ok(
      surfacedFrom32To95 > 0,
      `Pull-to-refresh exploration must surface items from indices 32..95 (got ${surfacedFrom32To95})`
    );

    // Exact penalty bounds & TTL pruning on recordServedImpressionsToProfile and computeExposureFatiguePenalty.
    const staleIso = new Date(nowMs - 15 * 24 * 3_600_000).toISOString();
    const seedProfile = {
      user_id: "u-bound",
      updated_at: staleIso,
      saved_urls: ["https://example.org/saved"],
      dismissed_urls: [],
      topic_weights: {},
      source_weights: {},
      recent_signals: [],
      opened_urls: {
        "https://example.org/opened-now": nowIso,
        "https://example.org/opened-half": new Date(nowMs - 7 * 24 * 3_600_000).toISOString(),
        "https://example.org/opened-expired": new Date(nowMs - 15 * 24 * 3_600_000).toISOString(),
      },
      seen_impressions: {
        "https://example.org/stale-seen": { count: 4, last_seen_at: staleIso },
        "https://example.org/seen-1": { count: 1, last_seen_at: nowIso },
        "https://example.org/seen-2": { count: 2, last_seen_at: nowIso },
        "https://example.org/seen-3": { count: 3, last_seen_at: nowIso },
      },
    };
    const lookup = buildExposureFatigueLookup(seedProfile, nowMs);
    assert.ok(lookup);
    assert.equal(computeExposureFatiguePenalty("https://example.org/saved", nowMs, lookup), 0.40);
    assert.equal(computeExposureFatiguePenalty("https://example.org/opened-now", nowMs, lookup), 0.32);
    assert.ok(Math.abs(computeExposureFatiguePenalty("https://example.org/opened-half", nowMs, lookup) - 0.16) < 1e-6);
    assert.equal(computeExposureFatiguePenalty("https://example.org/opened-expired", nowMs, lookup), 0);
    assert.equal(computeExposureFatiguePenalty("https://example.org/seen-1", nowMs, lookup), 0.14);
    assert.equal(computeExposureFatiguePenalty("https://example.org/seen-2", nowMs, lookup), 0.26);
    assert.equal(computeExposureFatiguePenalty("https://example.org/seen-3", nowMs, lookup), 0.36);
    assert.equal(computeExposureFatiguePenalty("https://example.org/stale-seen", nowMs, lookup), 0);

    const pruned = recordServedImpressionsToProfile(
      seedProfile,
      "u-bound",
      ["https://example.org/seen-1?utm_source=test", "https://example.org/seen-1/"],
      nowIso
    );
    assert.equal(pruned.seen_impressions["https://example.org/stale-seen"], undefined, "Entries >14d must be pruned");
    assert.equal(pruned.seen_impressions["https://example.org/seen-1"].count, 2, "Aliases in one serve must increment once");
  });
});

describe("Discover Feed Hot-Path R2 Cache & Conditional ETag Guard", () => {
  it("reuses bounded isolate cache for Zone A author & publisher brand summaries across Discover feed requests with zero by-id reads", async () => {
    resetDiscoverCacheForTests();
    const {
      authorRegistryByCompositeKey,
      authorRegistryByIdKey,
      authorSummaryKeyForCompositeKey,
      saveAuthorRegistryRecord,
    } = await import("../author-registry.ts");
    const { savePublisherBrandRecord } = await import("../publisher-brand.ts");

    const bucket = makeMemoryR2Bucket();
    const snapshot = buildVariedSnapshot();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const firstItem = snapshot.items[0];
    const authorId = "aaaaaaaa-1111-4111-8111-111111111111";
    const authorRecord = {
      schema_version: 2,
      author_id: authorId,
      display_name: firstItem.author_name,
      normalized_name: firstItem.author_name.toLowerCase(),
      domain: firstItem.source_domain,
      avatar_source_url: "https://cdn.example.org/avatar-v1.jpg",
      avatar_r2_key: null,
      enrichment_status: "completed",
      bibliography_exhausted: true,
      bibliography_discovery_version: 99,
      bibliography_precision_version: 99,
      cached_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
      articles: [],
    };
    const compositeKey = authorRegistryByCompositeKey(firstItem.source_domain, firstItem.author_name);
    await bucket.put(compositeKey, JSON.stringify(authorRecord));
    await bucket.put(authorRegistryByIdKey(authorId), JSON.stringify(authorRecord));

    const brandRecord = {
      schema_version: 1,
      domain: firstItem.source_domain,
      site_name: "Cached Brand Pub",
      brand_color_hex: "#123456",
      brand_color_source: "firecrawl_brandfetch",
      brand_colors: [],
      logo_light_r2_key: null,
      logo_dark_r2_key: null,
      logo_light_svg_r2_key: null,
      logo_dark_svg_r2_key: null,
      symbol_svg_r2_key: null,
      icon_r2_key: null,
      logo_source: "none",
      brand_description: null,
      brand_industry: null,
      social_links: [],
      status: "complete",
      firecrawl_used: true,
      firecrawl_attempted_at: new Date().toISOString(),
      svg_style_verified: true,
      updated_at: new Date().toISOString(),
    };
    await bucket.put(`publishers/by-domain/${firstItem.source_domain}.json`, JSON.stringify(brandRecord));

    const gets = [];
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key, options) => {
      gets.push(key);
      return origGet(key, options);
    };

    const env = { CONTENT_BUCKET: bucket };
    const req = () => new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=8");

    // 1st request: populates isolate cache; MUST NOT touch authors/by-id/*
    const res1 = await handleDiscoverFeed(req(), env);
    assert.equal(res1.status, 200);
    const body1 = await res1.json();
    const card1 = body1.sections.flatMap((s) => s.cards).find((c) => c.canonical_url === firstItem.canonical_url);
    assert.ok(card1, "expected seeded card in feed");
    assert.equal(card1.primary_author_id, authorId);
    assert.equal(card1.author_avatar_url, "https://cdn.example.org/avatar-v1.jpg");
    assert.equal(card1.publisher_brand_color, "#123456");

    const coldAuthorByKeyGets = gets.filter((k) => k.startsWith("authors/by-key/"));
    const coldAuthorByIdGets = gets.filter((k) => k.startsWith("authors/by-id/"));
    const coldPublisherGets = gets.filter((k) => k.startsWith("publishers/by-domain/"));
    assert.ok(coldAuthorByKeyGets.length > 0, "cold feed must read authors/by-key/*");
    assert.equal(coldAuthorByIdGets.length, 0, "hot-path Discover hydration must NEVER fetch 65KB authors/by-id/*");
    assert.ok(coldPublisherGets.length > 0, "cold feed must read publishers/by-domain/*");

    // 2nd request: ZERO author or publisher R2 GETs!
    gets.length = 0;
    const res2 = await handleDiscoverFeed(req(), env);
    assert.equal(res2.status, 200);
    const body2 = await res2.json();
    const card2 = body2.sections.flatMap((s) => s.cards).find((c) => c.canonical_url === firstItem.canonical_url);
    assert.equal(card2.primary_author_id, authorId);
    assert.equal(card2.author_avatar_url, "https://cdn.example.org/avatar-v1.jpg");
    assert.equal(card2.publisher_brand_color, "#123456");
    assert.deepEqual(
      gets.filter((k) => k.startsWith("authors/") || k.startsWith("publishers/")),
      [],
      "warm Discover feed must serve Zone A author & brand chrome with 0 R2 GETs"
    );

    // Local writes invalidate/update isolate caches immediately (no waiting for TTL).
    await saveAuthorRegistryRecord(env, {
      ...authorRecord,
      avatar_source_url: "https://cdn.example.org/avatar-v2.jpg",
      updated_at: new Date(Date.now() + 1000).toISOString(),
    });
    await savePublisherBrandRecord(env, {
      ...brandRecord,
      brand_color_hex: "#654321",
      updated_at: new Date(Date.now() + 1000).toISOString(),
    });

    gets.length = 0;
    const res3 = await handleDiscoverFeed(req(), env);
    assert.equal(res3.status, 200);
    const body3 = await res3.json();
    const card3 = body3.sections.flatMap((s) => s.cards).find((c) => c.canonical_url === firstItem.canonical_url);
    assert.equal(card3.author_avatar_url, "https://cdn.example.org/avatar-v2.jpg");
    assert.equal(card3.publisher_brand_color, "#654321");
    assert.deepEqual(
      gets.filter((k) => k.startsWith("authors/by-summary/")),
      [authorSummaryKeyForCompositeKey(compositeKey)],
      "only the invalidated author by-summary sidecar should be re-read after saveAuthorRegistryRecord"
    );
    assert.deepEqual(
      gets.filter((k) => k.startsWith("authors/by-key/") || k.startsWith("authors/by-id/")),
      [],
      "warm follow-up must not re-read bloated by-key or by-id author records when by-summary sidecar exists"
    );
    assert.deepEqual(
      gets.filter((k) => k.startsWith("publishers/by-domain/")),
      [],
      "savePublisherBrandRecord updates the isolate cache directly with 0 follow-up R2 GETs"
    );
    resetDiscoverCacheForTests();
  });

  it("enforces TTL expiry, bounded size, and never caches transient R2 errors on author/brand hot-path caches", async () => {
    resetDiscoverCacheForTests();
    const {
      AUTHOR_CARD_CACHE_HIT_TTL_MS,
      AUTHOR_CARD_CACHE_MISS_TTL_MS,
      AUTHOR_CARD_CACHE_MAX_ENTRIES,
      authorRegistryByCompositeKey,
      lookupAuthorCardSummariesBatch,
    } = await import("../author-registry.ts");
    const {
      PUBLISHER_BRAND_CACHE_HIT_TTL_MS,
      PUBLISHER_BRAND_CACHE_MISS_TTL_MS,
      lookupPublisherBrandBatch,
    } = await import("../publisher-brand.ts");

    const bucket = makeMemoryR2Bucket();
    const dom = "ttl-cache.example";
    const key = authorRegistryByCompositeKey(dom, "Ada Lovelace");
    await bucket.put(key, JSON.stringify({
      schema_version: 2,
      author_id: "bbbbbbbb-2222-4222-8222-222222222222",
      display_name: "Ada Lovelace",
      domain: dom,
      avatar_source_url: "https://ttl-cache.example/ada-1.jpg",
      articles: [],
    }));
    await bucket.put(`publishers/by-domain/${dom}.json`, JSON.stringify({
      schema_version: 1,
      domain: dom,
      site_name: "TTL Press",
      brand_color_hex: "#aa0000",
      svg_style_verified: true,
    }));

    let failReads = true;
    const readCounts = new Map();
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (k, opts) => {
      readCounts.set(k, (readCounts.get(k) || 0) + 1);
      if (failReads) throw new Error("transient_r2_error");
      return origGet(k, opts);
    };

    const env = { CONTENT_BUCKET: bucket };
    const t0 = 1_700_000_000_000;

    // Transient R2 error MUST NOT be cached as a negative hit.
    const errAuthors = await lookupAuthorCardSummariesBatch(env, [{ domain: dom, authorName: "Ada Lovelace" }], { nowMs: t0 });
    assert.equal(errAuthors.get(`${dom}::ada-lovelace`)?.hit, false);
    const errBrands = await lookupPublisherBrandBatch(env, [dom], undefined, { nowMs: t0 });
    assert.equal(errBrands.size, 0);

    failReads = false;
    const hitAuthors = await lookupAuthorCardSummariesBatch(env, [
      { domain: dom, authorName: "Ada Lovelace" },
      { domain: dom, authorName: "Missing Writer" },
    ], { nowMs: t0 + 1 });
    assert.equal(hitAuthors.get(`${dom}::ada-lovelace`)?.hit, true);
    assert.equal(hitAuthors.get(`${dom}::missing-writer`)?.hit, false);
    const hitBrands = await lookupPublisherBrandBatch(env, [dom, "missing-brand.example"], undefined, { nowMs: t0 + 1 });
    assert.equal(hitBrands.get(dom)?.brand_color_hex, "#aa0000");
    assert.equal(hitBrands.has("missing-brand.example"), false);

    // Within miss TTL -> still cached (0 extra reads).
    const beforeMissTtl = readCounts.get(authorRegistryByCompositeKey(dom, "Missing Writer"));
    const beforeBrandMiss = readCounts.get("publishers/by-domain/missing-brand.example.json");
    await lookupAuthorCardSummariesBatch(env, [{ domain: dom, authorName: "Missing Writer" }], { nowMs: t0 + 1 + AUTHOR_CARD_CACHE_MISS_TTL_MS - 1 });
    await lookupPublisherBrandBatch(env, ["missing-brand.example"], undefined, { nowMs: t0 + 1 + PUBLISHER_BRAND_CACHE_MISS_TTL_MS - 1 });
    assert.equal(readCounts.get(authorRegistryByCompositeKey(dom, "Missing Writer")), beforeMissTtl);
    assert.equal(readCounts.get("publishers/by-domain/missing-brand.example.json"), beforeBrandMiss);

    // Past miss TTL -> re-reads R2; hit is still cached!
    const beforeHitAuthor = readCounts.get(key);
    const beforeHitBrand = readCounts.get(`publishers/by-domain/${dom}.json`);
    await lookupAuthorCardSummariesBatch(env, [
      { domain: dom, authorName: "Ada Lovelace" },
      { domain: dom, authorName: "Missing Writer" },
    ], { nowMs: t0 + 1 + AUTHOR_CARD_CACHE_MISS_TTL_MS + 10 });
    await lookupPublisherBrandBatch(env, [dom, "missing-brand.example"], undefined, { nowMs: t0 + 1 + PUBLISHER_BRAND_CACHE_MISS_TTL_MS + 10 });
    assert.equal(readCounts.get(key), beforeHitAuthor, "hit must remain cached past miss TTL");
    assert.equal(readCounts.get(`publishers/by-domain/${dom}.json`), beforeHitBrand, "brand hit must remain cached past miss TTL");
    assert.equal(readCounts.get(authorRegistryByCompositeKey(dom, "Missing Writer")), beforeMissTtl + 1);
    assert.equal(readCounts.get("publishers/by-domain/missing-brand.example.json"), beforeBrandMiss + 1);

    // Past hit TTL -> re-reads R2!
    await lookupAuthorCardSummariesBatch(env, [{ domain: dom, authorName: "Ada Lovelace" }], { nowMs: t0 + 1 + AUTHOR_CARD_CACHE_HIT_TTL_MS + 10 });
    await lookupPublisherBrandBatch(env, [dom], undefined, { nowMs: t0 + 1 + PUBLISHER_BRAND_CACHE_HIT_TTL_MS + 10 });
    assert.equal(readCounts.get(key), beforeHitAuthor + 1);
    assert.equal(readCounts.get(`publishers/by-domain/${dom}.json`), beforeHitBrand + 1);

    // Bounded capacity eviction: inserting MAX + 20 entries evicts oldest.
    const bulkPairs = Array.from({ length: AUTHOR_CARD_CACHE_MAX_ENTRIES + 20 }, (_, i) => ({
      domain: dom,
      authorName: `Bulk Writer ${i}`,
    }));
    await lookupAuthorCardSummariesBatch(env, bulkPairs, { nowMs: t0 + 2 * AUTHOR_CARD_CACHE_HIT_TTL_MS });
    const firstBulkKey = authorRegistryByCompositeKey(dom, "Bulk Writer 0");
    const readsBeforeRecheck = readCounts.get(firstBulkKey);
    await lookupAuthorCardSummariesBatch(env, [{ domain: dom, authorName: "Bulk Writer 0" }], { nowMs: t0 + 2 * AUTHOR_CARD_CACHE_HIT_TTL_MS + 5 });
    assert.equal(readCounts.get(firstBulkKey), readsBeforeRecheck + 1, "oldest entry must have been evicted at capacity");
    resetDiscoverCacheForTests();
  });

  it("reuses conditional-ETag parsed snapshots for publishedReading and readJevBudgetLedger while failing closed on outage or withdrawal", async () => {
    resetDiscoverCacheForTests();
    const { PUBLISHED_READING_KEY, publishedReading } = await import("../public-reading.ts");
    const { recordJevUsageBatch } = await import("../jev.ts");

    const store = new Map();
    let ver = 0;
    const jsonParses = new Map();
    const makeEntry = (key, body) => {
      ver += 1;
      return { key, body, etag: `etag-v${ver}`, version: `ver-${ver}`, size: Buffer.byteLength(body) };
    };
    const r2 = {
      async put(key, body) {
        const text = typeof body === "string" ? body : JSON.stringify(body);
        const entry = makeEntry(key, text);
        store.set(key, entry);
        return { key, etag: entry.etag, version: entry.version, size: entry.size };
      },
      async get(key, options) {
        const entry = store.get(key);
        if (!entry) return null;
        if (options?.onlyIf?.etagDoesNotMatch && options.onlyIf.etagDoesNotMatch === entry.etag) {
          // Real Cloudflare R2 returns metadata-only R2Object (no .json / body) when ETag matches.
          return { key: entry.key, etag: entry.etag, version: entry.version, size: entry.size };
        }
        return {
          key: entry.key,
          etag: entry.etag,
          version: entry.version,
          size: entry.size,
          async json() {
            jsonParses.set(key, (jsonParses.get(key) || 0) + 1);
            return JSON.parse(entry.body);
          },
          async text() {
            return entry.body;
          },
        };
      },
      async delete(key) {
        store.delete(key);
      },
    };

    const now = new Date("2026-12-22T12:00:00.000Z");
    const snapshotV1 = {
      version: 1,
      automated: true,
      podcast_sources_checked: true,
      generated_at: now.toISOString(),
      run_completed_at: now.toISOString(),
      items: [
        {
          id: "art-1",
          canonical_url: "https://martinfowler.com/articles/etag-test.html",
          title: "ETag Test Article",
          summary: "Summary",
          author_name: "Martin Fowler",
          source_name: "martinfowler.com",
          source_domain: "martinfowler.com",
          source_slug: "martinfowler",
          content_kind: "article",
          topics: ["engineering"],
          reading_time_minutes: 8,
          published_at: now.toISOString(),
          discovered_at: now.toISOString(),
          jev_assessed: true,
          jev_triage_action: "pass",
          jev_content_format: "standalone_essay_or_report",
        },
      ],
    };
    await r2.put(PUBLISHED_READING_KEY, JSON.stringify(snapshotV1));
    const env = { CONTENT_BUCKET: r2, DISCOVER_AUTOMATIC_READING: "true" };

    // 1st publishedReading parses JSON once; 2nd reuses parsed snapshot with 0 JSON parses!
    const pub1 = await publishedReading(env);
    assert.equal(pub1?.items.length, 1);
    assert.equal(jsonParses.get(PUBLISHED_READING_KEY), 1);
    const pub2 = await publishedReading(env);
    assert.equal(pub2?.items.length, 1);
    assert.equal(jsonParses.get(PUBLISHED_READING_KEY), 1, "unchanged ETag must skip re-parsing 3.68MB publication JSON");

    // Updated publication (new ETag / withdrawal) is picked up immediately!
    const { readingDigest } = await import("../public-reading.ts");
    await r2.put(PUBLISHED_READING_KEY, JSON.stringify({
      ...snapshotV1,
      withdrawn_article_digests: [readingDigest("https://martinfowler.com/articles/etag-test.html")],
    }));
    const pub3 = await publishedReading(env);
    assert.equal(pub3?.items.length, 0, "withdrawal with new ETag must take effect immediately");
    assert.equal(jsonParses.get(PUBLISHED_READING_KEY), 2);

    // Deletion fails closed (never serves stale cached publication).
    await r2.delete(PUBLISHED_READING_KEY);
    assert.equal(await publishedReading(env), null);

    // Jev budget ledger: 2nd read with unchanged ETag skips parsing 195KB ledger; write invalidates immediately.
    const ledgerKey = "discover/jev-budget/v1/2026-12.json";
    await r2.put(ledgerKey, JSON.stringify({
      month: "2026-12",
      input_tokens: 1000,
      output_tokens: 100,
      estimated_cost_usd: 0.005,
      calls: 1,
      updated_at: now.toISOString(),
      write_ids: ["w1"],
    }));
    const l1 = await readJevBudgetLedger(env, now);
    assert.equal(l1.calls, 1);
    assert.equal(jsonParses.get(ledgerKey), 1);
    const l2 = await readJevBudgetLedger(env, now);
    assert.equal(l2.calls, 1);
    assert.equal(jsonParses.get(ledgerKey), 1, "unchanged ETag must skip re-parsing 195KB Jev budget ledger");

    await recordJevUsageBatch(env, [{ input_tokens: 500, output_tokens: 50 }], now);
    const l3 = await readJevBudgetLedger(env, now);
    assert.equal(l3.calls, 2, "recordJevUsageBatch must invalidate conditional ETag cache");
    resetDiscoverCacheForTests();
  });
});

describe("Discover Jev backlog drain, sourceCategory accuracy, neutral weights & mediaBonus rebalance", () => {
  const makeJevBinding = (assessedLog) => ({
    async run(_model, inputs) {
      const articles = inputs?.state?.articles || {};
      const answers = {};
      for (const [key, art] of Object.entries(articles)) {
        assessedLog.push({ title: art.title, domain: art.source_domain, name: art.source_name });
        answers[`${key}_content_format`] = {
          type: "choice",
          choice: "standalone_essay_or_report",
          confidence: 0.95,
          probabilities: { standalone_essay_or_report: 0.95 },
        };
        answers[`${key}_is_standalone_reading`] = { type: "noul", noul: 0.92 };
        answers[`${key}_is_promotional_dominant`] = { type: "noul", noul: 0.03 };
        answers[`${key}_is_seo_filler_or_repetitive`] = { type: "noul", noul: 0.04 };
        answers[`${key}_has_substantive_information`] = { type: "noul", noul: 0.9 };
        answers[`${key}_fits_canonical_topic`] = { type: "noul", noul: 0.91 };
        answers[`${key}_primary_topic`] = {
          type: "choice",
          choice: "news",
          confidence: 0.88,
          probabilities: { news: 0.88, world: 0.2 },
        };
        answers[`${key}_timeliness_type`] = {
          type: "choice",
          choice: "timely_discussion",
          confidence: 0.86,
          probabilities: { timely_discussion: 0.86, evergreen_deep: 0.1 },
        };
        answers[`${key}_substantive_depth_score`] = {
          type: "score",
          score: 2.5,
          confidence: 0.88,
          legend: { "0": "non-standalone", "1": "brief", "2": "solid", "3": "deep" },
          probabilities: { "0": 0.02, "1": 0.08, "2": 0.35, "3": 0.55 },
        };
      }
      return { model: "jev-1.14.0", answers, usage: { input_tokens: 1500, output_tokens: 0 } };
    },
  });

  it("pre-filters rss-only, non-articles, paywall-held, blocklisted, and non-publicArticleUrl rows before Jev and feed_review_pending", async () => {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    const nowIso = new Date().toISOString();
    const day = nowIso.slice(0, 10);
    const sources = [
      {
        slug: "clean-newsroom",
        name: "Clean Newsroom",
        domain: "cleannews.example.org",
        feedUrl: "https://cleannews.example.org/rss.xml",
        topics: ["news"],
        kind: "publisher",
        sourceCategory: "traditional_media",
        qualityWeight: 0.88,
        typicalReadMinutes: 5,
        adapter: "rss",
        isActive: true,
        dailyCandidateBudget: 10,
      },
      {
        slug: "rss-only-sub",
        name: "Substack Writer",
        domain: "writer.substack.com",
        feedUrl: "https://writer.substack.com/feed",
        topics: ["tech"],
        kind: "newsletter",
        sourceCategory: "substack",
        qualityWeight: 0.86,
        typicalReadMinutes: 8,
        adapter: "rss",
        isActive: true,
        dailyCandidateBudget: 10,
      },
      {
        slug: "apple-podcasts-top-episodes",
        name: "Apple Podcasts Top Episodes",
        domain: "podcasts.apple.com",
        feedUrl: "https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/25/podcast-episodes.json",
        topics: ["culture"],
        kind: "podcast",
        sourceCategory: "podcast_episodes",
        qualityWeight: 0.9,
        typicalReadMinutes: 30,
        adapter: "apple_podcasts_episodes",
        isActive: true,
      },
      {
        slug: "xworkmind-overseas",
        name: "XWorkMind Overseas Bookmarks",
        domain: "xworkmind.com",
        feedUrl: "https://xworkmind.com/en/rankings/articles?sort=bookmarks&zone=overseas",
        topics: ["ai"],
        kind: "curator",
        sourceCategory: "x_articles",
        qualityWeight: 0.88,
        typicalReadMinutes: 8,
        adapter: "xworkmind_ranking",
        isActive: true,
        dailyCandidateBudget: 10,
      },
    ];

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === "https://cleannews.example.org/rss.xml") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel><title>Clean Newsroom</title>
            <item><title>Valid publishable newsroom report</title><link>https://cleannews.example.org/story/valid-report</link><description>Detailed field reporting on clean energy.</description><pubDate>${new Date().toUTCString()}</pubDate></item>
            <item><title>Invalid query article</title><link>https://cleannews.example.org/story/query-report?custom_param=1</link><description>Query param fails publicArticleUrl.</description><pubDate>${new Date().toUTCString()}</pubDate></item>
            <item><title>Owner paywall held link</title><link>https://www.wsj.com/articles/paywalled-story</link><description>Held by owner paywall list.</description><pubDate>${new Date().toUTCString()}</pubDate></item>
            <item><title>Blocklisted link</title><link>https://blocked.example.org/story/denied</link><description>Denied by blocklist.</description><pubDate>${new Date().toUTCString()}</pubDate></item>
          </channel></rss>`,
          { status: 200, headers: { "content-type": "application/rss+xml" } },
        );
      }
      if (target === "https://writer.substack.com/feed") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel><title>Substack Writer</title><generator>Substack</generator>
            <item><title>Substack RSS only essay</title><link>https://writer.substack.com/p/rss-only-essay</link><description>Metadata only essay.</description><pubDate>${new Date().toUTCString()}</pubDate></item>
          </channel></rss>`,
          { status: 200, headers: { "content-type": "application/rss+xml" } },
        );
      }
      if (target.includes("marketingtools.apple.com")) {
        return Response.json({
          feed: {
            results: [
              {
                id: "ep-1",
                kind: "podcast-episodes",
                name: "Deep Podcast Episode One",
                artistName: "Host One",
                url: "https://podcasts.apple.com/us/podcast/show/id12345?i=10001",
                releaseDate: day,
              },
            ],
          },
        });
      }
      if (target.includes("xworkmind.com")) {
        return new Response(
          `<html><body>${" ".repeat(220)}<a title="Deep X Thread Essay" href="/en/rankings/articles/author/1234567890123456"></a>https://x.com/author/status/1234567890123456 Bookmarks 1,200</body></html>`,
          { status: 200, headers: { "content-type": "text/html" } },
        );
      }
      return new Response("Not Found", { status: 404 });
    };

    const assessedLog = [];
    try {
      // 1. With AI disabled in durable capture, feed_review_pending counts ONLY the 1 valid publishable article.
      const pendingSnap = await refreshDiscoverCatalog(
        {
          CONTENT_BUCKET: bucket,
          EXTRACTION_DOMAIN_BLOCKLIST: "blocked.example.org",
        },
        undefined,
        sources,
        { dailyRunDate: day, enrichCovers: false },
      );
      assert.equal(pendingSnap.feed_review_pending, 1, "feed_review_pending must exclude rss-only, non-articles, paywall-held, blocklisted, and non-publicArticleUrl rows");
      assert.ok(
        pendingSnap.items.some((i) => i.source_slug === "rss-only-sub"),
        "RSS metadata capture for rss-only sources must remain intact",
      );

      // 2. With AI enabled, Jev assesses ONLY the 1 publishable article (0 wasted Jev slots).
      const freshBucket = makeMemoryR2Bucket();
      const assessedSnap = await refreshDiscoverCatalog(
        {
          CONTENT_BUCKET: freshBucket,
          AI: makeJevBinding(assessedLog),
          EXTRACTION_DOMAIN_BLOCKLIST: "blocked.example.org",
        },
        undefined,
        sources,
        { dailyRunDate: day, enrichCovers: false },
      );
      assert.deepEqual(
        assessedLog.map((x) => x.title),
        ["Valid publishable newsroom report"],
        "Jev must skip rss-only, x_article, podcast_episode, paywall-held, blocklisted, and non-publicArticleUrl rows",
      );
      assert.equal(assessedSnap.jev_enriched_count, 1);
      assert.equal(assessedSnap.feed_review_pending, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("upgrades first-party http:// RSS links to https:// at intake while keeping publicArticleUrl strictly HTTPS-only", () => {
    const pgSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "paul-graham");
    const dnSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "democracy-now");
    const bbcSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "bbc-news-top");
    const mediagazerSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "mediagazer");
    assert.ok(pgSource && dnSource && bbcSource && mediagazerSource);

    // Direct HTTPS feed first-party links upgrade cleanly to https://
    assert.equal(
      upgradeFirstPartyHttpLink("http://www.paulgraham.com/superlinear.html", pgSource),
      "https://www.paulgraham.com/superlinear.html",
    );
    assert.equal(
      upgradeFirstPartyHttpLink("http://www.democracynow.org/2026/12/23/headlines", dnSource),
      "https://www.democracynow.org/2026/12/23/headlines",
    );
    assert.equal(
      upgradeFirstPartyHttpLink("http://www.bbc.co.uk/news/articles/c12345", bbcSource),
      "https://www.bbc.co.uk/news/articles/c12345",
    );
    // Known first-party HTTPS publishers via link aggregators also upgrade cleanly
    assert.equal(
      upgradeFirstPartyHttpLink("http://www.cnn.com/2026/12/23/world/example/index.html", mediagazerSource),
      "https://www.cnn.com/2026/12/23/world/example/index.html",
    );
    // Unknown third-party http:// host stays un-upgraded and fails publicArticleUrl()
    const unknownHttp = upgradeFirstPartyHttpLink("http://unknown-cleartext.example/post/1", mediagazerSource);
    assert.equal(unknownHttp, "http://unknown-cleartext.example/post/1");
    assert.equal(publicArticleUrl(unknownHttp), false, "publicArticleUrl must remain strictly HTTPS-only");

    // End-to-end parseRssOrAtomFeed verification on Paul Graham RSS with http:// links
    const pgRss = `<?xml version="1.0"?><rss version="2.0"><channel><title>Paul Graham</title>
      <item><title>Superlinear Returns</title><link>http://www.paulgraham.com/superlinear.html</link><description>An essay on compounding performance.</description><pubDate>Mon, 21 Dec 2026 10:00:00 GMT</pubDate></item>
    </channel></rss>`;
    const parsed = parseRssOrAtomFeed(pgRss, pgSource, "2026-12-23T12:00:00Z");
    assert.equal(parsed.length, 1);
    assert.equal(parsed[0].canonical_url, "https://www.paulgraham.com/superlinear.html");
    assert.equal(publicArticleUrl(parsed[0].canonical_url), true);
  });

  it("prioritizes >= 75% fresh publishable items, preserves backfill priority tiers, blocks aggregator spoofing, removes coverDiff hard-sort, and excludes rss-only from article budgets", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-23T12:00:00.000Z");
    const day1 = "2026-12-22";
    const day2 = "2026-12-23";
    const realNow = Date.now;
    Date.now = () => nowMs;

    // 1. allocateDiscoverSourceCandidateBudgets excludes rss-only when excludeRssOnly is true.
    const mixedSources = [
      ...Array.from({ length: 10 }, (_, i) => ({
        slug: `rss-sub-${i}`,
        name: `Sub ${i}`,
        domain: `sub-${i}.substack.com`,
        feedUrl: `https://sub-${i}.substack.com/feed`,
        topics: ["tech"],
        kind: "newsletter",
        sourceCategory: "substack",
        qualityWeight: 0.88,
        typicalReadMinutes: 8,
        dailyCandidateBudget: 35,
      })),
      ...Array.from({ length: 30 }, (_, i) => ({
        slug: `news-${i}`,
        name: `News ${i}`,
        domain: `news-${i}.example.org`,
        feedUrl: `https://news-${i}.example.org/rss`,
        topics: ["news"],
        kind: "publisher",
        sourceCategory: "traditional_media",
        qualityWeight: 0.88,
        typicalReadMinutes: 5,
        dailyCandidateBudget: 35,
      })),
    ];
    const withoutRssOnly = allocateDiscoverSourceCandidateBudgets(mixedSources, 700, 0, { excludeRssOnly: true });
    for (let i = 0; i < 10; i += 1) {
      assert.equal(withoutRssOnly.get(`rss-sub-${i}`), 0, "rss-only source must receive 0 article budget when excludeRssOnly=true");
    }
    const articleBudgetSum = Array.from({ length: 30 }, (_, i) => withoutRssOnly.get(`news-${i}`)).reduce((a, b) => a + b, 0);
    assert.equal(articleBudgetSum, 700, "100% of 700 article slots must go to non-rss-only sources");

    // 2. Live durable refresh test: Day 1 builds backlog (600 old 2020 archive + 200 unreviewed aggregator),
    //    Day 2 brings 600 fresh (<=7d) coverless major-media articles alongside that backlog.
    const majorSource = {
      slug: "major-coverless",
      name: "Major Coverless News",
      domain: "major-news.example.org",
      feedUrl: "https://major-news.example.org/rss.xml",
      topics: ["world"],
      kind: "publisher",
      sourceCategory: "traditional_media",
      qualityWeight: 0.88,
      typicalReadMinutes: 5,
      adapter: "rss",
      isActive: true,
      dailyCandidateBudget: 35,
    };
    const archiveSource = {
      slug: "old-archive",
      name: "Old Archive Journal",
      domain: "old-archive.example.org",
      feedUrl: "https://old-archive.example.org/rss.xml",
      topics: ["history"],
      kind: "publisher",
      sourceCategory: "traditional_media",
      qualityWeight: 0.9,
      typicalReadMinutes: 14,
      adapter: "rss",
      isActive: true,
      dailyCandidateBudget: 35,
    };
    const aggregatorSource = {
      slug: "agg-kagi-like",
      name: "Small Web Aggregator",
      domain: "agg.example.org",
      feedUrl: "https://agg.example.org/rss.xml",
      topics: ["tech"],
      kind: "curator",
      sourceCategory: "independent_blog",
      qualityWeight: 0.9,
      typicalReadMinutes: 6,
      adapter: "rss",
      isActive: true,
      isLinkAggregator: true,
      dailyCandidateBudget: 35,
    };

    const makeFeed = (title, itemsXml) =>
      `<?xml version="1.0"?><rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/"><channel><title>${title}</title>${itemsXml}</channel></rss>`;

    let isDay2 = false;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === archiveSource.feedUrl) {
        const itemsXml = Array.from({ length: 600 }, (_, i) =>
          `<item><title>Archive Essay 2020 Number ${i}</title><link>https://old-archive.example.org/essays/2020-${i}</link><description>Historical essay ${i} from 2020.</description><pubDate>${new Date(Date.parse("2020-06-01T12:00:00Z") + i * 60_000).toUTCString()}</pubDate><media:content url="https://old-archive.example.org/img/a-${i}_1200x675.jpg" width="1200" height="675" /></item>`,
        ).join("");
        return new Response(makeFeed("Old Archive", itemsXml), { status: 200, headers: { etag: '"arch-v1"' } });
      }
      if (target === aggregatorSource.feedUrl) {
        // Illustrated unreviewed third-party blogs trying to spoof firstPartyArticle via overwritten source_domain
        const itemsXml = Array.from({ length: 120 }, (_, i) =>
          `<item><title>Unreviewed Illustrated Aggregator Post ${i}</title><link>https://obscure-indie-${i}.example.net/posts/${i}</link><description>Unreviewed link ${i}.</description><pubDate>${new Date(nowMs - (i + 1) * 60_000).toUTCString()}</pubDate><media:content url="https://obscure-indie-${i}.example.net/cover_1200x675.jpg" width="1200" height="675" /></item>`,
        ).join("");
        return new Response(makeFeed("Small Web Aggregator", itemsXml), { status: 200, headers: { etag: '"agg-v1"' } });
      }
      if (target === majorSource.feedUrl) {
        if (!isDay2) {
          return new Response(makeFeed("Major Coverless News", ""), { status: 200, headers: { etag: '"maj-v1"' } });
        }
        // 600 fresh (<= 7d) coverless major-media articles arriving on Day 2
        const itemsXml = Array.from({ length: 600 }, (_, i) =>
          `<item><title>Fresh Coverless Breaking Report ${i}</title><link>https://major-news.example.org/world/fresh-${i}</link><description>Fresh reporting ${i} without RSS thumbnail.</description><pubDate>${new Date(nowMs - (i + 1) * 60_000).toUTCString()}</pubDate></item>`,
        ).join("");
        return new Response(makeFeed("Major Coverless News", itemsXml), { status: 200, headers: { etag: '"maj-v2"' } });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const bucket = makeMemoryR2Bucket();
      // Day 1 with AI disabled stages all 600 archive + 120 unreviewed aggregator items as unassessed backlog.
      const snap1 = await refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket },
        undefined,
        [majorSource, archiveSource, aggregatorSource],
        { dailyRunDate: day1, enrichCovers: false },
      );
      assert.equal(snap1.feed_review_pending, 720);

      // Day 2 brings 600 fresh coverless major-media articles + AI enabled (700-slot cap).
      isDay2 = true;
      const assessedDay2 = [];
      const snap2 = await refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket, AI: makeJevBinding(assessedDay2) },
        undefined,
        [majorSource, archiveSource, aggregatorSource],
        { dailyRunDate: day2, enrichCovers: false },
      );
      assert.equal(snap2.jev_enriched_count, 700);
      const freshMajorAssessed = assessedDay2.filter((x) => x.title.startsWith("Fresh Coverless Breaking Report")).length;
      const archiveAssessed = assessedDay2.filter((x) => x.title.startsWith("Archive Essay 2020")).length;
      const unreviewedAggAssessed = assessedDay2.filter((x) => x.title.startsWith("Unreviewed Illustrated Aggregator")).length;
      assert.ok(
        freshMajorAssessed >= 525,
        `Fresh (<=7d) coverless major media must receive >= 75% (>=525/700) of Jev slots, got ${freshMajorAssessed}`,
      );
      assert.ok(
        archiveAssessed >= 100,
        `Publishable Tier-2 archive backfill must still drain forward inside the 25% backfill lane, got ${archiveAssessed}`,
      );
      assert.equal(
        unreviewedAggAssessed,
        0,
        `Unreviewed illustrated aggregator links must not spoof firstPartyArticle or jump ahead of publishable Tier-2 backfill, got ${unreviewedAggAssessed}`,
      );
    } finally {
      globalThis.fetch = originalFetch;
      Date.now = realNow;
    }
  });

  it("classifies 10 flagship publishers as traditional_media, 10 niche FeedsBar blogs as independent_blog, flattens FeedsBar qualityWeight <= 0.90, and propagates through sync & merge", () => {
    const bySlug = new Map(CURATED_DISCOVER_SOURCES.map((s) => [s.slug, s]));
    const byDomain = new Map(CURATED_DISCOVER_SOURCES.map((s) => [s.domain, s]));

    const flagships = [
      "mit-tech-review",
      "guardian-long-read",
      "aeon",
      "psyche",
      "quanta-magazine",
      "works-in-progress",
      "noema",
      "asimov-press",
      "nautilus",
      "asterisk",
    ];
    for (const slug of flagships) {
      const src = bySlug.get(slug);
      assert.ok(src, `Missing flagship source ${slug}`);
      assert.equal(src.sourceCategory, "traditional_media", `${slug} must explicitly be traditional_media`);
      if (slug !== "asimov-press") {
        assert.equal(resolveDiscoverSourceCategory(src), "traditional_media", `${slug} catalog sync must emit traditional_media`);
      }
    }

    const nicheIndependentDomains = [
      "smittenkitchen.com",
      "101cookbooks.com",
      "twocoatsofpaint.com",
      "angrymetalguy.com",
      "aquariumdrunkard.com",
      "thisiscolossal.com",
      "centauri-dreams.org",
      "latent.space",
      "pudding.cool",
      "volts.wtf",
    ];
    for (const domain of nicheIndependentDomains) {
      const src = byDomain.get(domain);
      assert.ok(src, `Missing niche FeedsBar source for ${domain}`);
      assert.equal(src.sourceCategory, "independent_blog", `${domain} must be reclassified to independent_blog`);
    }

    // Every bulk-imported FeedsBar Signal 500 entry must have flattened neutral qualityWeight <= 0.90.
    const feedsBar = CURATED_DISCOVER_SOURCES.filter(
      (s) => s.validationProvenance === "feedsbar_signal500_ccby40_live_validated_2026-12-10",
    );
    assert.ok(feedsBar.length >= 60);
    for (const src of feedsBar) {
      assert.ok(
        src.qualityWeight <= 0.9,
        `FeedsBar Signal 500 source ${src.slug} qualityWeight ${src.qualityWeight} must be <= 0.90`,
      );
    }

    // mergeDiscoverSourceDirectories preserves explicit curated traditional_media over stale PG independent_blog,
    // preserves explicit curated independent_blog over stale PG traditional_media, and keeps substack tightening.
    const aeon = bySlug.get("aeon");
    const smitten = byDomain.get("smittenkitchen.com");
    const merged = mergeDiscoverSourceDirectories([aeon, smitten], [
      {
        slug: "aeon",
        name: "Aeon",
        domain: "aeon.co",
        feed_url: aeon.feedUrl,
        adapter: "rss",
        source_category: "independent_blog",
        is_active: true,
        is_withdrawn: false,
      },
      {
        slug: "smitten-kitchen",
        name: "Smitten Kitchen",
        domain: "smittenkitchen.com",
        feed_url: smitten.feedUrl,
        adapter: "rss",
        source_category: "traditional_media",
        is_active: true,
        is_withdrawn: false,
      },
    ]);
    assert.equal(merged.find((s) => s.slug === "aeon")?.sourceCategory, "traditional_media");
    assert.equal(merged.find((s) => s.slug === "smitten-kitchen")?.sourceCategory, "independent_blog");

    // ordinaryRecommendationPublishers admits the 10 flagships (5% cap) and excludes the 10 niche blogs (2/day cap).
    const ordinary = ordinaryRecommendationPublishers(CURATED_DISCOVER_SOURCES);
    for (const host of ["technologyreview.com", "theguardian.com", "aeon.co", "psyche.co", "quantamagazine.org", "worksinprogress.co", "noemamag.com", "nautil.us", "asteriskmag.com"]) {
      assert.equal(ordinary.has(host), true, `${host} must be in ordinaryRecommendationPublishers`);
    }
    for (const host of nicheIndependentDomains) {
      assert.equal(ordinary.has(host), false, `${host} must be excluded from ordinaryRecommendationPublishers (2/day cap)`);
    }

    // Verify ADR-0299 2/day independent cap applies to reclassified niche FeedsBar blogs while flagship gets 5% ordinary cap.
    const day = "2026-12-23";
    const slate = [
      ...Array.from({ length: 5 }, (_, i) => ({ canonical_url: `https://worksinprogress.co/issue/essay-${i}` })),
      ...Array.from({ length: 5 }, (_, i) => ({ canonical_url: `https://smittenkitchen.com/2026/12/recipe-${i}` })),
      ...Array.from({ length: 100 }, (_, i) => ({ canonical_url: `https://ordinary-${i}.example.org/article/story` })),
    ];
    const recs = buildDiscoverRecommendations(slate, day, ordinary);
    const wipCount = recs.keys.filter((k) => k.includes("worksinprogress.co")).length;
    const smittenCount = recs.keys.filter((k) => k.includes("smittenkitchen.com")).length;
    assert.equal(wipCount, 5, "flagship traditional_media publisher worksinprogress.co must get 5% ordinary cap (not 2/day)");
    assert.equal(smittenCount, 2, "reclassified independent_blog smittenkitchen.com must be capped to 2/day");
  });

  it("rebalances mediaBonus to 0.025 so missing covers no longer outweigh +0.15 Jev quality while keeping a gentle cover tiebreaker", () => {
    const nowMs = Date.parse("2026-12-23T12:00:00.000Z");
    const pubIso = new Date(nowMs - 2 * 3_600_000).toISOString();
    const base = {
      summary: "Substantive reporting.",
      author_name: "Reporter",
      author_slug: "reporter",
      detected_language: "en",
      topics: ["world"],
      reading_time_minutes: 6,
      word_count: 1350,
      published_at: pubIso,
      discovered_at: pubIso,
      quality_weight: 0.88,
      jev_assessed: true,
      jev_assessed_at: pubIso,
      jev_intel_version: "article_intel_v3",
      jev_content_format: "standalone_essay_or_report",
      jev_standalone_prob: 0.94,
      jev_triage_action: "pass",
      jev_timeliness_type: "timely_discussion",
    };
    const coverlessHighQuality = {
      ...base,
      id: "coverless-high",
      canonical_url: "https://aljazeera.com/news/2026/12/23/high-quality",
      title: "High Quality Coverless Dispatch",
      source_slug: "al-jazeera",
      source_name: "Al Jazeera",
      source_domain: "aljazeera.com",
      cover_image_url: null,
      jev_composite_score: 0.85,
    };
    const illustratedLowerQuality = {
      ...base,
      id: "illustrated-low",
      canonical_url: "https://time.com/article/2026/12/23/lower-quality",
      title: "Lower Quality Illustrated Post",
      source_slug: "time-magazine",
      source_name: "TIME",
      source_domain: "time.com",
      cover_image_url: "https://time.com/img/hero_1200x675.jpg",
      cover_image_width: 1200,
      cover_image_height: 675,
      cover_image_probed: true,
      jev_composite_score: 0.7,
    };
    const illustratedSameQuality = {
      ...illustratedLowerQuality,
      id: "illustrated-same",
      canonical_url: "https://cbsnews.com/news/2026-12-23-same-quality",
      source_slug: "cbs-news",
      source_name: "CBS News",
      source_domain: "cbsnews.com",
      cover_image_url: "https://cbsnews.com/img/hero_1200x675.jpg",
      jev_composite_score: 0.85,
    };
    const ranked = buildSectionItems("top_picks", [illustratedLowerQuality, coverlessHighQuality, illustratedSameQuality], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.deepEqual(
      ranked.map((r) => r.item.id),
      ["illustrated-same", "coverless-high", "illustrated-low"],
      "coverless +0.15 Jev quality must outrank illustrated lower-quality item, while equal quality keeps soft +0.025 cover tiebreaker",
    );
    const bonusDelta = Number((ranked[0].score - ranked[1].score).toFixed(4));
    assert.ok(bonusDelta >= 0.024 && bonusDelta <= 0.026, `Expected mediaBonus ~0.025, got ${bonusDelta}`);
  });
});
