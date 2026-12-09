import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, it } from "node:test";

import worker from "../index.ts";
import {
  CURATED_DISCOVER_SOURCES,
  DISCOVER_CADENCE_HOURS,
  VALID_DISCOVER_SECTIONS,
  applyPublisherDiversityCap,
  canonicalizeUrl,
  isDailyDiscoverRunDue,
  isDiscoverSourcePermitted,
  parseApplePodcastsTopEpisodesJson,
  parseRssOrAtomFeed,
  parseXWorkMindRankingsHtml,
  rankRelatedArticles,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import {
  extractXPostOrArticleViaFxTwitter,
  handleWebExtract,
  isFirecrawlCloudEndpoint,
  parseXStatusUrl,
} from "../extract.ts";
import { callJevSystemOne, readJevBudgetLedger } from "../jev.ts";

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
        const title = String(inputs?.state?.candidate?.title || "");
        const high = title.toLowerCase().includes("consciousness");
        return {
          model: "jev-1.14.0",
          answers: {
            relevance: {
              type: "score",
              score: high ? 2.9 : 1.1,
              confidence: 0.92,
              legend: { "0": "low", "1": "mid", "2": "good", "3": "high" },
              probabilities: { "0": 0.02, "1": 0.08, "2": 0.2, "3": 0.7 },
            },
            substantive: { type: "noul", noul: 0.94 },
          },
          usage: { input_tokens: 650, output_tokens: 10 },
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
      assert.ok(jevCalls > 0);
      assert.equal(bindingCalls[0].model, "typesafe/jev-1.14.0");
      assert.deepEqual(bindingCalls[0].options, { gateway: { id: "readerpod-ai-gateway" } });
      const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket });
      assert.equal(ledger.calls, jevCalls);
      assert.ok(ledger.estimated_cost_usd > 0 && ledger.estimated_cost_usd < 0.01);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("enables XWorkMind parsing, Apple Podcasts episode parsing, 24h daily cron idempotency, and zero paid search", async () => {
    const xwm = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "xworkmind-overseas");
    assert.ok(xwm, "XWorkMind should be registered in source catalog");
    assert.equal(xwm.isActive, true);
    assert.equal(isDiscoverSourcePermitted(xwm), true);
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
      assert.equal(direct.blocks.some((b) => b.block_type === "cover"), true);
      assert.equal(direct.blocks.some((b) => b.block_type === "heading"), true);
      assert.equal(direct.blocks.some((b) => b.block_type === "image"), true);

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
    assert.equal(items[0].cover_image_url, "https://www.techmeme.com/261209/i18.jpg");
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
});
