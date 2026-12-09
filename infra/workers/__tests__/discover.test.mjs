import assert from "node:assert/strict";
import { beforeEach, describe, it } from "node:test";

import worker from "../index.ts";
import {
  CURATED_DISCOVER_SOURCES,
  VALID_DISCOVER_SECTIONS,
  applyPublisherDiversityCap,
  canonicalizeUrl,
  parseRssOrAtomFeed,
  rankRelatedArticles,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
} from "../discover.ts";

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
  beforeEach(() => {
    resetDiscoverCacheForTests();
  });

  it("curates at least 20 flagship sources with unique slugs and valid URLs", () => {
    assert.ok(CURATED_DISCOVER_SOURCES.length >= 20, `Expected >= 20 sources, got ${CURATED_DISCOVER_SOURCES.length}`);
    const slugs = new Set();
    for (const src of CURATED_DISCOVER_SOURCES) {
      assert.equal(slugs.has(src.slug), false, `Duplicate source slug: ${src.slug}`);
      slugs.add(src.slug);
      assert.ok(src.feedUrl.startsWith("http://") || src.feedUrl.startsWith("https://"));
      assert.ok(src.topics.length >= 1);
    }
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
    assert.equal(feed.ranking_engine, "hybrid_semantic_freshness");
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

    const dismissResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/signals", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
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
        headers: { "Content-Type": "application/json" },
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
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=user_abc"),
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

  it("uses google_ranking_api when Discovery Engine credentials are configured", async () => {
    const bucket = makeMemoryR2Bucket();
    const snapshot = buildSyntheticSnapshot();
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("discoveryengine.googleapis.com")) {
        return Response.json({
          records: [
            { id: "id-deep-phil-1", score: 0.99 },
            { id: "id-short-ai-1", score: 0.95 },
          ],
        });
      }
      return new Response("unexpected", { status: 500 });
    };

    try {
      const resp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/feed?topics=philosophy"),
        {
          CONTENT_BUCKET: bucket,
          GOOGLE_DISCOVERY_ENGINE_PROJECT_ID: "test-project",
          GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN: "ya29.test-token",
        },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.ranking_engine, "google_ranking_api");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
