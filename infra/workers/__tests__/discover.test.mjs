import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, it } from "node:test";

import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import {
  CURATED_DISCOVER_SOURCES,
  DISCOVER_CADENCE_HOURS,
  VALID_DISCOVER_SECTIONS,
  allocateDiscoverSourceCandidateBudgets,
  applyPublisherDiversityCap,
  applySignalToProfile,
  buildSectionItems,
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
  mergeDiscoverSourceDirectories,
  rankRelatedArticles,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
  stableArticleId,
} from "../discover.ts";
import { buildCompleteDiscoverSourceAccessRegistry } from "../discover-source-registry.ts";
import {
  extractXPostOrArticleViaFxTwitter,
  handleWebExtract,
  isFirecrawlCloudEndpoint,
  parseXStatusUrl,
  resolveFirecrawlLocalScrapeUrl,
} from "../extract.ts";
import { callJevSystemOne, readJevBudgetLedger } from "../jev.ts";
import { handleDiscoverUserSignalQueue } from "../discover-catalog-sync.ts";

function makeMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const raw = store.get(key);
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
      store.set(key, typeof value === "string" ? value : String(value));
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


  it("includes the Issue 12 Matter regression sources in the Worker source directory", () => {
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

  it("registers every active free entrance and explicitly excludes paid/unverified discovery paths", () => {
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

    for (const slug of ["nytimes-homepage", "new-yorker-everything", "fortune", "index-reuters", "index-ap"]) {
      assert.equal(bySlug.get(slug)?.status, "candidate_unverified");
    }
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
    bucket.put = async (key, value) => {
      if (key.startsWith("discover/pg_sync_outbox/")) throw new Error("temporary R2 write failure");
      return originalPut(key, value);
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
        { dailyRunDate: "2026-12-10", force: true, enrichCovers: false }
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
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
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
    try {
      setContainerFetchForTests(async (request) => {
        const path = new URL(request.url).pathname;
        seen.push({
          path,
          authorization: request.headers.get("Authorization"),
          projection: request.headers.get("X-ReaderPod-Discover-Projection"),
          secret: request.headers.get("X-Worker-Secret"),
          forwardedUser: request.headers.get("X-ReaderPod-Api-User-Id"),
        });
        return Response.json(path.includes("/sections/") ? djangoSectionPayload : djangoFeedPayload);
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
      assert.equal(resp.headers.get("Cache-Control"), "private, max-age=60");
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

      setContainerFetchForTests(async () => Response.json({ error: "cold" }, { status: 503 }));
      const fallbackResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(fallbackResp.status, 200);
      const fallbackPayload = await fallbackResp.json();
      assert.equal(fallbackPayload.ranking_engine, "sql_rules_hybrid");
    } finally {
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
    try {
      setContainerFetchForTests(async (request) => {
        seen.push({ path: new URL(request.url).pathname, search: new URL(request.url).search });
        return Response.json(backendPayload);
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
      assert.equal(resp.headers.get("Cache-Control"), "private, max-age=60");
      const payload = await resp.json();
      assert.equal(payload.cards[0].canonical_url, backendCanonical);
      assert.equal(payload.cards[0].catalog_item_id, backendStableId);
      assert.equal(payload.items[0].article_id, backendStableId);
      assert.equal(seen[0]?.path, "/v1/discover/related");
      assert.ok(seen[0]?.search.includes("url=https"));

      setContainerFetchForTests(async () => Response.json({ ...backendPayload, cards: [], items: [] }));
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

      setContainerFetchForTests(async () => Response.json({ error: "cold" }, { status: 503 }));
      const fallbackResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(fallbackResp.status, 200);
      assert.equal(fallbackResp.headers.get("Cache-Control"), "private, max-age=60");
      assert.equal(fallbackResp.headers.get("Vary"), "Authorization");
      const fallbackPayload = await fallbackResp.json();
      assert.equal(fallbackPayload.ranking_engine, "sql_rules_hybrid");
    } finally {
      setContainerFetchForTests(null);
    }
  });

  it("GET /v1/discover/feed returns all 6 sections with diversity cap and GET /v1/discover/sections/:slug paginates", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));

    const feedResp = await worker.fetch(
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

    // Deep reads should prioritize >= 10 min articles; 5-min reads should prioritize <= 6 min
    const deepSection = feed.sections.find((s) => s.slug === "deep_reads");
    const fiveMinSection = feed.sections.find((s) => s.slug === "five_min_reads");
    assert.ok(deepSection.cards[0].reading_time_minutes >= 10);
    assert.ok(fiveMinSection.cards[0].reading_time_minutes <= 6);

    // Section pagination + 404 on unknown slug
    const page1 = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/sections/deep_reads?limit=3&cursor=0"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(page1.status, 200);
    const page1Json = await page1.json();
    assert.equal(page1Json.cards.length, 3);
    assert.equal(page1Json.next_cursor, "3");

    const badSection = await worker.fetch(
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
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ item_url: "https://aeon.co/x", signal: "invalid_type" }),
        }),
        { CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(badSig.status, 400);
    } finally {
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
      const response = await worker.fetch(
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
    assert.equal(resp.status, 202);
    assert.equal(bucket.store.has("discover/signals/forged_user.json"), false);

    const feedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=forged_user"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    const feed = await feedResp.json();
    assert.equal(feed.personalization_state, "cold_start_anonymous");
    assert.ok((feedResp.headers.get("Cache-Control") || "").startsWith("public, max-age=300"));

    const relatedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(relatedResp.status, 200);
    assert.equal(relatedResp.headers.get("Vary"), "Authorization");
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

    const resp = await worker.fetch(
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
      const rulesResp = await worker.fetch(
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
      const jevResp = await worker.fetch(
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

  it("enables XWorkMind parsing, Apple Podcasts episode parsing, 24h daily cron idempotency, and zero paid search", async () => {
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
          headers: { "Content-Type": "application/json" },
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

  it("calls Firecrawl Local /v2/scrape (with Bearer token) on thin Stage 1 SPA pages and rejects cloud hosts", async () => {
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

    const originalFetch = globalThis.fetch;
    const calls = [];
    globalThis.fetch = async (input, init) => {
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
    };

    try {
      const resp = await handleWebExtract(
        new Request("https://api.readerpod.app/v1/extract", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://spa-target.example.org/essay", context: "discover" }),
        }),
        {
          FIRECRAWL_LOCAL_URL: "http://firecrawl-local.internal:3002",
          FIRECRAWL_LOCAL_TOKEN: "local-container-token",
        }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.extractor_provider, "firecrawl_local");
      assert.equal(data.title, "Firecrawl Local V2 Rendered Essay");
      const localCall = calls.find((c) => c.url.startsWith("http://firecrawl-local.internal:3002"));
      assert.ok(localCall, "Expected Stage 2a Firecrawl Local v2 request");
      assert.equal(localCall.url, "http://firecrawl-local.internal:3002/v2/scrape");
      assert.equal(localCall.headers.Authorization, "Bearer local-container-token");
      const parsedBody = JSON.parse(String(localCall.body));
      assert.equal(parsedBody.url, "https://spa-target.example.org/essay");
      assert.deepEqual(parsedBody.formats, ["html", "markdown"]);
      assert.equal(parsedBody.onlyMainContent, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("pull-to-refresh (refresh=1) reloads fresh R2 snapshot without blocking on upstream source scrapes and returns Cache-Control: no-store", async () => {
    const bucket = makeMemoryR2Bucket();
    const nowIso = new Date().toISOString();
    const makeItem = (idx, title) => ({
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
      const r1 = await worker.fetch(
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
      const r2 = await worker.fetch(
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
    const nowMs = Date.now();
    const mixedCatalog = [
      ...buildSyntheticSnapshot().items.slice(0, 6),
      {
        id: "no-cover-pg",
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
      ranked[0].score - ranked[1].score > 0.2,
      `evergreen score should not collapse with age: ${ranked[0].score} vs ${ranked[1].score}`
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
        jev_assessed: true,
        jev_triage_action: "suppress_from_discover",
      }
    );
    snapshot.item_count = snapshot.items.length;
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const resp = await worker.fetch(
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
    const response = await worker.fetch(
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
  const response = await worker.fetch(new Request("https://api.readerpod.app/v1/discover/feed"),env,{waitUntil(){}});
  const payload = await response.json();
  const cards = payload.sections.flatMap(s=>s.cards);
  assert.equal(payload.item_count,1);
  assert.deepEqual([...new Set(cards.map(c=>c.canonical_url))],[url]);
  assert.equal((await (await bucket.get("discover/catalog_v1.json")).json()).items.length,catalog.items.length);
  resetDiscoverCacheForTests();
});
