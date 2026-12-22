import assert from "node:assert/strict";
import { afterEach, describe, it } from "node:test";
import { getContainer } from "@cloudflare/containers";

import { handleAuthorAvatarServe } from "../author-registry.ts";
import {
  applyPublisherDiversityCap,
  buildSectionItems,
} from "../discover.ts";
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
  for (const [key, value] of initialEntries) {
    if (value instanceof Uint8Array) {
      store.set(key, { bytes: value, httpMetadata: {}, customMetadata: {} });
    } else {
      const text = typeof value === "string" ? value : JSON.stringify(value);
      store.set(key, {
        bytes: new TextEncoder().encode(text),
        text,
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
    async get(key) {
      counts.gets += 1;
      const entry = store.get(key);
      if (!entry) return null;
      const bytes = entry.bytes;
      const rawText = entry.text ?? new TextDecoder().decode(bytes);
      return {
        key,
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
        size: entry.bytes.byteLength,
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
      };
    },
    async put(key, value, options) {
      counts.puts += 1;
      const bytes =
        value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : new TextEncoder().encode(String(value));
      store.set(key, {
        bytes,
        text: typeof value === "string" ? value : undefined,
        httpMetadata: options?.httpMetadata ?? {},
        customMetadata: options?.customMetadata ?? {},
      });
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

  it("TTS R2 cache hit performs 0 RevenueCat calls, 0 upstream TTS fetches, and 1 R2 GET", async () => {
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
});
