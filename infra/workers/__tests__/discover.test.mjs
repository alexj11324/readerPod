import { verifiedLinkedProductFixture, verifiedProductFixture } from "./fixtures/verified-product.mjs";
import { directOwnerReply, mountDirectHome, withDistinctPublishers } from "./fixtures/direct-home.mjs";
import { readingDigest } from "../public-reading.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";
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
  mergeBackendPersonalizedDiscoverFeed,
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

const linkedOwnerPath="/v1/internal/users/session/initialize-v1";
const fixtureDjangoArtifact="d".repeat(64);
function withFixturePair(env) {
  return {...env,WORKER_SHARED_SECRET:env.WORKER_SHARED_SECRET??"fixture-only",
    RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:fixtureDjangoArtifact};
}
function pairedFixtureResponse(response) {
  const headers=new Headers(response.headers);
  if(!headers.has("X-ReaderPod-Django-Artifact"))
    headers.set("X-ReaderPod-Django-Artifact",fixtureDjangoArtifact);
  return new Response(response.body,{status:response.status,headers});
}
async function exactExistingFixtureOwner(req,actor) {
  assert.equal(req.method,"POST");
  assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),actor);
  assert.equal(req.headers.get("X-ReaderPod-Expected-Django-Artifact"),fixtureDjangoArtifact);
  assert.equal(await req.text(),"{}");
  return pairedFixtureResponse(Response.json({policy:"readerpod-account-v1",ready:true},{
    headers:{"Cache-Control":"private, no-store"},
  }));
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
    jev_assessed: true, jev_assessed_at: new Date().toISOString(), jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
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
    for (const slug of ["fortune", "index-reuters", "index-ap"]) {
      assert.equal(bySlug.get(slug)?.status, "active_legacy_unrevalidated");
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


  it("retains the full lawful catalog past 2500 during a conditional refresh", async () => {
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
      const retained = Array.from({ length: 2503 }, (_, i) => ({
        ...seed.items[0], id: `retained-${i}`,
        canonical_url: `https://www.quantamagazine.org/archive-story-${i}/`,
        published_at: i === 2 ? newest : older,
        discovered_at: older,
      }));
      const withdrawn = { ...retained[0], id: "inactive-previous", source_slug: "withdrawn-fixture",
        canonical_url: "https://www.quantamagazine.org/withdrawn-fixture/" };
      await bucket.put("discover/catalog_v1.json", JSON.stringify({ ...seed, items: [...retained, withdrawn] }));
      resetDiscoverCacheForTests();
      globalThis.fetch = async input => feed(input) === source.feedUrl
        ? new Response(null, { status: 304 }) : new Response("Not Found", { status: 404 });
      const result = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, [source], options);
      const expected = [retained[2], ...retained.filter((_, i) => i !== 2)].map(x => x.id);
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

  it("signed Home admits one verified owner window, no independent Django cards or forged account",async()=>{
    const snap=buildVariedSnapshot(41);
    const bucket=makeMemoryR2Bucket();
    const direct=await mountDirectHome(bucket,snap);
    const savedFetch=globalThis.fetch;globalThis.fetch=direct.grant.verify;
    const bearer={Authorization:"Bearer clerk-test-token","X-ReaderPod-Api-User-Id":"forged",
      "X-ReaderPod-Discover-Projection":"forged", "X-Worker-Secret":"forged"};
    const owner="signed-user-fixture";let mounted=0, malformed=false;
    try{
      setClerkJwtVerifierForTests(async token=>token==="clerk-test-token"?{ok:true,sub:owner}:{ok:false});
      setContainerFetchForTests(async req=>{
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,owner);
        if(isFixtureExposure(req))return pairedFixtureResponse(await fixtureDiverseExposure(req));
        mounted++;
        assert.equal(new URL(req.url).search,"");
        assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),owner);
        assert.equal(req.headers.get("X-Worker-Secret"),"fixture-only");
        assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"),"owner-window");
        if(!malformed)return pairedFixtureResponse(directOwnerReply(req,{state:"personalized",topics:["ai"]}));
        const proof=directOwnerReply(req);
        return pairedFixtureResponse(Response.json({sections:[{section_key:"for_you",cards:[snap.items[0]]}],
          personalization_state:"personalized",preferred_topics:["ai"]},{headers:proof.headers}));
      });
      const visit=()=>worker.fetch(new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=20",{headers:bearer}),withFixturePair(direct.env),{waitUntil(){}});
      const good=await visit();assert.equal(good.status,200);assert.equal(mounted,1);
      assert.equal(good.headers.get("Cache-Control"),"private, no-store");
      assert.equal(good.headers.get("Vary"),"Authorization");
      const payload=await good.json();
      assert.equal(payload.home_history_policy,"meaningful-v1");
      assert(payload.sections.flatMap(s=>s.cards).length>0);
      assert(payload.sections.some(s=>s.section_key==="deep_reads"));
      malformed=true;
      const rejected=await visit();assert.equal(rejected.status,503);assert.equal(mounted,2);
      assert.deepEqual(await rejected.json(),{code:"discover_selection_unavailable"});
    }finally{globalThis.fetch=savedFetch;setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);}
  });

  it("authenticated GET /v1/discover/related uses Django PostgreSQL recall with stable client identity", async () => {
    const signedFetch=verifiedProductFixture(worker,setClerkJwtVerifierForTests,{actor:"fixture-signed-reader",token:"clerk-test-token"});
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
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"fixture-signed-reader");
        seen.push({ path: new URL(request.url).pathname, search: new URL(request.url).search });
        return pairedFixtureResponse(privateSelectionFixture(backendPayload));
      });
      const resp = await signedFetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fexample.com%2Fanchor&title=CHIP%20Act&limit=6", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        withFixturePair({CONTENT_BUCKET:bucket}),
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

      setContainerFetchForTests(async req=>new URL(req.url).pathname===linkedOwnerPath
        ? exactExistingFixtureOwner(req,"fixture-signed-reader")
        : pairedFixtureResponse(privateSelectionFixture({...backendPayload,cards:[],items:[]})));
      const emptyResp = await signedFetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fexample.com%2Fanchor&limit=6", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        withFixturePair({CONTENT_BUCKET:bucket}),
        { waitUntil() {} }
      );
      assert.equal(emptyResp.status, 200);
      const emptyPayload = await emptyResp.json();
      assert.deepEqual(emptyPayload.cards, [], "an authoritative empty PostgreSQL result must not fall back to undismissed R2 cards");

      setContainerFetchForTests(async req=>new URL(req.url).pathname===linkedOwnerPath
        ? exactExistingFixtureOwner(req,"fixture-signed-reader")
        : Response.json({error:"cold"},{status:503}));
      const fallbackResp = await signedFetch(
        new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3", {
          headers: { Authorization: "Bearer clerk-test-token" },
        }),
        withFixturePair({CONTENT_BUCKET:bucket}),
        { waitUntil() {} }
      );
      assert.equal(fallbackResp.status, 503);
      assert.equal(fallbackResp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(fallbackResp.headers.get("Vary"), "Authorization");
      assert.deepEqual(await fallbackResp.json(), {code:"discover_selection_unavailable"});
    } finally {
      setContainerFetchForTests(null);
    }
  });

  it("GET /v1/discover/feed owns every displayed section", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildVariedSnapshot()));

    const result = await signedHomeFixture(buildVariedSnapshot(),"feed?topics=ai,science");
    const feedResp={status:result.status,json:async()=>result.body};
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

  });

  it("POST /v1/discover/signals records feedback into R2 and personalizes subsequent feeds", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(buildSyntheticSnapshot()));
    const direct=await mountDirectHome(bucket,withDistinctPublishers(buildSyntheticSnapshot(),40));
    const prevFetch=globalThis.fetch; globalThis.fetch=direct.grant.verify;
    const replicatedDismissals=new Set(), pending=[];
    const signalContext={waitUntil(task){pending.push(task);}};
    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-user-abc-token" ? { ok: true, sub: "user_abc" } : { ok: false, reason: "invalid" }
      );
      setContainerFetchForTests(async req=>{
        const path=new URL(req.url).pathname;
        if(path===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_abc");
        assert.equal(path,"/v1/discover/signals");
        assert.equal(req.headers.get("Authorization"),"Bearer clerk-user-abc-token");
        const verified=await req.json();
        if(verified.signal==="dismiss")replicatedDismissals.add(readingDigest(canonicalizeUrl(verified.item_url)));
        return Response.json({accepted:true},{status:202});
      });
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
        withFixturePair({CONTENT_BUCKET:bucket}),
        signalContext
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
        withFixturePair({CONTENT_BUCKET:bucket}),
        signalContext
      );
      assert.equal(saveResp.status, 202);
      await Promise.all(pending);
      assert.equal(replicatedDismissals.size,1);

      const offlineFeed = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed", { headers: authHeaders }),
        { CONTENT_BUCKET: bucket }, { waitUntil() {} },
      );
      assert.equal(offlineFeed.status, 503, "no silent missing-backend downgrade");
      assert.equal(offlineFeed.headers.get("Cache-Control"), "private, no-store");
      setContainerFetchForTests(async req=>{
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_abc");
        if(isFixtureExposure(req))return pairedFixtureResponse(await fixtureDiverseExposure(req));
        const keys=req.headers.get("X-ReaderPod-Discover-Window").split(",");
        const excluded=keys.flatMap((key,index)=>replicatedDismissals.has(key)?[index]:[]).join(",")||"-";
        return pairedFixtureResponse(directOwnerReply(req,{state:"personalized",topics:["philosophy"],excluded}));
      });
      const feedResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=20&user_id=spoofed_user", {
          headers: { Authorization: "Bearer clerk-user-abc-token" },
        }),
        withFixturePair(direct.env),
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
        withFixturePair({CONTENT_BUCKET:bucket}),
        { waitUntil() {} }
      );
      assert.equal(badSig.status, 400);
    } finally {
      globalThis.fetch=prevFetch;
      setContainerFetchForTests(null);
      setClerkJwtVerifierForTests(null);
    }
  });



  it("rejects a raw-only stale R2 snapshot without user-triggered upstream crawls", async () => {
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
      const response = await verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests)(
        new Request("https://api.readerpod.app/v1/discover/feed"),
        { CONTENT_BUCKET: bucket, DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true", WORKER_SHARED_SECRET:"fixture-only" },
        { waitUntil() {} }
      );
      assert.equal(response.status,503);
      assert.deepEqual(await response.json(),{code:"discover_selection_unavailable"});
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
    for (const enabled of ["false", "true"]) {
      env.DISCOVER_AUTOMATIC_READING = enabled;
      for (const path of ["/v1/discover/feed", "/v1/discover/feed?refresh=1", "/v1/discover/sections/top_picks"]) {
        const res = await worker.fetch(new Request("https://api.readerpod.app"+path),env,{waitUntil(){}});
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

    const direct=await mountDirectHome(bucket,buildSyntheticSnapshot());
    const prev=globalThis.fetch;globalThis.fetch=direct.grant.verify;
    try {
    const feedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=forged_user"),
      direct.env,
      { waitUntil() {} }
    );
    const feed = await feedResp.json();
    assert.deepEqual(feed,{code:"sign_in_required"});
    assert.equal(feedResp.headers.get("Cache-Control"),"private, no-store");
      assert.equal(feedResp.headers.get("Vary"),"Authorization");

    const relatedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Fquantamagazine.org%2Farticles%2Fai-models-1&limit=3"),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(relatedResp.status, 401);
    assert.equal(relatedResp.headers.get("Vary"), "Authorization");
    } finally {globalThis.fetch=prev;}
  });

  it("D-F01: authenticated Undo goes through Edge, persists on the verified profile and reaches replication", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = [];
    const env = {
      CONTENT_BUCKET: bucket,
      DJANGO_BACKEND: {__fetch:async req=>exactExistingFixtureOwner(req,"clerk-user-1")},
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
    }), withFixturePair(env), { waitUntil() {} });
    const profile = () => JSON.parse(bucket.store.get("discover/signals/clerk-user-1.json"));
    try {
      setClerkJwtVerifierForTests(async (token) =>
        token === "clerk-test-token" ? { ok: true, sub: "clerk-user-1" } : { ok: false, reason: "invalid" }
      );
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
    const signedFetch=verifiedProductFixture(worker,setClerkJwtVerifierForTests,{actor:"clerk-user-1",token:"clerk-test-token"});
    const bucket = makeMemoryR2Bucket();
    const replicationSeen = [];
    try {
      setContainerFetchForTests(async (request) => {
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"clerk-user-1");
        replicationSeen.push({
          path: new URL(request.url).pathname,
          authorization: request.headers.get("Authorization"),
          body: await request.text(),
        });
        return Response.json({ accepted: true }, { status: 202 });
      });
      const resp = await signedFetch(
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
        withFixturePair({CONTENT_BUCKET:bucket}),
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
      setContainerFetchForTests(async req=>{
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"test-reader-only");
        throw Error("no secondary sync");
      });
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
          withFixturePair(env), { waitUntil(t) { tasks.push(t); } }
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
        withFixturePair(env), { waitUntil(t) { tasks.push(t); } }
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
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"clerk-user-1");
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
        withFixturePair({
          CONTENT_BUCKET: bucket,
          DJANGO_BACKEND: {},
          IMPORT_QUEUE: {
            async send(message) {
              queuedMessages.push(message);
            },
          },
        }),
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

  it("Related refuses missing signed projection; its ranking excludes the anchor", async () => {
    const signedFetch=verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests,{actor:"fixture-signed-reader",token:"clerk-test-token"});
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const resp = await signedFetch(
      new Request(
        "https://api.readerpod.app/v1/discover/related?url=https://quantamagazine.org/articles/ai-models-1&title=AI+models+reasoning&limit=4"
      ),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 503);
    assert.deepEqual(await resp.json(),{code:"discover_selection_unavailable"});

    // Direct unit check on rankRelatedArticles
    const anchor="https://quantamagazine.org/articles/ai-models-1";
    const direct = rankRelatedArticles(snapshot.items, {url:anchor, title:"AI models", limit:3});
    assert.equal(direct.length, 3);
    assert.ok(direct.every(row=>row.canonical_url!==anchor));
    assert.ok(direct[0].title.toLowerCase().includes("ai"));
  });

  it("direct Home never reranks or calls Google, even if obsolete interactive flags are set",async()=>{
    const r=await signedHomeFixture(buildVariedSnapshot(84),"feed?topics=philosophy",{extraEnv:{
      AI:{async run(){assert.fail("no interactive inference");}},
      GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN:"legacy-fixture",DISCOVER_JEV_PERSONALIZED_RERANK:"true",JEV_MONTHLY_BUDGET_USD:"5",
    }});
    assert.equal(r.status,200);assert.equal(r.body.ranking_engine,"sql_rules_hybrid");
    assert.equal(r.calls.length,1);
    const ledger=await readJevBudgetLedger({CONTENT_BUCKET:r.bucket});assert.equal(ledger.calls,0);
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
      const searchResp = await verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests)(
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

  it("pull-to-refresh reads the replaced publication and never starts a source crawl",async()=>{
    const bucket=makeMemoryR2Bucket();
    const first=buildVariedSnapshot(45);
    for(const [index,title] of ["Old Cached Title","Updated R2 Daily Snapshot Title"].entries()){
      const next=structuredClone(first);
      next.items[0].title=title;
      const r=await signedHomeFixture(next,"feed"+(index?"?refresh=1":""),{bucket,reset:index===0});
      assert.equal(r.status,200);assert.equal(r.headers.get("Cache-Control"),"private, no-store");
      assert(r.body.sections.flatMap(s=>s.cards).some(c=>c.title===title));
      assert.equal(r.calls.length,1,"one stored publication authority request");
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
        jev_assessed: true, jev_assessed_at: new Date().toISOString(), jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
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
      jev_assessed: true, jev_assessed_at: new Date().toISOString(),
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
      jev_assessed: true, jev_assessed_at: new Date().toISOString(),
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

    const direct=await signedHomeFixture({...snapshot,items:[...snapshot.items,...buildVariedSnapshot(42).items]},"feed?topics=science,psychology&limit_per_section=20");
    assert.equal(direct.status,200);
    const feed=direct.body;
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

  it("prevents cross-section duplicate articles when many distinct works qualify",async()=>{
    const direct=await signedHomeFixture(buildVariedSnapshot(72),"feed?topics=ai,history");
    assert.equal(direct.status,200);
    const cards=direct.body.sections.flatMap(s=>s.cards).map(c=>c.canonical_url);
    assert(cards.length>8);assert.equal(cards.length,new Set(cards).size);
  });

});

it("exact body eligibility alone cannot pad a sparse qualified publication",async()=>{
  const catalog=buildVariedSnapshot(5);
  const url=catalog.items[0].canonical_url;
  const reading=await signedHomeFixture(catalog,"feed",{prove:row=>row.canonical_url===url});
  assert.equal(reading.status,409);
  assert.deepEqual(reading.body,{code:"discover_insufficient_diversity"});
  assert.equal((await (await reading.bucket.get("discover/publication/v1/current.json")).json()).items.length,5);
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

const isFixtureExposure = req=>new URL(req.url).pathname==="/v1/discover/catalog/viewport-history";
async function fixtureDiverseExposure(req) {
  const raw=await req.text(), body=JSON.parse(raw);
  const selected=[];
  const history=[...body.preceding];
  for(const [index,card] of body.cards.entries()){
    const tag=readingDigest("discover-publisher:"+card.publisher).slice(0,32);
    if(history.slice(-19).includes(tag))continue;
    selected.push(index);
    history.push(tag);
  }
  return Response.json({protocol:body.protocol,window:readingDigest(raw),selected:selected.length>=20?selected:[],
    tail:(selected.length>=20?history:body.preceding).slice(-19)},{headers:{"Cache-Control":"private, no-store"}});
}
async function signedHomeFixture(snapshot, tail, {prove,bucket=makeMemoryR2Bucket(),reset=true,extraEnv={}}={}) {
  if(reset)resetDiscoverCacheForTests();
  const direct=await mountDirectHome(bucket,snapshot,{prove});
  const fetchSaved=globalThis.fetch;
  globalThis.fetch=direct.grant.verify;
  const signedFetch=verifiedProductFixture(worker,setClerkJwtVerifierForTests);
  setContainerFetchForTests(async req=>{
    if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"readerpod-product-fixture-owner");
    if(new URL(req.url).pathname==="/v1/discover/feed")
      return pairedFixtureResponse(directOwnerReply(req,{state:"personalized"}));
    assert.equal(new URL(req.url).pathname,"/v1/discover/catalog/viewport-history");
    return pairedFixtureResponse(await fixtureDiverseExposure(req));
  });
  try {
    const response=await signedFetch(new Request("https://api.readerpod.app/v1/discover/"+tail),withFixturePair({...direct.env,...extraEnv}),{waitUntil(){}});
    return {status:response.status,body:await response.json(),bucket,calls:direct.grant.calls,headers:response.headers};
  } finally { globalThis.fetch=fetchSaved;setContainerFetchForTests(null); }
}
async function syntheticFeed(snapshot, tail, extra = {}) {
  resetDiscoverCacheForTests();
  const bucket = makeMemoryR2Bucket();
  await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
  const direct=tail.startsWith("feed") ? await mountDirectHome(bucket,snapshot) : null;
  const savedFetch=globalThis.fetch;
  if(direct) globalThis.fetch=direct.grant.verify;
  try {
    const response = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/" + tail, extra),
      withFixturePair(direct?.env??{ CONTENT_BUCKET: bucket }), { waitUntil() {} }
    );
    return { status: response.status, body: await response.json() };
  } finally { globalThis.fetch=savedFetch; }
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
    const seed = buildVariedSnapshot(8).items;
    const articles = seed.map((item, i) => ({ ...item, reading_time_minutes: [0, 1, 6, 7, 9, 10, 23, 4][i],
      ...(i === 6 ? { content_kind: "podcast_episode" } : {}),
      ...(i === 7 ? { canonical_url: "https://www.youtube.com/watch?v=12345" } : {}),
    }));
    const opts = { nowMs: Date.now(), preferredTopics: new Set(), profile: null };
    const minutes = (slug, pool) => buildSectionItems(slug, pool, opts).map(s => s.item.reading_time_minutes).sort((a,b) => a-b);
    assert.deepEqual(minutes("five_min_reads", articles), [1, 6]);
    assert.deepEqual(minutes("deep_reads", articles), [10]);
    assert.deepEqual(minutes("deep_reads", articles.slice(0, 3)), []);
    assert.deepEqual(minutes("five_min_reads", articles.slice(5)), []);
  });

  it("does not pad sparse shelves or resurrect a disabled article through a canonical alias", async () => {
    const snap = buildVariedSnapshot(3);
    const a = snap.items[0];
    snap.items.push({ ...a, id: "same", canonical_url: a.canonical_url + "/?utm_source=feed#read" });
    snap.item_count = 4;
    const { status, body } = await signedHomeFixture(snap, "feed?topics=ai");
    assert.equal(status,409);
    assert.deepEqual(body,{code:"discover_insufficient_diversity"});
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

  it("does not shrink the ranked pool when one publisher supplies extra eligible works", () => {
    const snap = buildVariedSnapshot(5);
    snap.items = snap.items.map((a, i) => ({ ...a, source_domain: "single.example.org",
      canonical_url: "https://single.example.org/articles/" + i }));
    const rows = buildSectionItems("top_picks",snap.items,{
      nowMs: Date.now(),preferredTopics:new Set(),profile:null,
    });
    assert.equal(rows.length,5);
    assert.equal(new Set(rows.map(row=>row.item.canonical_url)).size,5);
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
    const snapshot = buildVariedSnapshot(mode === "empty" ? 0 : 24);
    snapshot.items = snapshot.items.map((item, i) => ({
      ...item, title: "PRIVATE-FIXTURE-title-" + i, author_name: "PRIVATE-FIXTURE-writer-" + i,
      content_kind: "article", jev_assessed: true, jev_assessed_at: snapshot.generated_at,
      jev_triage_action: "pass", jev_content_format: "standalone_essay_or_report",
    }));
    snapshot.automated = true;
    snapshot.run_completed_at = snapshot.generated_at;
    const grant = servingFixture(snapshot.items);
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snapshot));
    if (mode === "exception" || mode === "timeout") {
      bucket.get = async () => {
        throw new DOMException("PRIVATE-FIXTURE-error", mode === "timeout" ? "TimeoutError" : "NetworkError");
      };
    }
    const objects = snapshot.items.map(row => ({
      key: readingKey(row.canonical_url), uploaded: new Date(Date.now() - 60_000),
    }));
    const keyed=new Map(objects.map(row=>[row.key,row]));
    bucket.list=async()=>assert.fail("direct Home must not scan the namespace");
    bucket.head=async key=>{
      if(["ordinary-interrupted","failed-proof","proof-timeout"].includes(mode)) {
        throw new DOMException("PRIVATE-FIXTURE-proof",mode==="proof-timeout"?"TimeoutError":"NetworkError");
      }
      const row=keyed.get(key)??null;
      if(mode==="ordinary-missing" && row) return {...row,key:"incorrect"};
      if(mode==="ordinary-cycle" && row) return {...row,uploaded:null};
      return mode==="ordinary-expired"&&row?{...row,uploaded:new Date(0)}:row;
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
      setClerkJwtVerifierForTests(async () => ({ ok: true, sub: "PRIVATE-FIXTURE-reader" }));
      setContainerFetchForTests(async req => {
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"PRIVATE-FIXTURE-reader");
        if(new URL(req.url).pathname==="/v1/discover/catalog/viewport-history"){
          const raw=await req.text(),payload=JSON.parse(raw);
          const selected=payload.cards.map((_,i)=>i);
          const tail=[...payload.preceding,...payload.cards.map(c=>readingDigest("discover-publisher:"+c.publisher).slice(0,32))].slice(-19);
          return pairedFixtureResponse(Response.json({protocol:payload.protocol,window:readingDigest(raw),selected,tail},{headers:{"Cache-Control":"private, no-store"}}));
        }
        if (mode === "denied") return Response.json({}, { status: 403 });
        if (mode === "unavailable") return Response.json({}, { status: 503 });
        if (mode === "upstream-timeout") return Response.json({}, { status: 504 });
        if (mode === "malformed") return Response.json({});
        return pairedFixtureResponse(directOwnerReply(req,{state:mode==="ordinary-disabled"?"personalization_disabled":"cold_start_new_user",
          completed:mode==="empty"?"-":"0"}));
      });
      globalThis.fetch = async (url, init) => {
        if (String(url).startsWith(grant.env.BACKEND_ORIGIN + "/")) return grant.verify(url, init);
        captured.push([String(url), JSON.parse(init.body)]);
        return new Response("PRIVATE-FIXTURE-legacy-error", { status: 429 });
      };
      const query = mode === "operator" ? "force_sync=1" : "refresh=1&limit_per_section=20";
      const path = mode === "health" ? "/health" : "/v1/discover/feed?" + query + "&diagnostic=PRIVATE-FIXTURE-query";
      const request = new Request("https://api.readerpod.app" + path, {
        headers: mode === "guest" || mode === "ordinary-guest" ? {} : { Authorization: "Bearer PRIVATE-FIXTURE-token" },
      });
      try {
        const response = await gateway.fetch(request, withFixturePair(env), { waitUntil(t) { tasks.push(t); } });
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

  it("counts the finished payload without listing physical proof pages; default deployments send no new event", async () => {
    const signed = await call("legacy");
    assert.equal(signed.outcome, 200);
    assert.equal(signed.fields.authorized_count,23);
    assert.equal(signed.fields.card_count, 23);
    assert.equal(signed.fields.projection, "merged");
    assert.equal(signed.fields.request_kind, "pull");
    assert.equal(signed.fields.proof_list_attempts,0);
    assert.equal(signed.fields.proof_list_rows,0);
    assert.equal(signed.fields.public_proof,"available");
    assert.equal(signed.fields.projection_calls, 1);
    assert.equal(signed.fields.candidate_window, 24);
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
    assert.equal(guest.fields.card_count, undefined);
    assert.notEqual(guest.key, signed.key);
    assert.notEqual((await call("legacy")).key, signed.key);
    for (const mode of ["ordinary", "ordinary-guest", "ordinary-disabled"]) {
      const result = await call(mode);
      assert.equal(result.fields, undefined);
      assert.equal(result.outcome,mode==="ordinary-guest"?401:200);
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
      ["exception",503,"error","failed","early"],
      ["timeout",503,"timeout","failed","early"],
    ]) {
      const result = await call(mode);
      assert.equal(result.outcome, status, mode);
      assert.equal(result.fields.outcome, outcome, mode);
      assert.equal(result.fields.response_grade, grade, mode);
      assert.equal(result.fields.response_path, path, mode);
      if (path !== "final") assert.equal(result.fields.card_count, undefined);
      if (mode === "failed-proof" || mode === "proof-timeout") {
        assert.equal(result.fields.projection_calls,1);
        assert.equal(result.fields.authorized_count, undefined);
      }
      if (mode === "upstream-timeout") assert.equal(result.fields.projection, "timeout");
      if (mode === "operator") assert.equal(result.fields.catalog_ms, undefined);
    }
  });

  it("does not turn a partial or malformed physical proof response into an empty edition", async () => {
    for (const mode of ["ordinary-missing", "ordinary-interrupted", "ordinary-cycle"]) {
      const result = await call(mode);
      assert.equal(result.outcome, 503, mode);
      assert.deepEqual(result.body, { code: "discover_selection_unavailable" });
    }
    const expired = await call("ordinary-expired");
    assert.equal(expired.outcome, 200);
    assert.equal(expired.body.sections.flatMap(s => s.cards).length, 0);
    const retry = await call("ordinary");
    assert.equal(retry.outcome, 200);
    assert.equal(retry.body.sections.flatMap(s => s.cards).length, 23);
  });

  it("does not block, retry, change success or send a second terminal event on capture failure", async () => {
    for (const mode of ["late-sink", "lost-sink", "broken-sink", "rejected-sink", "fault-sink", "timeout-sink"]) {
      const result = await call(mode);
      assert.equal(result.outcome, 200);
      assert.equal(result.body.sections.reduce((n, row) => n + row.cards.length, 0), 23);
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

describe("One signed recommendation owner", () => {
  it("retires every old Section route, encoded alias and cursor without reading the pool", async () => {
    const signed = {headers:{
      Authorization:"Bearer clerk-local-fixture",
      "X-ReaderPod-Discover-Projection":"completed",
      "X-ReaderPod-Discover-Projection-Version":"3",
    }};
    const env = {CONTENT_BUCKET:{get:async()=>assert.fail("retired section read storage")}};
    const ctx = {waitUntil(){}};
    const routes = [
      ...VALID_DISCOVER_SECTIONS.map(slug=>"/v1/discover/sections/" + slug),
      "/v1/discover/%73ections/for_you/",
      "/v1/discover/sections/top_picks?cursor=edge.1.0123456789abcdef01234567.4",
      "/v1/discover/sections/for_you?cursor=pg.1.0123456789abcdef01234567.4",
      "/v1/discover/sections/none?cursor=untrusted",
    ];
    try {
      setClerkJwtVerifierForTests(async token=>token==="clerk-local-fixture"
        ? {ok:true,sub:"user_fixture"}:{ok:false,reason:"invalid"});
      setContainerFetchForTests(async()=>assert.fail("retired section selected another pager"));
      for (const route of routes) {
        const target = "https://api.readerpod.app" + route;
        assert.equal((await worker.fetch(new Request(target),env,ctx)).status,401,route);
        const retired = await worker.fetch(new Request(target,signed),env,ctx);
        assert.equal(retired.status,410,route);
        assert.equal(retired.headers.get("Cache-Control"),"private, no-store");
        assert.equal(retired.headers.has("X-ReaderPod-Discover-Completed-V3"),false);
        assert.deepEqual(await retired.json(),{code:"discover_section_retired",replacement:"/v1/discover/feed"});
      }
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });
});

describe("Reader Related retains private completion rules", () => {
  const policy = "X-ReaderPod-Discover-Policy";
  const sealed = { [policy]: "completed-v3" };
  const signed = { headers: {
    Authorization: "Bearer clerk-local-fixture", ...sealed,
    "X-ReaderPod-Discover-Projection-Version": "2", "X-ReaderPod-Discover-Completed":"-",
  } };
  const verify = async token => token === "clerk-local-fixture"
    ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" };

  for (const path of ["related?topics=ai&limit=4"]) {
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
            if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_fixture");
            assert.equal(req.headers.has(policy), false);
            return pairedFixtureResponse(Response.json({cards}, {status,headers}));
          });
          const page = await lookup();
          assert.equal(page.status, expected);
          assert.equal(page.body.cards?.length, expected === 200 ? 2 : undefined);
          assert.equal(page.body.next_cursor, undefined);
        }
        setContainerFetchForTests(async req => new URL(req.url).pathname===linkedOwnerPath
          ? exactExistingFixtureOwner(req,"user_fixture")
          : pairedFixtureResponse(Response.json({wrong:true}, {headers:sealed})));
        assert.equal((await lookup()).status, 503);
        setContainerFetchForTests(null);
        assert.equal((await lookup()).status, 503, "no binding is not anonymous success");
      } finally {
        setClerkJwtVerifierForTests(null);
        setContainerFetchForTests(null);
      }
    });
  }

  it("never converts unavailable publication proof to empty, stale cursor or a successful advancement", async () => {
    const { PUBLISHED_READING_KEY } = await import("../public-reading.ts");
    const snap = buildVariedSnapshot(32);
    snap.automated = true;
    const bucket = makeMemoryR2Bucket();
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snap));
    bucket.list = async () => { throw new Error("synthetic"); };
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => new URL(req.url).pathname===linkedOwnerPath
        ? exactExistingFixtureOwner(req,"user_fixture")
        : pairedFixtureResponse(Response.json({cards:snap.items.slice(0,4),
          next_cursor:"pg.1.0123456789abcdef01234567.4"}, {headers:sealed})));
      for (const path of ["related?topics=ai"]) {
        resetDiscoverCacheForTests();
        const response = await worker.fetch(new Request("https://api.readerpod.app/v1/discover/" + path, signed),
          withFixturePair({CONTENT_BUCKET:bucket, DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true"}), {waitUntil(){}});
        assert.equal(response.status, 503, path);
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
  const path = "feed?limit_per_section=4";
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
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_fixture");
          calls++;
          assert.equal(req.headers.has(scan), false);
          const keys = req.headers.get(field).split(",");
          assert.ok(keys.length <= 96 && keys.every(k => done.has(k)));
          lookedUp.push(...keys);
          return pairedFixtureResponse(directOwnerReply(req,{completed:keys.map((_,i)=>i).join(",")}));
        });
        const guest = await syntheticFeed(snap, path);
        assert.equal(guest.status, 401);
        assert.equal(guest.body.home_scan, undefined);
        assert.equal(calls, 0);
        let token = "start.lossless";
        for (let i = 0; i < Math.ceil(count / 96); i++) {
          const r = await syntheticFeed(snap, path, { headers: { ...headers, [scan]: token } });
          assert.equal(r.status, 200);
          assert.equal(calls, i + 1, "one existing private projection per request");
          assert.equal(cards(r).length, 0);
          assert.equal(r.body.top_pick_refill,undefined);
          assert.equal(r.body.item_count, 0, "only current examined readable items are counted");
          assert.equal(r.body.home_scan.state, lookedUp.length < count ? "more" : "end");
          token = r.body.home_scan.next_cursor;
          if (lookedUp.length < count) assert.match(token, /^home\.2\.[0-9a-f]{64}\.[0-9a-f]{48}\.(?:-|(?:[0-9a-f]{32}){1,19})\.[0-9a-f]{64}$/);
          else assert.equal(token, null);
          assert.ok(!JSON.stringify(r.body).includes("user_fixture"));
        }
        assert.equal(lookedUp.length, count);
        assert.deepEqual(new Set(lookedUp), done);
        const predecessor = await syntheticFeed(snap,path,{headers:{...headers,[scan]:"start"}});
        assert.equal(predecessor.status,400);
      } finally {
        setClerkJwtVerifierForTests(null);
        setContainerFetchForTests(null);
      }
    });
  }

  it("reaches sparse later work once; rejects new editions, withdrawals and changed preferences", async () => {
    const { readingDigest } = await import("../public-reading.ts");
    const snap = buildVariedSnapshot(213);
    const fullPath=path.replace("limit_per_section=4","limit_per_section=20");
    const windows = [];
    let disabled = false;
    const visit = (token, edition = snap, url = fullPath) =>
      syntheticFeed(edition, url, { headers: { ...headers, [scan]: token } });
    try {
      setClerkJwtVerifierForTests(verify);
      setContainerFetchForTests(async req => {
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_fixture");
        if(isFixtureExposure(req))return pairedFixtureResponse(await fixtureDiverseExposure(req));
        const keys = req.headers.get(field).split(",");
        windows.push(keys);
        const completed = keys.flatMap((_, i) => i >= keys.length - 20 ? [] : [i]);
        return pairedFixtureResponse(directOwnerReply(req,{state:disabled ? "personalization_disabled" : "personalized",completed:completed.join(",")||"-"}));
      });
      const first = await visit("start.lossless");
      const firstCursor = first.body.home_scan.next_cursor;
      const second = await visit(firstCursor);
      const third = await visit(second.body.home_scan.next_cursor);
      assert.deepEqual(windows.map(x => x.length), [96, 96, 21]);
      assert.equal(new Set(windows.flat()).size, 213);
      for (const [i, r] of [first, second, third].entries()) {
        assert.equal(r.status, 200);
        assert.deepEqual(new Set(cards(r).map(c=>readingDigest(canonicalizeUrl(c.canonical_url)))),new Set(windows[i].slice(-20)));
      }
      assert.equal(third.body.home_scan.next_cursor, null);
      assert.equal((await visit(firstCursor, snap, fullPath + "&topics=ai")).status, 400);
      assert.equal((await visit(firstCursor, snap, fullPath + "&preferred_lang=zh-Hans")).status, 400);
      assert.equal((await visit(firstCursor, snap, fullPath.replace("limit_per_section=20","limit_per_section=5"))).status, 400);
      assert.equal((await visit(firstCursor, snap, fullPath + "&refresh=1")).status, 400);
      assert.equal((await visit(firstCursor, { ...snap, generated_at: new Date(Date.now() - 1000).toISOString() })).status, 400);
      assert.equal((await visit(firstCursor, { ...snap, items: snap.items.slice(1) })).status, 400);
      assert.equal((await visit(firstCursor.slice(0,-1)+(firstCursor.endsWith("0")?"1":"0"))).status,400);
      assert.equal((await visit("0")).status, 400);
      disabled = true;
      assert.equal((await visit(firstCursor)).status, 400);
      const guest = await syntheticFeed(snap, fullPath, { headers: { [scan]: firstCursor } });
      assert.equal(guest.status, 401);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  });
});

describe("D-A08 • signed Home authoritative continuation", () => {
  const scan="X-ReaderPod-Discover-Scan";
  const auth={Authorization:"Bearer clerk-local-fixture"};
  const path="feed?limit_per_section=20";
  const field="X-ReaderPod-Discover-Window";
  const verify=async token=>token==="clerk-local-fixture"
    ? {ok:true,sub:"user_fixture"} : {ok:false,reason:"invalid"};
  const visit=(snap,cursor="start.lossless",supplied=auth)=>syntheticFeed(snap,path,{headers:{...supplied,[scan]:cursor}});

  it("continues through two fully completed windows and reaches every unread item only once", async () => {
    const snap=buildVariedSnapshot(213);
    const expected=new Set(snap.items.map(i=>readingDigest(canonicalizeUrl(i.canonical_url))));
    const windows=[];
    let read=new Set(), calls=0;
    setClerkJwtVerifierForTests(verify);
    setContainerFetchForTests(async req=>{
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_fixture");
      if(isFixtureExposure(req))return pairedFixtureResponse(await fixtureDiverseExposure(req));
      calls++;
      assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"),"owner-window");
      assert.equal(new URL(req.url).search,"");
      const keys=req.headers.get(field).split(",");
      assert(keys.length>0&&keys.length<=96&&keys.every(key=>expected.has(key)));
      assert.equal(new Set(keys).size,keys.length);
      windows.push(keys);
      return pairedFixtureResponse(directOwnerReply(req,{completed:keys.flatMap((key,i)=>read.has(key)?[i]:[]).join(",")||"-"}));
    });
    try {
      assert.equal((await visit(snap,"start.lossless",{})).status,401);
      assert.equal(calls,0);
      const walk=async()=>{
        const pages=[],found=[];
        let next="start.lossless";
        while(next){
          assert(pages.length<18);
          const before=calls;
          const r=await visit(snap,next);
          assert.equal(r.status,200);
          assert.equal(calls,before+1);
          const visible=r.body.sections.flatMap(s=>s.cards);
          found.push(...visible.map(card=>readingDigest(canonicalizeUrl(card.canonical_url))));
          assert.equal(r.body.home_scan.state,r.body.home_scan.next_cursor?"more":"end");
          assert.notEqual(r.body.home_scan.next_cursor,next);
          next=r.body.home_scan.next_cursor;
          pages.push(visible.length);
        }
        assert.equal(new Set(found).size,found.length);
        assert.deepEqual(new Set(found),new Set([...expected].filter(key=>!read.has(key))));
        return pages;
      };
      await walk();
      const order=[...new Set(windows.flat())];
      assert.equal(order.length,213);
      read=new Set(order.slice(0,192));
      assert.deepEqual(await walk(),[0,0,21]);
      read=new Set(order);
      assert.deepEqual(await walk(),[0,0,0]);
    }finally{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);}
  });

  it("rechecks completion on continuation and never replaces a failed private check with a public page", async () => {
    const snap=buildVariedSnapshot(140);
    let state="default";
    setClerkJwtVerifierForTests(verify);
    setContainerFetchForTests(async req=>{
        if(new URL(req.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(req,"user_fixture");
      if(isFixtureExposure(req))return pairedFixtureResponse(await fixtureDiverseExposure(req));
      if(typeof state==="number")return Response.json({}, {status:state});
      return pairedFixtureResponse(directOwnerReply(req,{completed:state==="hide"?"0":state==="default"?"-":state}));
    });
    try {
      const first=await visit(snap);
      assert.equal(first.status,200);
      const token=first.body.home_scan.next_cursor;
      assert(token);
      state=503;
      assert.equal((await visit(snap,token)).status,503);
      state="hide";
      const next=await visit(snap,token);
      assert.equal(next.status,200);
      const urls=r=>r.body.sections.flatMap(s=>s.cards.map(c=>c.canonical_url));
      assert(!urls(next).some(url=>urls(first).includes(url)));
      for(const issue of [401,403,503,"","oops","999","0,0","1,0"]){
        state=issue;
        const r=await visit(snap);
        assert.equal(r.status,issue===401||issue===403?issue:503);
        assert.deepEqual(Object.keys(r.body),["code"]);
      }
      const refused=await visit(snap,"start.lossless",{Authorization:"Bearer invalid-token"});
      assert.equal(refused.status,401);
      assert.equal(refused.body.sections,undefined);
    }finally{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);}
  });
});

describe("D-R02 • private refresh", () => {
  const windowHeader = "X-ReaderPod-Discover-Window";
  const completedHeader = "X-ReaderPod-Discover-Completed-V3";
  async function refresh(snapshot, projection, suffix = "") {
    resetDiscoverCacheForTests();
    const bucket = makeMemoryR2Bucket();
    const direct=await mountDirectHome(bucket,snapshot);
    const savedFetch=globalThis.fetch;
    globalThis.fetch=direct.grant.verify;
    let calls = 0;
    const requests = [];
    try {
      setClerkJwtVerifierForTests(async token =>
        token === "clerk-local-fixture" ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" });
      setContainerFetchForTests(async request => {
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"user_fixture");
        if(isFixtureExposure(request))return pairedFixtureResponse(await fixtureDiverseExposure(request));
        calls++;
        requests.push(request);
        return pairedFixtureResponse(await projection(request));
      });
      const response = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?limit_per_section=20&topics=ai" + suffix,
          { headers: { Authorization: "Bearer clerk-local-fixture" } }),
        withFixturePair(direct.env), { waitUntil() {} }
      );
      assert.equal(calls,suffix.includes("top_reserve")?0:1,"no second library request and old refill denied before projection");
      assert.equal(response.headers.has(windowHeader), false);
      assert.equal(response.headers.has(completedHeader), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Completed"), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Policy"), false);
      assert.equal(response.headers.has("X-ReaderPod-Discover-Projection-Version"), false);
      if(requests[0]) assert.equal(requests[0].headers.get("X-ReaderPod-Discover-Projection-Version"), "3");
      return { response, request: requests[0], payload: await response.json() };
    } finally {
      globalThis.fetch=savedFetch;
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
    const { payload } = await refresh(buildVariedSnapshot(), req=>directOwnerReply(req,{state:"personalization_disabled"}));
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
      { [completedHeader]: "-", [policy]: "completed-v3", "X-ReaderPod-Django-Artifact": "e".repeat(64) },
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
    snapshot.items.push(duplicate,...buildVariedSnapshot(32).items.slice(2));
    snapshot.item_count = snapshot.items.length;
    const digest = readingDigest(canonicalizeUrl(a.canonical_url));
    for (const suffix of ["", "&refresh=1"]) {
      const { response, request, payload } = await refresh(snapshot, req => {
        const hashes = (req.headers.get(windowHeader) || "").split(",");
        const index = hashes.indexOf(digest);
        return directOwnerReply(req,{state:"personalized",meaningful:String(index)});
      }, suffix);
      assert.equal(response.status, 200);
      const sent = request.headers.get(windowHeader);
      assert.ok(sent && sent.split(",").length === 32);
      assert.ok(sent.split(",").every(v => /^[0-9a-f]{64}$/.test(v)));
      assert.equal(request.headers.get("X-Worker-Secret"), "fixture-only");
      assert.equal(request.headers.get("X-ReaderPod-Api-User-Id"), "user_fixture");
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      const cards = payload.sections.flatMap(s => s.cards);
      assert.equal(cards.filter(c=>c.canonical_url===b.canonical_url).length,1);
      assert.equal(payload.sections[0].slug, "top_picks");
      assert.ok(!JSON.stringify(payload).includes(digest));
      assert.equal(payload.home_read_policy,"completed-v3");
      assert.equal(payload.home_history_policy,"meaningful-v1");
      assert.ok(!JSON.stringify(payload).includes(a.canonical_url));
    }
  });

  it("leaves refill retired and checks one bounded cohort without duplicate cards", async () => {
    const project=req=>directOwnerReply(req,{state:"personalized"});
    const snap=buildVariedSnapshot(24);
    const normal=(await refresh(snap,project)).payload;
    const urls=normal.sections.flatMap(row=>row.cards).map(card=>card.canonical_url);
    assert(urls.length>0);assert.equal(urls.length,new Set(urls).size);
    assert(!("top_pick_refill" in normal));
    const obsolete=await refresh(snap,project,"&top_reserve=1");
    assert.equal(obsolete.response.status,400);
    assert.equal(obsolete.payload.code,"invalid_cursor");
  });

  it("bounds the private intersection and requires a real negative receipt", async () => {
    const { payload, request } = await refresh(buildVariedSnapshot(160), directOwnerReply);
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
    const home=path.startsWith("feed");
    const direct=home?await mountDirectHome(bucket,snap):null;
    const grant = direct?.grant??(extras.DISCOVER_AUTOMATIC_READING === "true" ? servingFixture(snap.items) : null);
    if (!home && extras.DISCOVER_AUTOMATIC_READING === "true") {
      const { readingKey, PUBLISHED_READING_KEY } = await import("../public-reading.ts");
      await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snap));
      bucket.list = async () => ({
        truncated: false,
        objects: snap.items.map((row, i) => ({
          key: readingKey(row.canonical_url),
          uploaded: new Date(Date.now() - (i === 1 ? 27 : 1) * 3600_000),
        })),
      });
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
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"user_fixture");
        if(isFixtureExposure(request))return pairedFixtureResponse(await fixtureDiverseExposure(request));
        calls++;
        if (!reply && path.startsWith("feed")) {
          return pairedFixtureResponse(directOwnerReply(request));
        }
        if (!reply && request.headers.get("X-ReaderPod-Discover-Projection") === "completed") {
          return pairedFixtureResponse(new Response(null, { status: 204, headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } }));
        }
        return reply ? pairedFixtureResponse(await reply(request)) : Response.json({}, { status: 503 });
      });
      const response = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/" + path, {
          headers: guest ? {} : { Authorization: "Bearer clerk-local-fixture" },
        }),
        withFixturePair({ CONTENT_BUCKET: bucket, ...extras, ...grant?.env, ...direct?.env }),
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
        membership: direct ? (await (await bucket.get("discover/publication/v1/current.json")).json()).items.length : null,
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
          "feed?limit_per_section=15", "related?topics=ai&limit=20",
        ]) {
          const signedProjection = path.startsWith("related");
          const result = await reviewResult(snap, hide, path, {}, signedProjection
            ? () => privateSelectionFixture({cards: snap.items, next_cursor:null}) : undefined);
          const scarcity = path.startsWith("feed") && desired > 0;
          assert.equal(result.status, scarcity ? 409 : 200, path);
          if (signedProjection || path.startsWith("feed")) {
            const unavailable = await reviewResult(snap, hide, path, {}, () => Response.json({}, { status: 503 }));
            assert.equal(unavailable.status, 503);
            assert.equal(unavailable.visible, 0);
            assert.equal(unavailable.pending, false);
          }
          assert.equal(result.calls, 1, path);
          assert.equal(result.pending, false, path);
          assert.equal(result.distinct, scarcity ? 0 : desired, path);
          assert.equal(result.first, !scarcity && !hide && count > 0, path);
          if (scarcity) assert.equal(result.total, undefined, "no invented served count for a scarce page");
          else if (path.startsWith("feed")) assert.equal(result.total, desired, "truthful displayed count");
        }
      }
    });
  }

  it("does not revive a disputed canonical URL through a second alias or an unresolved anchor", async () => {
    const snap = reviewCases(2);
    snap.items[2].canonical_url = snap.items[0].canonical_url + "?utm_source=alias#old";
    const anchor = encodeURIComponent(snap.items[0].canonical_url);
    const scarce = await reviewResult(snap, false, "feed");
    assert.equal(scarce.status,409);
    assert.equal(scarce.visible,0);
    const related = await reviewResult(snap, false, "related?url=" + anchor, {},
      ()=>privateSelectionFixture({cards:snap.items}));
    assert.equal(related.status,200);
    assert.equal(related.first,false);
  });

  it("does not describe an unrelated fallback as a related recommendation", async () => {
    const snap=reviewCases(2), topics=["archeomycology"];
    const matches=rankRelatedArticles(snap.items,{topics,limit:20});
    assert.deepEqual(matches,[]);
    const path="related?topics=archeomycology&limit=20";
    const rejected=await reviewResult(snap,false,path,{},undefined,true);
    assert.equal(rejected.status,401);
    const signed=await reviewResult(snap,false,path,{},()=>privateSelectionFixture({cards:matches}));
    assert.equal(signed.status,200);
    assert.equal(signed.distinct,0);
  });

  it("honors a successful empty related result even in automatic mode; stale proof and refusal never fill a gap", async () => {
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
    // First URL hidden, second proof expired, last pending, 2 eligible.
    assert.equal(confirmed.status, 200);
    assert.equal(confirmed.visible, 2);
    assert.equal(confirmed.pending, false);
    assert.equal(confirmed.first, false);
  });

  it("a valid projection cannot restore a pending or hidden row or treat viewing as an approval", async () => {
    const snapshot = reviewCases(3);
    const [dismissed, ok, expired, pending] = snapshot.items;
    expired.jev_assessed_at = new Date(Date.now() - 8 * 86400_000).toISOString();
    const alias = {...dismissed, canonical_url: dismissed.canonical_url + "?utm_source=test#top"};
    const answer = () => privateSelectionFixture({cards: [alias, ok, expired, pending], next_cursor:null});
    for (const path of ["related?topics=ai"]) {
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
      return directOwnerReply(request,{completed:String(done)});
    });
    assert.equal(result.membership,snapshot.items.length);
    assert.equal(result.status,409, "nine unread approvals do not form a compliant delivered list");
    assert.equal(result.total,undefined);
    assert.equal(result.visible,0);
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
    bucket.head = async () => { throw Error("HEAD is not full body proof"); };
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
      }), withFixturePair(config), {waitUntil(){throw Error("no background events");}});
      assert.equal(response.headers.get("Cache-Control"), "private, no-store");
      assert.equal(response.headers.get("Vary"), "Authorization");
      for (const name of ["X-Worker-Secret", "X-ReaderPod-Discover-Policy", "X-ReaderPod-Discover-Window",
         "X-ReaderPod-Api-User-Id"]) assert.equal(response.headers.has(name), false);
      return {status:response.status, body:await response.json()};
    };
    try {
      resetDiscoverCacheForTests();
      globalThis.fetch = grant.verify;
      const card={canonical_url:article.canonical_url,catalog_item_id:stableArticleId(article.canonical_url)};
      const listStart = lists;
      setClerkJwtVerifierForTests(async token => token === "validated-reader"
        ? {ok:true, sub:"bound-reader"} : {ok:false, reason:"invalid"});
      let mode = "positive";
      setContainerFetchForTests(async request => {
        if(new URL(request.url).pathname===linkedOwnerPath)return exactExistingFixtureOwner(request,"bound-reader");
        const body = await request.json();
        requests.push({body,headers:request.headers,url:new URL(request.url)});
        if (mode === "outage") throw Error("offline");
        const response = Response.json({accepted:mode !== "refused", event_type:mode === "swapped" ? "valid_read" : body.event_type,
          session_id: mode === "lost-session" ? undefined : body.session_id,
          content_source: mode === "no-source" ? undefined : "published_public_prose_v1", extra: "must-vanish"}, {status:mode === "legacy" ? 200 : 202,
          headers: mode === "no-pair" ? {} : {"X-ReaderPod-Discover-Policy":"completed-v3"}});
        return mode === "no-pair" ? response : pairedFixtureResponse(response);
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
      for (const run_completed_at of ["", new Date(Date.now() - READING_TTL).toISOString(),
        new Date(Date.now() + 100000).toISOString()]) {
        await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({...snap, run_completed_at, items:[article]}));
        assert.equal((await post(sample)).status,409);
      }
      assert.equal(receipts,2);
      await publish(article);
      for (access of ["deleted","wrong","expired","future","offline","alias","preview","personal",
        "teaser","empty","few","malformed","oversized"]) {
        assert.equal((await post(sample)).status,["offline","malformed"].includes(access) ? 503 : 409);
      }
      assert.equal(requests.length,2);
      access = "current";
      for (mode of ["legacy","swapped","no-pair","no-source","outage","refused"]) {
        assert.equal((await post(sample)).status,mode === "refused" ? 409 : 503);
      }
      assert.equal(requests.length,8);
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
});
