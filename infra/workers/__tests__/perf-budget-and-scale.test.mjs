import assert from "node:assert/strict";
import { afterEach, describe, it } from "node:test";
import { getContainer } from "@cloudflare/containers";

import {
  handleAuthorAvatarServe,
  lookupAuthorCardSummariesBatch,
  normalizeAuthorKeySlug,
  saveAuthorRegistryRecord,
  seedAuthorCardSummariesIntoCache,
  shouldRevalidateIncompleteAuthorRecord,
} from "../author-registry.ts";
import {
  buildAndWriteDiscoverCardChrome,
  DISCOVER_CARD_CHROME_KEY,
  mergeDiscoverCardChromeEntries,
  resetDiscoverCardChromeCacheForTests,
} from "../discover-card-chrome.ts";
import {
  applyPublisherDiversityCap,
  backendFillsForYouSection,
  buildSectionItems,
  handleDiscoverFeed,
  hydrateDiscoverCardsWithAuthorRegistry,
  hydrateDiscoverCardsWithPublisherBrandRegistry,
  mergeBackendPersonalizedDiscoverFeed,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import {
  DJANGO_INTERACTIVE_POOL,
  warmDjangoInteractivePool,
} from "../django-container.ts";
import {
  fetchR2CatalogArticlesForAuthor,
  countDistinctCatalogAuthorsForDomain,
} from "../authors.ts";
import {
  PUBLISHED_READING_KEY,
  createDiscoverRequestProofCache,
  readingDigest,
  storedArticleDigests,
} from "../public-reading.ts";
import { streamCatalogSnapshot } from "../r2-catalog-stream.ts";
import { discoverCatalogWitnessKey } from "../discover-metadata.ts";
import { revalidateArticles } from "../reading-catalog.ts";
import {
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  clearFeedDirectoryMemoryCache,
  getFeedDirectoryConfig,
  handleFeedDirectoryGet,
} from "../feed-directory.ts";
import {
  handleCachedTtsSynthesize,
  resetFishNativeConcurrencyForTests,
} from "../index.ts";
import {
  DEFAULT_ROUTE_SLO_BUDGETS,
  RequestPerfTracker,
} from "../perf-telemetry.ts";
import { handlePublisherAssetServe } from "../publisher-brand.ts";

function createCountingR2Bucket(initialEntries = []) {
  const store = new Map();
  let etagSeq = 0;
  for (const [key, value] of initialEntries) {
    const etag = `v${++etagSeq}`;
    if (value instanceof Uint8Array) {
      store.set(key, { bytes: value, etag, version: etag, httpMetadata: {}, customMetadata: {} });
    } else {
      const text = typeof value === "string" ? value : JSON.stringify(value);
      store.set(key, {
        bytes: new TextEncoder().encode(text),
        text,
        etag,
        version: etag,
        httpMetadata: {},
        customMetadata: {},
      });
    }
  }

  const counts = {
    gets: 0,
    heads: 0,
    puts: 0,
    deletes: 0,
    lists: 0,
  };

  return {
    store,
    counts,
    resetCounts() {
      counts.gets = 0;
      counts.heads = 0;
      counts.puts = 0;
      counts.deletes = 0;
      counts.lists = 0;
    },
    async get(key, options) {
      counts.gets += 1;
      const entry = store.get(key);
      if (!entry) return null;
      if (options?.onlyIf?.etagDoesNotMatch && options.onlyIf.etagDoesNotMatch === entry.etag) {
        return {
          key,
          etag: entry.etag,
          version: entry.version,
          size: entry.bytes.byteLength,
          httpMetadata: entry.httpMetadata,
          customMetadata: entry.customMetadata,
        };
      }
      const bytes = entry.bytes;
      const rawText = entry.text ?? new TextDecoder().decode(bytes);
      return {
        key,
        etag: entry.etag,
        version: entry.version,
        size: bytes.byteLength,
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(bytes);
            controller.close();
          },
        }),
        async text() {
          return rawText;
        },
        async json() {
          return JSON.parse(rawText);
        },
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async head(key) {
      counts.heads += 1;
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        version: entry.version,
        size: entry.bytes.byteLength,
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
      };
    },
    async put(key, value, options) {
      counts.puts += 1;
      const existing = store.get(key);
      if (options?.onlyIf?.etagDoesNotMatch === "*" && existing) return null;
      if (options?.onlyIf?.etagMatches && (!existing || existing.etag !== options.onlyIf.etagMatches)) {
        return null;
      }
      const bytes =
        value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : new TextEncoder().encode(String(value));
      const etag = `v${++etagSeq}`;
      const next = {
        bytes,
        text: typeof value === "string" ? value : undefined,
        etag,
        version: etag,
        httpMetadata: options?.httpMetadata ?? {},
        customMetadata: options?.customMetadata ?? {},
      };
      store.set(key, next);
      return { key, etag, version: etag, size: bytes.byteLength };
    },
    async delete(key) {
      counts.deletes += 1;
      store.delete(key);
    },
    async list() {
      counts.lists += 1;
      return { objects: [], truncated: false };
    },
  };
}

function makeFeedDirectorySnapshotFixture(nowIso) {
  const config = getFeedDirectoryConfig();
  return {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    contract_version: config.contract_version,
    generated_at: nowIso,
    realtime_synced_at: nowIso,
    sources_ok: ["hn_algolia"],
    sources_failed: [],
    items: [
      {
        id: "en-perf-1",
        title: "Systems Engineering Notes",
        subtitle: "Kernels, storage, and performance engineering",
        feed_url: "https://syseng-perf.example/atom.xml",
        fallback_feed_url: null,
        site_url: "https://syseng-perf.example",
        site_domain: "syseng-perf.example",
        language: "en",
        categories: ["popular", "engineering", "ai-tech"],
        source_kind: "feed",
        transport: "direct_rss",
        featured_rank: 1,
        rank: 1,
        authority_score: 95.0,
        subscriber_count: 100,
        origin_source: "hn_algolia",
        source_badge: "HN Top",
        provenance_sources: ["hn_algolia"],
        recent_posts_7d: 3,
        last_published_at: nowIso,
        verified_at: nowIso,
      },
    ],
    starter_packs: [],
  };
}

function makeSyntheticCatalog(count, nowMs) {
  const topicsPool = [
    ["ai", "engineering"],
    ["systems", "databases"],
    ["science", "climate"],
    ["economics", "policy"],
    ["design", "product"],
  ];
  const items = new Array(count);
  for (let i = 0; i < count; i += 1) {
    const domainIdx = i % 200;
    const publishedMs = nowMs - (i % 14) * 3_600_000 * 12;
    items[i] = {
      id: `cat-${i}`,
      canonical_url: `https://pub-${domainIdx}.example.com/articles/essay-${i}`,
      title: `Long-form Systems Essay #${i} on Distributed Latency`,
      summary: `An empirical analysis of performance budgets and query plans for essay #${i}.`,
      author_name: `Author ${i % 80}`,
      author_slug: `author-${i % 80}`,
      source_slug: `pub-${domainIdx}`,
      source_name: `Publication ${domainIdx}`,
      source_domain: `pub-${domainIdx}.example.com`,
      cover_image_url: `https://cdn.pub-${domainIdx}.example.com/img/${i}.jpg`,
      detected_language: "en",
      topics: topicsPool[i % topicsPool.length],
      reading_time_minutes: 4 + (i % 18),
      word_count: 900 + (i % 18) * 220,
      published_at: new Date(publishedMs).toISOString(),
      discovered_at: new Date(publishedMs + 1800_000).toISOString(),
      quality_weight: 0.7 + ((i % 30) / 100),
      content_kind: "article",
      rights_state: "public_or_licensed_full",
      jev_assessed: true,
      jev_standalone_prob: 0.92,
      jev_composite_score: 0.72 + ((i % 25) / 100),
      jev_triage_action: "pass",
      jev_timeliness_type: i % 3 === 0 ? "evergreen_deep" : "timely_discussion",
    };
  }
  return items;
}

describe("Pillar 5: RequestPerfTracker Server-Timing & SLO Breach Telemetry", () => {
  it("tracks counters, formats Server-Timing, and stays silent within SLO budget", () => {
    let clockMs = 1000;
    const tracker = new RequestPerfTracker({
      route: "discover_feed",
      requestId: "req_edge_ok_1",
      nowFn: () => clockMs,
    });

    tracker.recordR2Get(4.25);
    tracker.recordR2Head(1.75);
    tracker.recordDjangoHop(42.5);
    clockMs = 1085.5;

    assert.equal(tracker.totalR2Ops, 2);
    assert.equal(tracker.djangoHops, 1);
    assert.equal(tracker.revenueCatCalls, 0);
    assert.equal(tracker.subrequests, 1);
    assert.equal(tracker.elapsedMs(), 85.5);

    const header = tracker.toServerTimingHeader();
    assert.equal(
      header,
      'edge;dur=85.50, r2;dur=6.00;desc="ops=2", django;dur=42.50;desc="hops=1"'
    );

    const resp = tracker.attachServerTiming(
      new Response("ok", { headers: { "Server-Timing": "origin;dur=12.00" } })
    );
    assert.equal(
      resp.headers.get("Server-Timing"),
      `origin;dur=12.00, ${header}`
    );

    const emitted = [];
    const breach = tracker.emitIfBreached((line) => emitted.push(line));
    assert.equal(breach, null);
    assert.equal(emitted.length, 0);
  });

  it("emits structured JSON perf_slo_breach for discover_feed, media_proxy, translation_stream, and tts_synthesize", () => {
    for (const route of [
      "discover_feed",
      "media_proxy",
      "translation_stream",
      "tts_synthesize",
    ]) {
      const budget = DEFAULT_ROUTE_SLO_BUDGETS[route];
      assert.ok(budget.maxWallMs > 0, `${route} must define positive wall_ms budget`);

      let clockMs = 0;
      const tracker = new RequestPerfTracker({
        route,
        requestId: `req_breach_${route}`,
        nowFn: () => clockMs,
      });

      for (let i = 0; i <= budget.maxR2Ops; i += 1) {
        tracker.recordR2Get(2);
      }
      for (let i = 0; i <= budget.maxDjangoHops; i += 1) {
        tracker.recordDjangoHop(15);
      }
      for (let i = 0; i <= budget.maxRevenueCatCalls; i += 1) {
        tracker.recordRevenueCatCall(20);
      }
      clockMs = budget.maxWallMs + 50;

      const emitted = [];
      const event = tracker.emitIfBreached((line) => emitted.push(line));
      assert.ok(event !== null, `${route} must report SLO breach`);
      assert.equal(emitted.length, 1);

      const parsed = JSON.parse(emitted[0]);
      assert.equal(parsed.event, "perf_slo_breach");
      assert.equal(parsed.layer, "edge_worker");
      assert.equal(parsed.route, route);
      assert.equal(parsed.request_id, `req_breach_${route}`);
      assert.ok(parsed.breaches.some((b) => b.startsWith("r2_ops:")));
      assert.ok(parsed.breaches.some((b) => b.startsWith("django_hops:")));
      assert.ok(parsed.breaches.some((b) => b.startsWith("rc_calls:")));
      assert.ok(parsed.breaches.some((b) => b.startsWith("wall_ms:")));
    }
  });
});

describe("Pillar 1 + Pillar 2: Worker Counting-Mock Budgets & 10x Scale-Shape Tests", () => {
  afterEach(() => {
    resetFishNativeConcurrencyForTests();
    clearFeedDirectoryMemoryCache();
  });

  it("feed-directory warm isolate cache serves repeat requests with 0 R2 GETs and 0 fetches", async () => {
    const now = new Date("2026-12-20T12:00:00.000Z");
    const snapshot = makeFeedDirectorySnapshotFixture(now.toISOString());
    const bucket = createCountingR2Bucket([[DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot]]);
    const env = { CONTENT_BUCKET: bucket };
    let fetchCalls = 0;
    const countingFetch = async () => {
      fetchCalls += 1;
      throw new Error("Warm directory cache path must not issue upstream fetches");
    };

    clearFeedDirectoryMemoryCache(env);

    // Cold request reads snapshot from R2 once
    const first = await handleFeedDirectoryGet(
      new Request("https://api.readerpod.app/v1/feeds/directory?langs=en&limit=20"),
      env,
      { fetchImpl: countingFetch, now }
    );
    assert.equal(first.status, 200);
    assert.equal(bucket.counts.gets, 1, "Cold feed-directory read should issue exactly 1 R2 GET");
    assert.equal(fetchCalls, 0);

    // Warm isolate cache: 5 consecutive requests must perform 0 R2 GETs and 0 upstream fetches
    bucket.resetCounts();
    for (let i = 0; i < 5; i += 1) {
      const warm = await handleFeedDirectoryGet(
        new Request(`https://api.readerpod.app/v1/feeds/directory?langs=en&limit=${10 + i}`),
        env,
        { fetchImpl: countingFetch, now: new Date(now.getTime() + 5_000) }
      );
      assert.equal(warm.status, 200);
    }

    assert.equal(bucket.counts.gets, 0, "Warm isolate cache hit must perform 0 R2 GETs");
    assert.equal(bucket.counts.puts, 0, "Warm isolate cache hit must perform 0 R2 PUTs");
    assert.equal(fetchCalls, 0, "Warm isolate cache hit must perform 0 network fetches");
  });

  it("TTS R2 cache hit performs 0 RevenueCat calls, 0 upstream TTS fetches, and 1 R2 GET", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createCountingR2Bucket();
    const bg = [];
    const ctx = { waitUntil: (promise) => bg.push(promise) };
    const mp3Payload = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0x11, 0x22, 0x33, 0x44]);

    let ttsFetchCalls = 0;
    let revenueCatCalls = 0;

    globalThis.fetch = async (url) => {
      const rawUrl = String(url);
      if (rawUrl.includes("revenuecat.com")) {
        revenueCatCalls += 1;
      } else {
        ttsFetchCalls += 1;
      }
      return new Response(mp3Payload, {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    };

    const requestBody = {
      text: "Deterministic TTS cache hit budget test paragraph.",
      provider: "fish_audio",
      voice_id: "933563129e564b19a115bedd57b7406a",
      language: "en",
    };

    try {
      // Cold request synthesizes and populates R2 cache
      const coldResp = await handleCachedTtsSynthesize(
        new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(requestBody),
        }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        ctx
      );
      assert.equal(coldResp.status, 200);
      await coldResp.arrayBuffer();
      await Promise.all(bg);
      assert.equal(ttsFetchCalls, 1);
      assert.equal(bucket.counts.puts, 1);

      // Reset all counters and replay identical request -> must hit R2 cache only
      bucket.resetCounts();
      ttsFetchCalls = 0;
      revenueCatCalls = 0;

      const hitResp = await handleCachedTtsSynthesize(
        new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(requestBody),
        }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        ctx
      );
      assert.equal(hitResp.status, 200);
      const hitBytes = new Uint8Array(await hitResp.arrayBuffer());
      assert.deepEqual(hitBytes, mp3Payload);

      assert.equal(revenueCatCalls, 0, "TTS R2 cache hit must perform 0 RevenueCat calls");
      assert.equal(ttsFetchCalls, 0, "TTS R2 cache hit must perform 0 upstream TTS fetches");
      assert.equal(bucket.counts.gets, 1, "TTS R2 cache hit should perform 1 R2 GET");
      assert.equal(bucket.counts.puts, 0, "TTS R2 cache hit must perform 0 R2 PUTs");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("pure-Edge avatar & publisher-asset routes serve from R2 with 0 Django hops and 0 RevenueCat calls", async () => {
    const originalFetch = globalThis.fetch;
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const jpgBytes = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]);
    const publisherAssetKey = `${"0123456789abcdef".repeat(4)}.png`;
    const avatarKey = `${"fedcba9876543210".repeat(4)}.jpg`;

    const bucket = createCountingR2Bucket([
      [`publishers/assets/${publisherAssetKey}`, pngBytes],
      [`authors/avatars/${avatarKey}`, jpgBytes],
    ]);

    let djangoHops = 0;
    let revenueCatCalls = 0;
    let upstreamFetches = 0;

    const containerStub = {
      async fetch() {
        djangoHops += 1;
        throw new Error("Pure-Edge asset route must never hop to Django container");
      },
    };
    const djangoBackendStub = {
      // Matches real `@cloudflare/containers` getContainer(binding, name) contract:
      idFromName(name) {
        return { name };
      },
      get() {
        return containerStub;
      },
      // Also matches `workers/__tests__/ts-loader.mjs` virtual container stub:
      async __fetch() {
        return containerStub.fetch();
      },
    };

    // Self-verify that the counting mock trips both the DurableObject binding and getContainer() paths
    await assert.rejects(() => djangoBackendStub.get(djangoBackendStub.idFromName("primary")).fetch());
    await assert.rejects(() => getContainer(djangoBackendStub, "primary").fetch());
    assert.equal(djangoHops, 2, "Counting mock must increment djangoHops on container fetch");
    djangoHops = 0;

    globalThis.fetch = async (url) => {
      upstreamFetches += 1;
      if (String(url).includes("revenuecat.com")) {
        revenueCatCalls += 1;
      }
      throw new Error(`Pure-Edge asset route must never issue upstream fetch: ${String(url)}`);
    };

    try {
      const pubResp = await handlePublisherAssetServe(
        new Request(`https://api.readerpod.app/v1/publishers/asset/${publisherAssetKey}`),
        publisherAssetKey,
        { CONTENT_BUCKET: bucket, DJANGO_BACKEND: djangoBackendStub }
      );
      assert.equal(pubResp.status, 200);
      assert.deepEqual(new Uint8Array(await pubResp.arrayBuffer()), pngBytes);

      const avatarResp = await handleAuthorAvatarServe(
        new Request(`https://api.readerpod.app/v1/authors/avatar/${avatarKey}`),
        avatarKey,
        { CONTENT_BUCKET: bucket, DJANGO_BACKEND: djangoBackendStub }
      );
      assert.equal(avatarResp.status, 200);
      assert.deepEqual(new Uint8Array(await avatarResp.arrayBuffer()), jpgBytes);

      assert.equal(djangoHops, 0, "Avatar and publisher-asset routes must emit 0 Django container hops");
      assert.equal(revenueCatCalls, 0, "Avatar and publisher-asset routes must emit 0 RevenueCat calls");
      assert.equal(upstreamFetches, 0, "Avatar and publisher-asset routes must emit 0 upstream fetches");
      assert.equal(bucket.counts.gets, 2, "Expected 1 R2 GET per asset serve");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("5,000-item Discover catalog snapshot ranking & diversity cap stay within CPU & memory budgets", () => {
    const nowMs = Date.parse("2026-12-20T12:00:00.000Z");
    const catalog = makeSyntheticCatalog(5_000, nowMs);
    const preferredTopics = new Set(["ai", "systems", "engineering"]);

    const memBeforeBytes = process.memoryUsage().heapUsed;
    const startedMs = performance.now();

    const forYou = buildSectionItems("for_you", catalog, {
      nowMs,
      preferredTopics,
      profile: null,
      preFiltered: true,
    });
    const deepReads = buildSectionItems("deep_reads", catalog, {
      nowMs,
      preferredTopics,
      profile: null,
      preFiltered: true,
    });
    const diversified = applyPublisherDiversityCap(
      forYou.slice(0, 120).map((entry) => entry.item),
      2
    );

    const elapsedMs = performance.now() - startedMs;
    const memDeltaMb = (process.memoryUsage().heapUsed - memBeforeBytes) / (1024 * 1024);

    assert.ok(forYou.length > 0, "5,000-item catalog must produce non-empty for_you items");
    assert.ok(deepReads.length > 0, "5,000-item catalog must produce non-empty deep_reads items");
    assert.ok(diversified.length > 0 && diversified.length <= 120);
    assert.ok(
      elapsedMs < 1500,
      `5,000-item catalog section ranking exceeded 1500ms budget: ${elapsedMs.toFixed(1)}ms`
    );
    assert.ok(
      memDeltaMb < 128,
      `5,000-item catalog section ranking exceeded 128MB heap delta budget: ${memDeltaMb.toFixed(1)}MB`
    );
  });

  it("reads compact authors/by-summary sidecar without parsing multi-hundred-KB by-key bibliographies", async () => {
    resetDiscoverCacheForTests();
    const bucket = createCountingR2Bucket();
    const env = { CONTENT_BUCKET: bucket };
    const largeArticles = Array.from({ length: 120 }, (_, i) => ({
      title: `Essay ${i} ` + "x".repeat(80),
      url: `https://writer.example/posts/${i}`,
      canonical_url: `https://writer.example/posts/${i}`,
      summary: "Summary text ".repeat(40),
      content_kind: "article",
    }));
    const record = {
      schema_version: 2,
      author_id: "00000000-0000-5000-8000-000000000042",
      domain: "writer.example",
      display_name: "Ada Example",
      normalized_name: normalizeAuthorKeySlug("Ada Example"),
      handles: [],
      bio: null,
      avatar_r2_key: "authors/avatars/ada.jpg",
      avatar_source_url: null,
      avatar_source: "json_ld_author_image",
      profile_urls: [],
      same_as_urls: [],
      feed_urls: [],
      articles: largeArticles,
      enrichment_layer: "layer1_rss",
      enrichment_status: "completed",
      bibliography_exhausted: true,
      bibliography_discovery_version: 9,
      bibliography_precision_version: 9,
      enriched_at: "2026-12-20T00:00:00Z",
      updated_at: "2026-12-20T00:00:00Z",
    };

    await saveAuthorRegistryRecord(env, record);
    const summaryEntry = bucket.store.get("authors/by-summary/writer.example::ada-example.json");
    assert.ok(summaryEntry, "Expected compact authors/by-summary sidecar to be written");
    assert.ok(summaryEntry.bytes.byteLength < 1024, `Expected compact sidecar < 1KB, got ${summaryEntry.bytes.byteLength}`);

    // Replace full by-key blob with unparseable sentinel to prove cold-isolate lookup reads by-summary only
    bucket.store.set("authors/by-key/writer.example::ada-example.json", {
      bytes: new TextEncoder().encode("{invalid"),
      text: "{invalid",
      etag: "sentinel",
      version: "sentinel",
      httpMetadata: {},
      customMetadata: {},
    });

    resetDiscoverCacheForTests();
    bucket.resetCounts();
    const result = await lookupAuthorCardSummariesBatch(
      env,
      [{ domain: "writer.example", authorName: "Ada Example" }],
      { computeNeedsRevalidation: shouldRevalidateIncompleteAuthorRecord }
    );
    const entry = result.get("writer.example::ada-example");
    assert.equal(entry?.hit, true);
    assert.equal(entry?.summary?.author_id, record.author_id);
    assert.equal(entry?.summary?.avatar_r2_key, "authors/avatars/ada.jpg");
    assert.equal(entry?.summary?.needs_revalidation, false);
    assert.equal(bucket.counts.gets, 1, "Expected 1 R2 GET for compact sidecar without falling back to by-key");
  });

  it("shares 1 R2 GET for card-chrome.json across concurrent author+brand hydration on cold isolate, honors isolate precedence, and skips repeat R2 GETs for fresh misses", async () => {
    resetDiscoverCacheForTests();
    const bucket = createCountingR2Bucket();
    const env = { CONTENT_BUCKET: bucket };

    const cards = [];
    for (let i = 0; i < 30; i++) {
      const dom = `pub${i}.example`;
      const authorName = `Writer ${i}`;
      const hexId = i.toString(16).padStart(64, "0");
      if (i < 24) {
        await saveAuthorRegistryRecord(env, {
          schema_version: 2,
          author_id: `00000000-0000-5000-8000-${String(i).padStart(12, "0")}`,
          domain: dom,
          display_name: authorName,
          normalized_name: normalizeAuthorKeySlug(authorName),
          handles: [],
          bio: null,
          avatar_r2_key: `authors/avatars/${hexId}.jpg`,
          avatar_source_url: null,
          avatar_source: "json_ld_author_image",
          profile_urls: [],
          same_as_urls: [],
          feed_urls: [],
          articles: [{ title: "Post", url: `https://${dom}/p`, canonical_url: `https://${dom}/p` }],
          enrichment_layer: "layer1_rss",
          enrichment_status: "completed",
          bibliography_exhausted: true,
          bibliography_discovery_version: 9,
          bibliography_precision_version: 9,
          enriched_at: "2026-12-20T00:00:00Z",
          updated_at: "2026-12-20T00:00:00Z",
        });
      }
      if (i < 20) {
        await bucket.put(`publishers/by-domain/${dom}.json`, JSON.stringify({
          schema_version: 1,
          domain: dom,
          site_name: `Publication ${i}`,
          brand_color_hex: "#123456",
          brand_color_source: "brandfetch",
          brand_colors: [],
          logo_light_r2_key: null,
          logo_dark_r2_key: null,
          logo_light_svg_r2_key: null,
          logo_dark_svg_r2_key: null,
          symbol_svg_r2_key: null,
          icon_r2_key: `publishers/assets/${hexId}.png`,
          logo_source: "brandfetch",
          status: "completed",
          firecrawl_used: false,
          firecrawl_attempted_at: null,
          svg_style_verified: true,
          updated_at: "2026-12-20T00:00:00Z",
        }));
      }
      cards.push({
        canonical_url: `https://${dom}/post`,
        source_domain: dom,
        source_name: `Publication ${i}`,
        author_name: authorName,
        primary_author_id: null,
        author_avatar_url: null,
        authors: [{ name: authorName }],
      });
    }

    await buildAndWriteDiscoverCardChrome(env, cards);
    assert.ok(bucket.store.has(DISCOVER_CARD_CHROME_KEY));

    // Cold isolate: concurrent author + brand hydration must share a single R2 GET
    resetDiscoverCacheForTests();
    bucket.resetCounts();
    const coldCards = cards.map((c) => ({ ...c, authors: c.authors.map((a) => ({ ...a })) }));
    const reqCache1 = createDiscoverRequestProofCache();
    await Promise.all([
      hydrateDiscoverCardsWithAuthorRegistry(coldCards, env, "https://api.example.com/v1/discover/feed", undefined, { requestCache: reqCache1 }),
      hydrateDiscoverCardsWithPublisherBrandRegistry(coldCards, env, "https://api.example.com/v1/discover/feed", undefined, { requestCache: reqCache1 }),
    ]);
    assert.equal(bucket.counts.gets, 1, `Expected 1 shared R2 GET for card-chrome.json, got ${bucket.counts.gets}`);
    assert.match(coldCards[0].author_avatar_url || "", /\/v1\/authors\/avatar\//);
    assert.match(coldCards[0].publisher_icon_url || "", /\/v1\/publishers\/asset\//);
    assert.equal(coldCards[29].publisher_icon_url ?? null, null);

    // Warm isolate: hits AND confirmed misses are served with 0 R2 GETs
    bucket.resetCounts();
    const warmCards = cards.map((c) => ({ ...c, authors: c.authors.map((a) => ({ ...a })) }));
    const reqCache2 = createDiscoverRequestProofCache();
    await Promise.all([
      hydrateDiscoverCardsWithAuthorRegistry(warmCards, env, "https://api.example.com/v1/discover/feed", undefined, { requestCache: reqCache2 }),
      hydrateDiscoverCardsWithPublisherBrandRegistry(warmCards, env, "https://api.example.com/v1/discover/feed", undefined, { requestCache: reqCache2 }),
    ]);
    assert.equal(bucket.counts.gets, 0, "Expected warm isolate to serve hits and confirmed misses with 0 R2 GETs");

    // Local per-isolate update takes precedence over older card-chrome.json
    const overrideHex = "f".repeat(64);
    const freshSummary = {
      author_id: "00000000-0000-5000-8000-999999999999",
      avatar_r2_key: `authors/avatars/${overrideHex}.jpg`,
      avatar_source_url: null,
      needs_revalidation: false,
    };
    seedAuthorCardSummariesIntoCache(
      bucket,
      new Map([["pub0.example::writer-0", { hit: true, summary: freshSummary }]])
    );
    const overrideCards = [{ ...cards[0], authors: [{ name: cards[0].author_name }] }];
    await hydrateDiscoverCardsWithAuthorRegistry(overrideCards, env, "https://api.example.com/v1/discover/feed", undefined, {
      requestCache: createDiscoverRequestProofCache(),
    });
    assert.equal(overrideCards[0].primary_author_id, freshSummary.author_id);
    assert.match(overrideCards[0].author_avatar_url || "", new RegExp(`${overrideHex}\\.jpg`));

    // Local saveAuthorRegistryRecord bypasses stale card-chrome.json (even stale negative misses)
    const unbundledDomain = "pub29.example";
    const updatedHex = "e".repeat(64);
    await saveAuthorRegistryRecord(env, {
      schema_version: 2,
      author_id: "00000000-0000-5000-8000-000000000099",
      domain: unbundledDomain,
      display_name: "Writer 29",
      normalized_name: normalizeAuthorKeySlug("Writer 29"),
      handles: [],
      bio: null,
      avatar_r2_key: `authors/avatars/${updatedHex}.jpg`,
      avatar_source_url: null,
      avatar_source: "json_ld_author_image",
      profile_urls: [],
      same_as_urls: [],
      feed_urls: [],
      articles: [{ title: "Post 29", url: `https://${unbundledDomain}/p`, canonical_url: `https://${unbundledDomain}/p` }],
      enrichment_layer: "layer1_rss",
      enrichment_status: "completed",
      bibliography_exhausted: true,
      bibliography_discovery_version: 9,
      bibliography_precision_version: 9,
      enriched_at: "2026-12-20T00:00:00Z",
      updated_at: "2026-12-20T00:00:00Z",
    });
    const staleMissCard = [{ ...cards[29], authors: [{ name: cards[29].author_name }] }];
    await hydrateDiscoverCardsWithAuthorRegistry(staleMissCard, env, "https://api.example.com/v1/discover/feed", undefined, {
      requestCache: createDiscoverRequestProofCache(),
    });
    assert.equal(staleMissCard[0].primary_author_id, "00000000-0000-5000-8000-000000000099");
    assert.match(staleMissCard[0].author_avatar_url || "", new RegExp(`${updatedHex}\\.jpg`));
  });

  it("does not wedge backfill when deferredTasks is abandoned and never writes transient R2 errors as negative chrome misses", async () => {
    resetDiscoverCacheForTests();
    const bucket = createCountingR2Bucket();
    const failAuthorKey = "authors/by-summary/flaky.example::flaky-writer.json";
    const failBrandKey = "publishers/by-domain/flaky.example.json";
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key, opts) => {
      if (key === failAuthorKey || key === failBrandKey) {
        throw new Error("simulated_r2_timeout");
      }
      return origGet(key, opts);
    };

    const env = { CONTENT_BUCKET: bucket };
    await saveAuthorRegistryRecord(env, {
      schema_version: 2,
      author_id: "00000000-0000-5000-8000-000000000123",
      domain: "healthy.example",
      display_name: "Healthy Writer",
      normalized_name: normalizeAuthorKeySlug("Healthy Writer"),
      handles: [],
      bio: null,
      avatar_r2_key: `authors/avatars/${"a".repeat(64)}.jpg`,
      avatar_source_url: null,
      avatar_source: "json_ld_author_image",
      profile_urls: [],
      same_as_urls: [],
      feed_urls: [],
      articles: [{ title: "Post", url: "https://healthy.example/p", canonical_url: "https://healthy.example/p" }],
      enrichment_layer: "layer1_rss",
      enrichment_status: "completed",
      bibliography_exhausted: true,
      bibliography_discovery_version: 9,
      bibliography_precision_version: 9,
      enriched_at: "2026-12-20T00:00:00Z",
      updated_at: "2026-12-20T00:00:00Z",
    });

    // Request 1: deferredTasks abandoned (simulating early error return) -> must NOT wedge isolate
    const abandonedTasks = [];
    await Promise.all([
      hydrateDiscoverCardsWithAuthorRegistry(
        [{ canonical_url: "https://flaky.example/1", source_domain: "flaky.example", source_name: "Flaky", author_name: "Flaky Writer", authors: [{ name: "Flaky Writer" }] }],
        env,
        "https://api.example.com/v1/discover/feed",
        undefined,
        { deferredTasks: abandonedTasks, requestCache: createDiscoverRequestProofCache() }
      ),
      hydrateDiscoverCardsWithPublisherBrandRegistry(
        [{ canonical_url: "https://flaky.example/1", source_domain: "flaky.example", source_name: "Flaky", author_name: "Flaky Writer", authors: [{ name: "Flaky Writer" }] }],
        env,
        "https://api.example.com/v1/discover/feed",
        undefined,
        { deferredTasks: abandonedTasks, requestCache: createDiscoverRequestProofCache() }
      ),
    ]);

    // Request 2: healthy card + missing-404 card schedules and flushes cleanly even though Request 1 never ran abandonedTasks
    const healthyDeferred = [];
    const reqCache2 = createDiscoverRequestProofCache();
    await Promise.all([
      hydrateDiscoverCardsWithAuthorRegistry(
        [
          { canonical_url: "https://healthy.example/1", source_domain: "healthy.example", source_name: "Healthy", author_name: "Healthy Writer", authors: [{ name: "Healthy Writer" }] },
          { canonical_url: "https://missing404.example/1", source_domain: "missing404.example", source_name: "Missing", author_name: "Missing Writer", authors: [{ name: "Missing Writer" }] },
        ],
        env,
        "https://api.example.com/v1/discover/feed",
        undefined,
        { deferredTasks: healthyDeferred, requestCache: reqCache2 }
      ),
      hydrateDiscoverCardsWithPublisherBrandRegistry(
        [
          { canonical_url: "https://missing404.example/1", source_domain: "missing404.example", source_name: "Missing", author_name: "Missing Writer", authors: [{ name: "Missing Writer" }] },
        ],
        env,
        "https://api.example.com/v1/discover/feed",
        undefined,
        { deferredTasks: healthyDeferred, requestCache: reqCache2 }
      ),
    ]);
    assert.ok(healthyDeferred.length > 0, "Abandoned deferredTasks from prior request must never wedge scheduling");
    await Promise.all(healthyDeferred.map((fn) => fn()));

    const writtenObj = await bucket.get(DISCOVER_CARD_CHROME_KEY);
    const chrome = await writtenObj.json();
    assert.ok(chrome.authors["healthy.example::healthy-writer"], "Expected healthy author backfilled");
    assert.ok(chrome.author_misses?.["missing404.example::missing-writer"], "Expected genuine 404 author miss recorded");
    assert.ok(chrome.brand_misses?.["missing404.example"], "Expected genuine 404 brand miss recorded");
    assert.equal(chrome.author_misses?.["flaky.example::flaky-writer"], undefined, "Transient R2 error must NOT write author negative miss");
    assert.equal(chrome.brand_misses?.["flaky.example"], undefined, "Transient R2 error must NOT write brand negative miss");
  });

  it("warmDjangoInteractivePool pings every interactive pool instance in prod and skips staging", async () => {
    const pinged = [];
    const seenSecrets = [];
    const binding = {
      idFromName(name) {
        return name;
      },
      __getContainer(id) {
        return {
          async fetch(req) {
            pinged.push({ id, url: req.url });
            seenSecrets.push(req.headers.get("X-Worker-Secret"));
            return new Response("ok", { status: 200 });
          },
        };
      },
    };

    const prodResult = await warmDjangoInteractivePool(
      { READERPOD_ENVIRONMENT: "production", DJANGO_BACKEND: binding },
      "top-secret"
    );
    assert.deepEqual(prodResult, { warmed: DJANGO_INTERACTIVE_POOL.length, failed: 0 });
    assert.deepEqual(
      pinged.map((p) => p.id),
      [...DJANGO_INTERACTIVE_POOL]
    );
    assert.ok(seenSecrets.every((s) => s === "top-secret"));

    pinged.length = 0;
    const stagingResult = await warmDjangoInteractivePool(
      { READERPOD_ENVIRONMENT: "staging", DJANGO_BACKEND: binding },
      "top-secret"
    );
    assert.deepEqual(stagingResult, { warmed: 0, failed: 0 });
    assert.equal(pinged.length, 0);
  });

  it("buildAndWriteDiscoverCardChrome preserves backfilled historical entries and fresh misses across daily rebuilds", async () => {
    resetDiscoverCacheForTests();
    const bucket = createCountingR2Bucket();
    const env = { CONTENT_BUCKET: bucket };
    const nowMs = Date.parse("2026-12-25T02:00:00.000Z");

    await mergeDiscoverCardChromeEntries(
      bucket,
      {
        authors: new Map([
          [
            "django-history.example::ada-lovelace",
            {
              hit: true,
              summary: {
                author_id: "00000000-0000-5000-8000-000000000801",
                avatar_r2_key: `authors/avatars/${"b".repeat(64)}.jpg`,
                avatar_source_url: null,
                needs_revalidation: false,
              },
            },
          ],
          ["fresh-miss.example::unknown-writer", { hit: false, summary: null, missConfirmed: true }],
        ]),
        brands: new Map([
          [
            "django-history.example",
            {
              schema_version: 1,
              domain: "django-history.example",
              site_name: "Django History",
              brand_color_hex: "#112233",
              brand_color_source: "brandfetch",
              brand_colors: [],
              logo_light_r2_key: null,
              logo_dark_r2_key: null,
              logo_light_svg_r2_key: null,
              logo_dark_svg_r2_key: null,
              symbol_svg_r2_key: null,
              icon_r2_key: `publishers/assets/${"c".repeat(64)}.png`,
              logo_source: "brandfetch",
              status: "completed",
              firecrawl_used: false,
              firecrawl_attempted_at: null,
              svg_style_verified: true,
              updated_at: "2026-12-25T01:50:00.000Z",
            },
          ],
        ]),
        checkedBrandDomains: ["fresh-miss.example"],
      },
      { nowMs: nowMs - 60_000 },
    );

    // Inject an expired miss (> 30m old) that must be pruned cleanly during rebuild.
    const seededRaw = await (await bucket.get(DISCOVER_CARD_CHROME_KEY)).json();
    seededRaw.author_misses["expired-miss.example::old-writer"] = new Date(nowMs - 31 * 60_000).toISOString();
    await bucket.put(DISCOVER_CARD_CHROME_KEY, JSON.stringify(seededRaw));
    resetDiscoverCardChromeCacheForTests();

    const edgeItems = [
      {
        canonical_url: "https://edge-today.example/post-1",
        source_domain: "edge-today.example",
        author_name: "Alan Turing",
      },
    ];
    const rebuilt = await buildAndWriteDiscoverCardChrome(env, edgeItems, { nowMs });
    assert.ok(rebuilt, "Expected rebuilt chrome snapshot");
    assert.equal(
      rebuilt.authors["django-history.example::ada-lovelace"]?.author_id,
      "00000000-0000-5000-8000-000000000801",
      "Edge catalog chrome rebuild must preserve backfilled historical Django authors",
    );
    assert.equal(
      rebuilt.brands["django-history.example"]?.site_name,
      "Django History",
      "Edge catalog chrome rebuild must preserve backfilled historical publisher brands",
    );
    assert.ok(
      rebuilt.author_misses?.["fresh-miss.example::unknown-writer"],
      "Edge rebuild must preserve non-expired negative author misses",
    );
    assert.equal(
      rebuilt.author_misses?.["expired-miss.example::old-writer"],
      undefined,
      "Edge rebuild must prune expired negative misses",
    );
  });

  it("skips dead-work Edge Jev rerank when Django backend already fills for_you, and retains it when backend for_you is sparse", async () => {
    resetDiscoverCacheForTests();
    const items = [];
    for (let i = 0; i < 12; i += 1) {
      items.push({
        id: `00000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}`,
        canonical_url: `https://pub-${i}.example.org/essay-${i}`,
        title: `Systems Essay ${i}`,
        summary: `Deep dive into systems reliability ${i}.`,
        author_name: `Author ${i}`,
        source_slug: `pub-${i}`,
        source_name: `Pub ${i}`,
        source_domain: `pub-${i}.example.org`,
        detected_language: "en",
        topics: ["ai", "tech"],
        reading_time_minutes: 8,
        word_count: 1600,
        published_at: new Date(Date.now() - i * 3600_000).toISOString(),
        discovered_at: new Date(Date.now() - i * 3600_000).toISOString(),
        content_kind: "article",
        jev_assessed: true,
        jev_assessed_at: new Date().toISOString(),
        jev_content_format: "standalone_essay_or_report",
        jev_triage_action: "pass",
        jev_composite_score: 0.9,
        jev_standalone_prob: 0.92,
        jev_timeliness_type: "timely_discussion",
        quality_weight: 0.85,
      });
    }
    const bucket = createCountingR2Bucket([
      [
        "discover/catalog_v1.json",
        JSON.stringify({
          schema_version: 1,
          generated_at: new Date().toISOString(),
          synced_sources: 12,
          items,
        }),
      ],
      [
        DISCOVER_CARD_CHROME_KEY,
        JSON.stringify({
          schema_version: 1,
          generated_at: new Date().toISOString(),
          authors: {},
          brands: {},
        }),
      ],
    ]);

    let aiCalls = 0;
    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_PUBLIC_READING: "false",
      DISCOVER_AUTOMATIC_READING: "false",
      DISCOVER_JEV_PERSONALIZED_RERANK: "true",
      JEV_MONTHLY_BUDGET_USD: "5.0",
      CF_AIG_GATEWAY_ID: "readerpod-ai-gateway",
      AI: {
        async run(_model, inputs) {
          aiCalls += 1;
          const candidates = inputs?.state?.candidates || {};
          const answers = {};
          for (const key of Object.keys(candidates)) {
            answers[`rel_${key}`] = { type: "noul", noul: 0.9 };
          }
          return {
            model: "jev-1.14.0",
            answers,
            usage: { input_tokens: 100, output_tokens: 10 },
          };
        },
      },
    };

    const fullForYouCards = items.slice(4, 12).map((it) => ({
      catalog_item_id: it.id,
      article_id: it.id,
      canonical_url: it.canonical_url,
      title: it.title,
      summary: it.summary,
      authors: [{ name: it.author_name, slug: normalizeAuthorKeySlug(it.author_name) }],
      source_name: it.source_name,
      source_domain: it.source_domain,
      detected_language: "en",
      topics: it.topics,
      reading_time_minutes: 8,
      published_at: it.published_at,
      content_kind: "article",
      reason: { reason_type: "topic_match", label: "Matches your interest in ai", is_external_signal: false, anchor_article_id: null },
      is_saved: false,
    }));

    // Check pure helper + full handleDiscoverFeed when backend supplies full 6-card `for_you`
    assert.equal(
      backendFillsForYouSection(
        { sections: [{ section_key: "for_you", cards: fullForYouCards }] },
        items.slice(0, 4),
        () => true,
        6,
      ),
      true,
    );

    // When recommendationKeys enforces page publisher cap, Pass 1 requires fresh publishers not already
    // consumed in `top_picks`; a `personal` card repeating a `top_picks` publisher must NOT skip Jev rerank
    // because `mergeBackendPersonalizedDiscoverFeed` would otherwise pull fresh-publisher `local` cards.
    const recKeys = new Set(items.map((it) => it.source_domain));
    const sharedPubCard = {
      ...fullForYouCards[0],
      catalog_item_id: "cat-shared-pub",
      article_id: "cat-shared-pub",
      canonical_url: "https://pub-0.example.org/articles/follow-up-for-you",
      source_domain: "pub-0.example.org",
      source_name: "Pub 0",
    };
    const fiveFreshPlusOneShared = [...fullForYouCards.slice(0, 5), sharedPubCard];
    assert.equal(
      backendFillsForYouSection(
        { sections: [{ section_key: "for_you", cards: fiveFreshPlusOneShared }] },
        items.slice(0, 4),
        () => true,
        6,
        { recommendationKeys: recKeys },
      ),
      false,
    );
    const mergedWithShared = mergeBackendPersonalizedDiscoverFeed(
      {
        sections: [
          { section_key: "top_picks", cards: items.slice(0, 4) },
          { section_key: "for_you", cards: [fullForYouCards[6]] },
        ],
      },
      { sections: [{ section_key: "for_you", cards: fiveFreshPlusOneShared }] },
      () => true,
      6,
      { recommendationKeys: recKeys },
    );
    const mergedForYouUrls = mergedWithShared.sections.find((s) => s.section_key === "for_you")?.cards.map((c) => c.canonical_url) ?? [];
    assert.equal(
      mergedForYouUrls.includes(fullForYouCards[6].canonical_url),
      true,
      "Expected merge to pull fresh-publisher local card ahead of repeat-publisher backend card in Pass 1",
    );
    assert.equal(
      backendFillsForYouSection(
        { sections: [{ section_key: "for_you", cards: fullForYouCards }] },
        items.slice(0, 4),
        () => true,
        6,
        { recommendationKeys: recKeys },
      ),
      true,
    );

    const makeBackendResp = (cards) =>
      new Response(
        JSON.stringify({
          personalization_state: "personalized",
          sections: [
            {
              section_key: "for_you",
              title: "For You",
              subtitle: "Picked for you",
              layout: "vertical",
              has_more: false,
              cards,
            },
          ],
        }),
        {
          status: 200,
          headers: {
            "Content-Type": "application/json",
            "X-ReaderPod-Discover-Policy": "completed-v3",
            "X-ReaderPod-Discover-Completed-V3": "-",
          },
        },
      );

    const fullResp = await handleDiscoverFeed(
      new Request("https://api.example.com/v1/discover/feed?user_id=u1&topics=ai&limit_per_section=6"),
      env,
      { waitUntil() {} },
      async () => makeBackendResp(fullForYouCards),
    );
    assert.equal(fullResp.status, 200);
    assert.equal(aiCalls, 0, "Expected 0 AI Gateway calls when backend for_you fills limit_per_section slots");

    // When backend returns sparse `for_you` (1 card < 6), Edge Jev rerank still runs for remaining local fallback slots.
    const sparseResp = await handleDiscoverFeed(
      new Request("https://api.example.com/v1/discover/feed?user_id=u1&topics=ai&limit_per_section=6"),
      env,
      { waitUntil() {} },
      async () => makeBackendResp(fullForYouCards.slice(0, 1)),
    );
    assert.equal(sparseResp.status, 200);
    assert.equal(aiCalls, 1, "Expected Edge Jev rerank to run when backend for_you is sparse");
  });
});

function makeChunkedR2Body(text, chunkSize) {
  const bytes = new TextEncoder().encode(text);
  let offset = 0;
  let chunksPulled = 0;
  const totalChunks = Math.ceil(bytes.byteLength / chunkSize);
  const body = new ReadableStream({
    pull(controller) {
      if (offset >= bytes.byteLength) {
        controller.close();
        return;
      }
      chunksPulled += 1;
      controller.enqueue(bytes.slice(offset, offset + chunkSize));
      offset += chunkSize;
    },
  });
  return {
    body,
    size: bytes.byteLength,
    getChunksPulled: () => chunksPulled,
    totalChunks,
  };
}

describe("Streaming R2 catalog reader & queue OOM bounds", () => {
  it("streams UTF-8 multi-byte chunks, escaped strings, nested items arrays, and validates EOF", async () => {
    const fixture = {
      version: 1,
      daily_run_date: "2026-12-25",
      recommendations: {
        keys: ["ai"],
        items: [{ nested: "should_not_emit", url: "https://ignored.example/nested" }],
      },
      items: [
        {
          canonical_url: "https://a.example/post-1",
          title: '中文测试 🚀 "quoted {braces} \\ slash"',
          tags: ["ai", "systems"],
        },
        {
          canonical_url: "https://b.example/post-2",
          title: "Second essay with 😀 emoji",
        },
        {
          canonical_url: "https://c.example/post-3",
          title: "Final essay",
        },
      ],
      tail_flag: true,
    };
    const raw = JSON.stringify(fixture);
    const { body, size } = makeChunkedR2Body(raw, 7);
    const seen = [];
    const result = await streamCatalogSnapshot(
      {
        key: "discover/catalog_v1.json",
        size,
        body,
        async json() {
          throw new Error("should not call json() when body stream is present");
        },
      },
      {
        verifyByteLength: size,
        onItem(item) {
          seen.push(item);
        },
      },
    );
    assert.equal(result.stoppedEarly, false);
    assert.equal(result.totalItems, 3);
    assert.equal(result.bytesRead, size);
    assert.deepEqual(seen, fixture.items);
    assert.equal(result.header.daily_run_date, "2026-12-25");
    assert.equal(result.header.tail_flag, true);
    assert.deepEqual(result.header.recommendations.items, fixture.recommendations.items);

    const largeItems = Array.from({ length: 120 }, (_, i) => ({
      canonical_url: `https://scale.example/post-${i}`,
      title: `Article number ${i} padding payload to span multiple stream chunks cleanly`,
    }));
    const largeChunked = makeChunkedR2Body(JSON.stringify({ version: 1, items: largeItems }), 256);
    const stopped = [];
    const early = await streamCatalogSnapshot(
      {
        key: "discover/catalog_v1.json",
        size: largeChunked.size,
        body: largeChunked.body,
        async json() {
          throw new Error("should not call json()");
        },
      },
      {
        allowEarlyStop: true,
        onItem(item) {
          stopped.push(item.canonical_url);
          if (stopped.length >= 3) return false;
        },
      },
    );
    assert.equal(early.stoppedEarly, true);
    assert.equal(early.header, null);
    assert.equal(early.totalItems, 3);
    assert.ok(
      largeChunked.getChunksPulled() < largeChunked.totalChunks,
      `Expected early stop before reading all ${largeChunked.totalChunks} chunks (pulled ${largeChunked.getChunksPulled()})`,
    );

    const malformedStreams = [
      '{"version":1,"items":[{"id":1},]}',
      '{"version":1,"items":[{"id":1}',
    ];
    for (const bad of malformedStreams) {
      const streamBad = makeChunkedR2Body(bad, 5);
      await assert.rejects(
        () =>
          streamCatalogSnapshot(
            { key: "bad.json", size: streamBad.size, body: streamBad.body, async json() { return {}; } },
            { onItem() {} },
          ),
        SyntaxError,
      );
    }

    const mismatch = makeChunkedR2Body(JSON.stringify({ version: 1, items: [{ id: 1 }] }), 10);
    await assert.rejects(
      () =>
        streamCatalogSnapshot(
          { key: "bad-len.json", size: mismatch.size + 5, body: mismatch.body, async json() { return {}; } },
          { verifyByteLength: mismatch.size + 5, onItem() {} },
        ),
      /invalid_catalog_object/,
    );

    // Non-object primitives & malformed JSON inside "items" MUST reject with SyntaxError.
    const invalidElementStreams = [
      '{"version":1,"items":["foo"]}',
      '{"version":1,"items":["foo" {"a":1}]}',
      '{"version":1,"items":[123]}',
      '{"version":1,"items":[null]}',
      '{"version":1,"items":[true]}',
      '{"version":1,"items":[[{"nested":1}]]}',
    ];
    for (const badElem of invalidElementStreams) {
      const s = makeChunkedR2Body(badElem, 4);
      await assert.rejects(
        () => streamCatalogSnapshot({ key: "bad-elem.json", size: s.size, body: s.body, async json() { return {}; } }, { onItem() {} }),
        SyntaxError,
        `Expected SyntaxError for ${badElem}`,
      );
    }

    // Empty "items": [], "items": null, and missing "items" parity between streaming and .json() fallback.
    for (const shape of [
      { version: 1, items: [] },
      { version: 1, items: null },
      { version: 1, note: "missing items key" },
    ]) {
      const s = makeChunkedR2Body(JSON.stringify(shape), 5);
      const streamedItems = [];
      const resStream = await streamCatalogSnapshot(
        { key: "shape.json", size: s.size, body: s.body, async json() { throw new Error("should stream"); } },
        { onItem(it) { streamedItems.push(it); } },
      );
      const resFallback = await streamCatalogSnapshot(
        { key: "shape.json", size: s.size, async json() { return structuredClone(shape); } },
        { onItem() {} },
      );
      assert.equal(streamedItems.length, 0);
      assert.equal(resStream.totalItems, 0);
      assert.equal(resFallback.totalItems, 0);
      assert.deepEqual(resStream.header, shape);
      assert.deepEqual(resFallback.header, shape);
    }

    // verifyByteLength + allowEarlyStop succeeds on early exit without false length mismatch,
    // and truncates fail when allowEarlyStop is false.
    const earlyWithLen = makeChunkedR2Body(
      JSON.stringify({ version: 1, items: [{ a: 1 }, { a: 2 }, { a: 3 }] }),
      16,
    );
    const earlyRes = await streamCatalogSnapshot(
      { key: "early-len.json", size: earlyWithLen.size, body: earlyWithLen.body, async json() { return {}; } },
      {
        allowEarlyStop: true,
        verifyByteLength: earlyWithLen.size,
        onItem() {
          return false;
        },
      },
    );
    assert.equal(earlyRes.stoppedEarly, true);
    assert.equal(earlyRes.totalItems, 1);

    const truncatedStream = makeChunkedR2Body('{"version":1,"items":[{"a":1}]', 8);
    await assert.rejects(
      () =>
        streamCatalogSnapshot(
          { key: "trunc.json", size: truncatedStream.size + 1, body: truncatedStream.body, async json() { return {}; } },
          { onItem() {} },
        ),
      SyntaxError,
    );
  });

  it("streams author catalog lookups and stops early once author/domain caps fill", async () => {
    const items = [];
    for (let i = 0; i < 12; i += 1) {
      items.push({
        canonical_url: `https://multi-writer.example/articles/piece-${i}`,
        title: `Piece ${i}`,
        author_name: `Writer ${String.fromCharCode(65 + i)} Person`,
        source_domain: "multi-writer.example",
        source_name: "Multi Writer",
        content_kind: "article",
      });
    }
    const raw = JSON.stringify({ version: 1, daily_run_date: "2026-12-25", items });
    let lastChunkInfo = null;
    const fakeBucket = {
      async get(key) {
        if (key !== "discover/catalog_v1.json") return null;
        lastChunkInfo = makeChunkedR2Body(raw, 128);
        return {
          key,
          size: lastChunkInfo.size,
          body: lastChunkInfo.body,
          async json() {
            throw new Error("should stream instead of json()");
          },
        };
      },
    };
    const distinct = await countDistinctCatalogAuthorsForDomain(
      { CONTENT_BUCKET: fakeBucket },
      "multi-writer.example",
    );
    assert.equal(distinct.distinctCount, 5);
    assert.ok(lastChunkInfo.getChunksPulled() < lastChunkInfo.totalChunks);

    const matched = await fetchR2CatalogArticlesForAuthor(
      { CONTENT_BUCKET: fakeBucket },
      { authorName: "Writer B Person", domain: "multi-writer.example" },
    );
    assert.equal(matched.length, 1);
    assert.equal(matched[0].url, "https://multi-writer.example/articles/piece-1");
  });

  it("streams catalog witness during revalidateArticles (including carried_from) and storedArticleDigests", async () => {
    const day = "2026-12-25";
    const nowIso = new Date().toISOString();
    const otherItem = {
      canonical_url: "https://other.example/essay-1",
      source_domain: "other.example",
      source_slug: "other",
      content_kind: "article",
    };
    const carriedItem = {
      id: "carried-1",
      canonical_url: "https://carried.example/essay-prior",
      title: "Carried Essay About Distributed Systems",
      summary: "Substantive long-form technical analysis retained from prior publication.",
      source_name: "Carried Journal",
      source_domain: "carried.example",
      source_slug: "carried",
      detected_language: "en",
      topics: ["systems"],
      reading_time_minutes: 8,
      published_at: nowIso,
      discovered_at: nowIso,
      quality_weight: 0.9,
      content_kind: "article",
      carried_from: nowIso,
    };
    const witnessRaw = JSON.stringify({
      version: 1,
      daily_run_date: day,
      generated_at: nowIso,
      run_completed_at: nowIso,
      items: [otherItem],
    });
    const withdrawnDigest = "a".repeat(64);
    const heldDigest = "b".repeat(64);
    const pubRaw = JSON.stringify({
      version: 1,
      automated: true,
      daily_run_date: day,
      generated_at: nowIso,
      withdrawn_article_digests: [withdrawnDigest],
      unproved_prior_approvals: { [heldDigest]: true },
      items: [
        { canonical_url: "https://pub.example/a?utm_source=x", content_kind: "article" },
        { canonical_url: "https://pub.example/ep1", content_kind: "podcast_episode" },
      ],
    });

    const streamNoJsonBucket = (entries) => ({
      async get(key) {
        const text = entries.get(key);
        if (text === undefined) return null;
        const { body, size } = makeChunkedR2Body(text, 64);
        return {
          key,
          etag: "a".repeat(32),
          httpEtag: `"${"a".repeat(32)}"`,
          version: "v1",
          size,
          body,
          async json() {
            throw new Error(`Unexpected full json() call on ${key}`);
          },
        };
      },
      async head() { return null; },
      async list() { return { objects: [], truncated: false }; },
    });

    const witnessKey = discoverCatalogWitnessKey(day);
    const entries = new Map([[witnessKey, witnessRaw]]);
    const validCarried = await revalidateArticles(
      { CONTENT_BUCKET: streamNoJsonBucket(entries) },
      day,
      [carriedItem],
      () => true,
      false,
      undefined,
      new Set(),
    );
    assert.equal(validCarried.has(carriedItem.canonical_url), true);

    entries.set(witnessKey, JSON.stringify({
      version: 1,
      daily_run_date: day,
      generated_at: nowIso,
      run_completed_at: nowIso,
      items: [],
    }));
    await assert.rejects(
      () =>
        revalidateArticles(
          { CONTENT_BUCKET: streamNoJsonBucket(entries) },
          day,
          [carriedItem],
          () => true,
          false,
          undefined,
          new Set(),
        ),
      /reading_catalog_not_current/,
    );

    const digests = await storedArticleDigests(
      streamNoJsonBucket(new Map([[PUBLISHED_READING_KEY, pubRaw]])),
    );
    assert.equal(digests.has(readingDigest("https://pub.example/a?utm_source=x")), true);
    assert.equal(digests.has(readingDigest("https://pub.example/a")), true);
    assert.equal(digests.has(withdrawnDigest), true);
    assert.equal(digests.has(heldDigest), true);
    assert.equal(digests.has(readingDigest("https://pub.example/ep1")), false);
  });
});
