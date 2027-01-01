import assert from "node:assert/strict";
import test from "node:test";
import {
  DISCOVER_CAPTURE_CHECKPOINT_BATCH_SIZE,
  DISCOVER_CAPTURE_MAX_SUBREQUESTS,
  CURATED_DISCOVER_SOURCES,
  buildExposureFatigueLookup,
  buildSectionItems,
  getOrBuildEditionIndex,
  handleDiscoverFeed,
  handleDiscoverSectionPage,
  hasPendingDiscoverCaptureCheckpoint,
  hydrateDiscoverCardsWithPublisherBrandRegistry,
  mergeDiscoverSourceDirectories,
  parseApplePodcastsTopEpisodesJson,
  rankRelatedArticles,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
  sourceStateDigest,
  sourceStateDigestWithFeedKey,
} from "../discover.ts";
import { DISCOVER_CARD_CHROME_KEY, loadDiscoverCardChrome } from "../discover-card-chrome.ts";
import { buildDiscoverRecommendations } from "../discover-exposure.ts";
import {
  buildPositiveSourceHostSet,
  interleaveDiscoverHomePools,
  precomputeRankingItemSignals,
} from "../discover-ranking.ts";
import { lookupPublisherBrandBatch } from "../publisher-brand.ts";
import { publisherHost } from "../rss-only.ts";
import {
  DJANGO_SYNC_BATCH_SIZE,
  DJANGO_SYNC_MAX_CHUNKS_PER_INVOCATION,
  catalogItemsFingerprint,
  handleDiscoverCatalogPgSyncQueue,
} from "../discover-catalog-sync.ts";
import {
  DEFAULT_DISCOVER_OPERATING_POLICY,
  computeOperatingPolicyDigest,
} from "../discover-operating-policy.ts";
import {
  PUBLISHED_READING_KEY,
  cachedRssOnlyOrigins,
  createDiscoverRequestProofCache,
  publishedReading,
  readingDigest,
  readingKey,
  resetPublishedReadingCacheForTests,
} from "../public-reading.ts";
import {
  SERVING_ACTIVE_SOURCES_TTL_MS,
  invalidateServingActiveReadingSourcesCache,
} from "../reading-catalog.ts";
import {
  PROJECTION_WAKE_DELAY_SECONDS,
  requestProjection,
} from "../reading-store.ts";
import {
  resetRssOnlyCacheForTests,
  rssOnlyOrigins,
} from "../rss-only.ts";
import {
  JEV_ARTICLE_INTEL_VERSION,
  evaluateDiscoverArticleJevAnswers,
} from "../jev.ts";
import { sha256Hex } from "../r2-cache.ts";
import { servingAuthority } from "../serving-authority.ts";
import { runDailyReading } from "../daily-reading.ts";

function createConditionalR2Bucket() {
  const store = new Map();
  let versionCounter = 0;
  const stats = {
    getCalls: 0,
    conditional304Hits: 0,
    fullBodyReads: 0,
    putCalls: 0,
    headCalls: 0,
    putsByKey: new Map(),
  };

  function makeMeta(key, rec) {
    return {
      key,
      etag: rec.etag,
      httpEtag: `"${rec.etag}"`,
      version: rec.version,
      size: rec.bytes.length,
      uploaded: rec.uploaded,
      customMetadata: rec.customMetadata,
    };
  }

  return {
    store,
    stats,
    async get(key, options) {
      stats.getCalls += 1;
      const rec = store.get(key);
      if (!rec) return null;
      if (options?.onlyIf?.etagDoesNotMatch && options.onlyIf.etagDoesNotMatch === rec.etag) {
        stats.conditional304Hits += 1;
        return makeMeta(key, rec);
      }
      stats.fullBodyReads += 1;
      return {
        ...makeMeta(key, rec),
        body: rec.bytes,
        async text() {
          return rec.bytes;
        },
        async json() {
          return JSON.parse(rec.bytes);
        },
        async arrayBuffer() {
          return new TextEncoder().encode(rec.bytes).buffer;
        },
      };
    },
    async head(key) {
      stats.headCalls += 1;
      const rec = store.get(key);
      return rec ? makeMeta(key, rec) : null;
    },
    async put(key, value, options) {
      const existing = store.get(key);
      if (options?.onlyIf?.etagMatches && (!existing || existing.etag !== options.onlyIf.etagMatches)) {
        return null;
      }
      if (options?.onlyIf?.etagDoesNotMatch === "*" && existing) {
        return null;
      }
      if (options?.onlyIf instanceof Headers && options.onlyIf.get("if-none-match") === "*" && existing) {
        return null;
      }
      stats.putCalls += 1;
      stats.putsByKey.set(key, (stats.putsByKey.get(key) ?? 0) + 1);
      const bytes = typeof value === "string" ? value : JSON.stringify(value);
      versionCounter += 1;
      const etag = versionCounter.toString(16).padStart(32, "0");
      const rec = {
        bytes,
        etag,
        version: `v-${versionCounter}`,
        uploaded: new Date(),
        customMetadata: options?.customMetadata,
      };
      store.set(key, rec);
      return makeMeta(key, rec);
    },
    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) store.delete(k);
    },
    async list({ prefix = "" } = {}) {
      const objects = [];
      for (const [key, rec] of store.entries()) {
        if (key.startsWith(prefix)) objects.push(makeMeta(key, rec));
      }
      return { objects, truncated: false };
    },
  };
}

function makeQueueRecorder() {
  const sent = [];
  const batches = [];
  return {
    sent,
    batches,
    async send(body, options) {
      sent.push({ body, options });
    },
    async sendBatch(items) {
      const normalized = items.map((entry) => entry.body);
      batches.push(normalized);
      for (const entry of items) {
        sent.push({ body: entry.body, options: entry.delaySeconds !== undefined ? { delaySeconds: entry.delaySeconds } : undefined });
      }
    },
  };
}

function makeArticle(index, overrides = {}) {
  const host = `pub-${index}.example.org`;
  const nowIso = new Date().toISOString();
  const url = `https://${host}/essays/article-${index}`;
  return {
    id: `art-${index}`,
    canonical_url: url,
    title: `Deep analytical essay about distributed systems ${index}`,
    summary: `An independent investigation into architecture and performance number ${index}.`,
    author_name: `Author ${index}`,
    author_slug: `author-${index}`,
    source_slug: `source-${index}`,
    source_name: `Publication ${index}`,
    source_domain: host,
    cover_image_url: null,
    detected_language: "en",
    topics: ["technology", index % 2 === 0 ? "science" : "economics"],
    reading_time_minutes: 8,
    word_count: 1600,
    published_at: nowIso,
    discovered_at: nowIso,
    content_kind: "article",
    rights_state: "metadata_only",
    quality_weight: 0.85,
    jev_assessed: true,
    jev_assessed_at: nowIso,
    jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report",
    jev_composite_score: 0.82,
    approval_proof_cutoff_at: nowIso,
    ...overrides,
  };
}

test("P0-1: refreshDiscoverCatalog checkpoints incrementally, yields at subrequest budget via discover_cycle, and completes without duplicate polls", async (t) => {
  resetDiscoverCacheForTests();
  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const today = new Date().toISOString().slice(0, 10);
  const nowRfc = new Date().toUTCString();

  const sources = Array.from({ length: 40 }, (_, i) => ({
    slug: `scale-source-${i}`,
    name: `Scale Source ${i}`,
    domain: `scale-${i}.example.org`,
    feedUrl: `https://scale-${i}.example.org/rss.xml`,
    adapter: "rss",
    sourceCategory: "independent_blog",
    topics: ["technology"],
    kind: "publisher",
    isActive: true,
    qualityWeight: 0.8,
    dailyCandidateBudget: 5,
  }));

  const fetchCounts = new Map();
  let activeFetches = 0;
  let maxConcurrentFetches = 0;

  t.mock.method(globalThis, "fetch", async (input) => {
    const url = String(input);
    const match = /^https:\/\/scale-(\d+)\.example\.org\/rss\.xml$/.exec(url);
    assert.ok(match, `unexpected fetch url: ${url}`);
    const idx = Number(match[1]);
    fetchCounts.set(idx, (fetchCounts.get(idx) ?? 0) + 1);
    activeFetches += 1;
    maxConcurrentFetches = Math.max(maxConcurrentFetches, activeFetches);
    // Make source 0 intentionally slower to verify sliding-window pool does not barrier-stall
    await new Promise((resolve) => setTimeout(resolve, idx === 0 ? 35 : 2));
    activeFetches -= 1;
    const xml = `<?xml version="1.0"?><rss version="2.0"><channel><title>Scale ${idx}</title><item>
      <title>Essay ${idx} on resilient systems</title>
      <link>https://scale-${idx}.example.org/posts/essay-${idx}</link>
      <description>Detailed independent essay ${idx} covering engineering trade-offs.</description>
      <pubDate>${nowRfc}</pubDate>
    </item></channel></rss>`;
    return new Response(xml, { status: 200, headers: { "Content-Type": "application/rss+xml", ETag: `"etag-${idx}"` } });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_PUBLIC_READING: "true",
  };

  assert.equal(DISCOVER_CAPTURE_CHECKPOINT_BATCH_SIZE, 32);
  assert.equal(DISCOVER_CAPTURE_MAX_SUBREQUESTS, 250);

  // Hop 1: subrequest budget stops well before all 40 sources, checkpoints incrementally, and enqueues discover_cycle
  const hop1 = await refreshDiscoverCatalog(env, undefined, sources, {
    dailyRunDate: today,
    enrichCovers: false,
    maxSubrequestsPerInvocation: 30,
    checkpointFlushEverySources: 6,
    domainConcurrency: 8,
  });

  assert.equal(hop1.collection_continuation_pending, true);
  assert.equal(hop1.item_count, 0);
  assert.ok(hop1.synced_sources >= 1 && hop1.synced_sources < 40, `expected partial progress, got ${hop1.synced_sources}`);
  assert.ok(maxConcurrentFetches > 1, `expected concurrent sliding-window fetching, got max ${maxConcurrentFetches}`);
  assert.equal(await hasPendingDiscoverCaptureCheckpoint(env, today), true);
  assert.equal(bucket.store.has("discover/catalog_v1.json"), false, "must not publish partial raw catalog on yield");
  const checkpointPutsAfterHop1 = bucket.stats.putsByKey.get("discover/acquisition/v1/feed-capture-current.json") ?? 0;
  assert.ok(checkpointPutsAfterHop1 >= 2, `expected incremental checkpoint flushes, got ${checkpointPutsAfterHop1}`);
  const cycleMessages = queue.sent.filter((m) => m.body.kind === "discover_cycle" && m.body.day === today);
  assert.equal(cycleMessages.length, 1, "yield must enqueue exactly one discover_cycle continuation");

  // Resume hops until completion
  let finalSnapshot = hop1;
  let hops = 1;
  while (finalSnapshot.collection_continuation_pending && hops < 10) {
    hops += 1;
    finalSnapshot = await refreshDiscoverCatalog(env, undefined, sources, {
      dailyRunDate: today,
      enrichCovers: false,
      maxSubrequestsPerInvocation: 30,
      checkpointFlushEverySources: 6,
      domainConcurrency: 8,
    });
  }

  assert.equal(finalSnapshot.collection_continuation_pending, undefined);
  assert.equal(finalSnapshot.item_count, 40);
  assert.equal(finalSnapshot.synced_sources, 40);
  assert.equal(await hasPendingDiscoverCaptureCheckpoint(env, today), false);
  // Every single feed was polled strictly once across all continuation hops!
  for (let i = 0; i < 40; i += 1) {
    assert.equal(fetchCounts.get(i), 1, `source ${i} should be fetched exactly once, got ${fetchCounts.get(i)}`);
  }
});

test("P0-1: refreshDiscoverCatalog dispatches brand enrichment via IMPORT_QUEUE.sendBatch in chunks of 100", async (t) => {
  resetDiscoverCacheForTests();
  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const nowRfc = new Date().toUTCString();

  const sources = Array.from({ length: 125 }, (_, i) => ({
    slug: `brand-src-${i}`,
    name: `Brand Pub ${i}`,
    domain: `brand-pub-${i}.example.org`,
    feedUrl: `https://brand-pub-${i}.example.org/feed.xml`,
    adapter: "rss",
    sourceCategory: "independent_blog",
    topics: ["technology"],
    kind: "publisher",
    isActive: true,
    qualityWeight: 0.85,
    dailyCandidateBudget: 3,
  }));

  t.mock.method(globalThis, "fetch", async (input) => {
    const url = String(input);
    const match = /^https:\/\/brand-pub-(\d+)\.example\.org\/feed\.xml$/.exec(url);
    assert.ok(match, `unexpected url: ${url}`);
    const idx = Number(match[1]);
    return new Response(
      `<?xml version="1.0"?><rss version="2.0"><channel><title>Brand ${idx}</title><item>
        <title>Independent Engineering Essay ${idx}</title>
        <link>https://brand-pub-${idx}.example.org/essay-${idx}</link>
        <description>Deep technical analysis for brand batch dispatch test ${idx}.</description>
        <pubDate>${nowRfc}</pubDate>
      </item></channel></rss>`,
      { status: 200, headers: { "Content-Type": "application/rss+xml" } }
    );
  });

  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    PUBLISHER_BRAND_FIRECRAWL_ENABLED: "true",
    FIRECRAWL_API_KEY: "test-key",
  };

  await refreshDiscoverCatalog(env, undefined, sources, { enrichCovers: false });

  const brandBatches = queue.batches.filter((batch) => batch.every((m) => m.kind === "publisher_brand_enrich"));
  assert.deepEqual(
    brandBatches.map((b) => b.length),
    [100, 25],
    "125 domains must dispatch in 2 sendBatch calls of [100, 25]"
  );
});

test("P0-4: discover-catalog-sync uses batch size 50, compact O(1) offset checkpoints, and yields cleanly across continuation", async (t) => {
  assert.equal(DJANGO_SYNC_BATCH_SIZE, 50);
  assert.equal(DJANGO_SYNC_MAX_CHUNKS_PER_INVOCATION, 16);

  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const syncKey = "full:2026-12-22";
  const items = Array.from({ length: 175 }, (_, i) => makeArticle(i));
  const fingerprint = await catalogItemsFingerprint(items);
  const outboxKey = `discover/pg_sync_outbox/${encodeURIComponent(syncKey)}.json`;
  const progressKey = `discover/pg_sync_progress/${encodeURIComponent(syncKey)}.json`;

  await bucket.put(
    outboxKey,
    JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-22",
      queued_at: "2026-12-22T05:00:00.000Z",
      items_fingerprint: fingerprint,
      captured_items: items,
      run: { generated_at: "2026-12-22T05:00:00.000Z", completion_time_source: "run_completed_at" },
    })
  );

  const postedBatches = [];
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    const payload = JSON.parse(init.body);
    postedBatches.push(payload);
    return Response.json({
      ok: true,
      sync_key: payload.sync_key,
      run_date: payload.run_date,
      items_upserted: payload.items.length,
      blocked_items: 0,
      skipped_items: 0,
    });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    BACKEND_ORIGIN: "https://django.example.internal",
    WORKER_SHARED_SECRET: "secret",
  };

  // Invocation 1: maxChunksPerInvocation=2 -> posts [50, 50], checkpoints offset=100, yields & enqueues continuation
  const events1 = [];
  await handleDiscoverCatalogPgSyncQueue(
    [
      {
        body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-22", queued_at: "2026-12-22T05:00:00.000Z" },
        attempts: 1,
        ack() { events1.push("ack"); },
        retry() { events1.push("retry"); },
      },
    ],
    env,
    [],
    { maxChunksPerInvocation: 2 }
  );

  assert.deepEqual(events1, ["ack"]);
  assert.deepEqual(postedBatches.map((b) => b.items.length), [50, 50]);
  assert.equal(queue.sent.length, 1);
  assert.equal(queue.sent[0].body.kind, "discover_catalog_pg_sync");

  const progressRaw = bucket.store.get(progressKey)?.bytes;
  assert.ok(progressRaw, "compact progress checkpoint must be written on yield");
  assert.ok(progressRaw.length < 500, `progress record must be O(1) compact (<500 bytes), got ${progressRaw.length}`);
  const progress = JSON.parse(progressRaw);
  assert.equal(progress.completed_offset, 100);
  assert.deepEqual(progress.completed_canonical_urls, []);
  assert.equal(progress.run_replicated, true);

  // Invocation 2: processes continuation message -> posts remaining [50, 25], cleans up outbox & progress
  const events2 = [];
  await handleDiscoverCatalogPgSyncQueue(
    [
      {
        body: queue.sent[0].body,
        attempts: 1,
        ack() { events2.push("ack"); },
        retry() { events2.push("retry"); },
      },
    ],
    env,
    [],
    { maxChunksPerInvocation: 2 }
  );

  assert.deepEqual(events2, ["ack"]);
  assert.deepEqual(postedBatches.map((b) => b.items.length), [50, 50, 50, 25]);
  assert.equal(postedBatches[2].items[0].canonical_url, items[100].canonical_url);
  assert.equal(postedBatches[2].run, undefined, "run must not be re-posted on continuation");
  assert.equal(bucket.store.has(outboxKey), false);
  assert.equal(bucket.store.has(progressKey), false);
});

test("P0-4 regression: re-ordered retry with identical items_fingerprint restarts safely from offset 0 without skipping items", async (t) => {
  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const syncKey = "full:reordered-2026-12-22";
  const items = Array.from({ length: 120 }, (_, i) => makeArticle(i));
  const fingerprint = await catalogItemsFingerprint(items);
  const outboxKey = `discover/pg_sync_outbox/${encodeURIComponent(syncKey)}.json`;
  const progressKey = `discover/pg_sync_progress/${encodeURIComponent(syncKey)}.json`;

  await bucket.put(
    outboxKey,
    JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-22",
      queued_at: "2026-12-22T05:00:00.000Z",
      items_fingerprint: fingerprint,
      captured_items: items,
      run: { generated_at: "2026-12-22T05:00:00.000Z", completion_time_source: "run_completed_at" },
    })
  );

  const postedUrls = new Set();
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    const payload = JSON.parse(init.body);
    for (const item of payload.items) postedUrls.add(item.canonical_url);
    return Response.json({
      ok: true,
      sync_key: payload.sync_key,
      run_date: payload.run_date,
      items_upserted: payload.items.length,
      blocked_items: 0,
      skipped_items: 0,
    });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    BACKEND_ORIGIN: "https://django.example.internal",
    WORKER_SHARED_SECRET: "secret",
  };

  // Hop 1 yields after posting items[0..49] and saves completed_offset=50 + items_order_fingerprint
  await handleDiscoverCatalogPgSyncQueue(
    [{
      body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-22", queued_at: "2026-12-22T05:00:00.000Z" },
      attempts: 1,
      ack() {},
      retry() { assert.fail("unexpected retry"); },
    }],
    env,
    [],
    { maxChunksPerInvocation: 1 }
  );
  assert.equal(postedUrls.size, 50);
  const savedProgress = JSON.parse(bucket.store.get(progressKey).bytes);
  assert.equal(savedProgress.completed_offset, 50);
  assert.match(savedProgress.items_order_fingerprint, /^[a-f0-9]{64}$/);

  // Simulate re-ordered item array with the EXACT same item set (same order-invariant items_fingerprint!)
  const reversedItems = [...items].reverse();
  assert.equal(await catalogItemsFingerprint(reversedItems), fingerprint);
  await bucket.put(
    outboxKey,
    JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-22",
      queued_at: "2026-12-22T05:00:00.000Z",
      items_fingerprint: fingerprint,
      captured_items: reversedItems,
      run: { generated_at: "2026-12-22T05:00:00.000Z", completion_time_source: "run_completed_at" },
    })
  );

  // Hop 2 sees mismatched items_order_fingerprint -> restarts safely from offset 0 so items[50..119] are never skipped!
  const hop2Events = [];
  await handleDiscoverCatalogPgSyncQueue(
    [{
      body: queue.sent[0].body,
      attempts: 1,
      ack() { hop2Events.push("ack"); },
      retry() { hop2Events.push("retry"); },
    }],
    env,
    [],
    { maxChunksPerInvocation: 10 }
  );

  assert.deepEqual(hop2Events, ["ack"]);
  assert.equal(postedUrls.size, 120, "100% of items must be posted even if item ordering changed across retry");
  for (const item of items) {
    assert.equal(postedUrls.has(item.canonical_url), true, `missing item ${item.canonical_url}`);
  }
  assert.equal(bucket.store.has(outboxKey), false);
});

test("P0-4 regression: legacy non-prefix completed_canonical_urls + mid-batch failure/yield never skips unposted items", async (t) => {
  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const syncKey = "full:legacy-non-prefix-2026-12-22";
  const items = Array.from({ length: 150 }, (_, i) => makeArticle(i));
  const fingerprint = await catalogItemsFingerprint(items);
  const outboxKey = `discover/pg_sync_outbox/${encodeURIComponent(syncKey)}.json`;
  const progressKey = `discover/pg_sync_progress/${encodeURIComponent(syncKey)}.json`;

  await bucket.put(
    outboxKey,
    JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-22",
      queued_at: "2026-12-22T05:00:00.000Z",
      items_fingerprint: fingerprint,
      captured_items: items,
      run: { generated_at: "2026-12-22T05:00:00.000Z", completion_time_source: "run_completed_at" },
    })
  );

  // Seed legacy non-prefix progress: ONLY items[100..149] are already completed (no completed_offset)
  const legacyCompletedTail = items.slice(100, 150).map((i) => i.canonical_url);
  await bucket.put(
    progressKey,
    JSON.stringify({
      kind: "discover_catalog_pg_sync_progress",
      sync_key: syncKey,
      items_fingerprint: fingerprint,
      completed_canonical_urls: legacyCompletedTail,
      run_replicated: false,
      updated_at: "2026-12-22T05:01:00.000Z",
    })
  );

  const postedUrls = [];
  let failSecondChunk = true;
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    const payload = JSON.parse(init.body);
    if (failSecondChunk && payload.items[0]?.canonical_url === items[50].canonical_url) {
      throw new Error("simulated transient failure on chunk 1");
    }
    for (const item of payload.items) postedUrls.push(item.canonical_url);
    return Response.json({
      ok: true,
      sync_key: payload.sync_key,
      run_date: payload.run_date,
      items_upserted: payload.items.length,
      blocked_items: 0,
      skipped_items: 0,
    });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    BACKEND_ORIGIN: "https://django.example.internal",
    WORKER_SHARED_SECRET: "secret",
  };

  // Resume #1: posts items[0..49], then fails on items[50..99] -> must checkpoint completed_offset=50 AND preserve trailing legacyCompletedTail
  const events1 = [];
  await handleDiscoverCatalogPgSyncQueue(
    [{
      body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-22", queued_at: "2026-12-22T05:00:00.000Z" },
      attempts: 1,
      ack() { events1.push("ack"); },
      retry() { events1.push("retry"); },
    }],
    env,
    []
  );
  assert.deepEqual(events1, ["retry"]);
  assert.equal(postedUrls.length, 50);

  const midProgress = JSON.parse(bucket.store.get(progressKey).bytes);
  assert.equal(midProgress.completed_offset, 50, "completed_offset must advance strictly by contiguous prefix");
  assert.equal(midProgress.completed_canonical_urls.length, 50, "trailing legacy URLs >= completed_offset must be preserved");
  assert.equal(midProgress.completed_canonical_urls[0], items[100].canonical_url);

  // Resume #2: succeeds on items[50..99], skips legacy items[100..149] without re-posting, and completes cleanly
  failSecondChunk = false;
  const events2 = [];
  await handleDiscoverCatalogPgSyncQueue(
    [{
      body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-22", queued_at: "2026-12-22T05:00:00.000Z" },
      attempts: 2,
      ack() { events2.push("ack"); },
      retry() { events2.push("retry"); },
    }],
    env,
    []
  );
  assert.deepEqual(events2, ["ack"]);
  assert.equal(postedUrls.length, 100, "must post exact unposted items[0..99] without skipping 50..99 or re-posting 100..149");
  assert.deepEqual(postedUrls, items.slice(0, 100).map((i) => i.canonical_url));
  assert.equal(bucket.store.has(outboxKey), false);
  assert.equal(bucket.store.has(progressKey), false);
});

test("P0-2 & P2-2: EditionIndex is memoized per (snapshot, policy.digest), guest section caches digest, and rankRelatedArticles preFiltered avoids redundant filtering", async () => {
  resetDiscoverCacheForTests();
  const bucket = createConditionalR2Bucket();
  const nowIso = new Date().toISOString();
  const items = Array.from({ length: 30 }, (_, i) => makeArticle(i));
  const snapshot = {
    version: 1,
    automated: true,
    podcast_sources_checked: true,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: nowIso.slice(0, 10),
    source_count: 30,
    synced_sources: 30,
    failed_sources: [],
    item_count: items.length,
    items,
  };
  const env = {
    CONTENT_BUCKET: bucket,
    DISCOVER_PUBLIC_READING: "true",
    DISCOVER_AUTOMATIC_READING: "true",
  };

  const idx1 = getOrBuildEditionIndex(snapshot, env, DEFAULT_DISCOVER_OPERATING_POLICY);
  const idx2 = getOrBuildEditionIndex(snapshot, env, DEFAULT_DISCOVER_OPERATING_POLICY);
  assert.equal(idx1, idx2, "same snapshot + policy digest must reuse exact EditionIndex instance");
  assert.equal(idx1.selectableInMemory.length, 30);
  assert.deepEqual(idx1.availableTopics, ["economics", "science", "technology"]);

  const altBody = {
    schema_version: 1,
    publisher_tiers: { top_publishers: ["reuters.com", "pub-0.example.org"], ordinary_publishers: [] },
    concentration_limits: { top_publisher_ceiling_pct: 10, normal_publisher_ceiling_pct: 5, independent_daily_cap: 2 },
    source_overrides: [],
  };
  const altPolicy = {
    ...DEFAULT_DISCOVER_OPERATING_POLICY,
    ...altBody,
    revision: 2,
    digest: computeOperatingPolicyDigest(altBody),
  };
  const idx3 = getOrBuildEditionIndex(snapshot, env, altPolicy);
  assert.notEqual(idx3, idx1, "different policy digest must build distinct EditionIndex");
  assert.equal(idx3.itemMeta.get(items[0])?.exposureCeiling, 10);
  assert.equal(idx1.itemMeta.get(items[0])?.exposureCeiling, 5);

  // Verify guest section page caches deterministic base-order cursor digest on EditionIndex
  await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snapshot));
  const req1 = new Request("https://api.readerpod.app/v1/discover/sections/top_picks?limit=20");
  const res1 = await handleDiscoverSectionPage(req1, "top_picks", env);
  assert.equal(res1.status, 200);
  const body1 = await res1.json();
  const cachedSnap = await publishedReading(env);
  const cachedIdx = getOrBuildEditionIndex(cachedSnap, env, DEFAULT_DISCOVER_OPERATING_POLICY);
  assert.ok(cachedIdx.baseOrderDigests.size >= 1, "guest section page should memoize baseOrderDigest on EditionIndex");

  const req2 = new Request("https://api.readerpod.app/v1/discover/sections/top_picks?limit=20");
  const res2 = await handleDiscoverSectionPage(req2, "top_picks", env);
  assert.equal(res2.status, 200);
  const body2 = await res2.json();
  assert.equal(body2.next_cursor, body1.next_cursor);

  // Verify rankRelatedArticles with preFiltered: true works accurately on large catalogs
  const largeCatalog = Array.from({ length: 400 }, (_, i) =>
    makeArticle(i, {
      title: i === 5 ? "Quantum error correction breakthroughs" : `Unrelated topic essay ${i}`,
      topics: i === 5 ? ["physics"] : ["economics"],
    })
  );
  const related = rankRelatedArticles(
    largeCatalog,
    { title: "Quantum error correction", topics: ["physics"], limit: 5, preFiltered: true },
    new Set()
  );
  assert.equal(related.length, 1);
  assert.equal(related[0].canonical_url, largeCatalog[5].canonical_url);
});

test("P1-5: rssOnlyOrigins uses ETag conditional GET caching and shares rssOnlyFacts via requestCache", async () => {
  resetRssOnlyCacheForTests();
  const bucket = createConditionalR2Bucket();
  await bucket.put("discover/rss-only/v1.json", JSON.stringify(["custom-newsletter.example"]));

  const first = await rssOnlyOrigins(bucket);
  assert.equal(first.has("custom-newsletter.example"), true);
  assert.equal(bucket.stats.fullBodyReads, 1);
  assert.equal(bucket.stats.conditional304Hits, 0);

  for (let i = 0; i < 4; i += 1) {
    const hit = await rssOnlyOrigins(bucket);
    assert.equal(hit, first, "304 conditional hit should return cached host set without re-parsing");
  }
  assert.equal(bucket.stats.fullBodyReads, 1);
  assert.equal(bucket.stats.conditional304Hits, 4);

  // Updating R2 object with a new ETag immediately invalidates and reloads
  await bucket.put("discover/rss-only/v1.json", JSON.stringify(["custom-newsletter.example", "second-letter.example"]));
  const updated = await rssOnlyOrigins(bucket);
  assert.equal(updated.has("second-letter.example"), true);
  assert.equal(bucket.stats.fullBodyReads, 2);

  // Sharing via requestCache deduplicates concurrent calls inside one HTTP request
  const getsBefore = bucket.stats.getCalls;
  const requestCache = createDiscoverRequestProofCache();
  const [a, b, c] = await Promise.all([
    cachedRssOnlyOrigins(bucket, requestCache),
    cachedRssOnlyOrigins(bucket, requestCache),
    cachedRssOnlyOrigins(bucket, requestCache),
  ]);
  assert.equal(a, b);
  assert.equal(b, c);
  assert.equal(bucket.stats.getCalls - getsBefore, 1, "requestCache must share a single rssOnlyOrigins lookup");
});

test("P2-4: requestProjection debounces discover_publish wakes (delaySeconds=15) and publish() parallelizes R2 HEAD checks", async (t) => {
  resetDiscoverCacheForTests();
  const bucket = createConditionalR2Bucket();
  const queue = makeQueueRecorder();
  const today = new Date().toISOString().slice(0, 10);
  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: queue,
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_PUBLIC_READING: "true",
    BACKEND_ORIGIN: "https://backend.example",
    WORKER_SHARED_SECRET: "secret",
  };

  assert.equal(PROJECTION_WAKE_DELAY_SECONDS, 15);
  await Promise.all(Array.from({ length: 10 }, () => requestProjection(env, today)));
  assert.equal(queue.sent.length, 1, "10 rapid projection wakes must coalesce into 1 queue message");
  assert.deepEqual(queue.sent[0].body, { kind: "discover_publish", day: today });
  assert.equal(queue.sent[0].options?.delaySeconds, 15);

  // Verify parallel R2 HEAD concurrency during publish() via discover_publish
  const nowIso = new Date().toISOString();
  const source = {
    slug: "parallel-head-src",
    name: "Parallel Head Pub",
    domain: "parallel-head.example.org",
    feed_url: "https://parallel-head.example.org/feed.xml",
    adapter: "rss",
    kind: "publisher",
    source_category: "independent_blog",
    is_active: true,
    is_withdrawn: false,
  };
  const dailyFeedKey = readingDigest(JSON.stringify([source.feed_url, source.domain, source.adapter]));
  const jevAnswers = {
    is_standalone_reading: { type: "noul", noul: 0.95 },
    is_promotional_dominant: { type: "noul", noul: 0.02 },
    is_seo_filler_or_repetitive: { type: "noul", noul: 0.03 },
    has_substantive_information: { type: "noul", noul: 0.92 },
    fits_canonical_topic: { type: "noul", noul: 0.9 },
    substantive_depth_score: { type: "score", score: 2.8 },
    content_format: { type: "choice", choice: "standalone_essay_or_report" },
    primary_topic: { type: "choice", choice: "technology" },
    timeliness_type: { type: "choice", choice: "evergreen_deep" },
  };
  const evalResult = evaluateDiscoverArticleJevAnswers(jevAnswers, { hasSummary: true });
  const items = await Promise.all(Array.from({ length: 24 }, async (_, i) => {
    const url = `https://parallel-head.example.org/essays/story-${i}`;
    const baseItem = makeArticle(i, {
      canonical_url: url,
      source_slug: source.slug,
      source_name: source.name,
      source_domain: source.domain,
      daily_feed_key: dailyFeedKey,
      approval_proof_cutoff_at: undefined,
    });
    const evidence = {
      content_kind: "article",
      domain: baseItem.source_domain,
      evidence_level: "excerpt",
      excerpt: baseItem.summary,
      source: baseItem.source_name,
      title: baseItem.title,
    };
    const evidenceHash = await sha256Hex(JSON.stringify(evidence));
    return {
      ...baseItem,
      jev_intel_version: JEV_ARTICLE_INTEL_VERSION,
      jev_evidence_level: "excerpt",
      jev_evidence_hash: evidenceHash,
      jev_answers: jevAnswers,
      jev_triage_action: evalResult.triageAction,
      jev_content_format: evalResult.contentFormat,
      jev_standalone_prob: evalResult.standaloneProbability,
      jev_composite_score: evalResult.compositeScore,
      jev_timeliness_type: "evergreen_deep",
    };
  }));

  // Seed catalog, selection, free receipts, and R2 article bodies
  const catalogSnapshot = {
    version: 1,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: today,
    source_count: 1,
    synced_sources: 1,
    failed_sources: [],
    item_count: items.length,
    items,
  };
  await bucket.put("discover/catalog_v1.json", JSON.stringify(catalogSnapshot));
  await bucket.put(
    `discover/acquisition/v1/${today}/selection.json`,
    JSON.stringify({
      day: today,
      started: nowIso,
      cursors: { priority: "", archive: "" },
      scanned: { recent: 0, priority: 0, archive: 0 },
      unavailable: [],
      items,
      reused: 0,
      classified: 0,
      cost: 0,
      error: null,
    })
  );
  for (const item of items) {
    const digest = readingDigest(item.canonical_url);
    await bucket.put(`discover/acquisition/v1/${today}/free/${digest}`, JSON.stringify({ at: nowIso, result: "saved" }), {
      customMetadata: { outcome: "saved" },
    });
    await bucket.put(readingKey(item.canonical_url), JSON.stringify({ canonical_url: item.canonical_url }), {
      customMetadata: { words: "1200" },
    });
  }

  let inFlightHeads = 0;
  let maxInFlightHeads = 0;
  const origHead = bucket.head.bind(bucket);
  bucket.head = async (key) => {
    if (key.startsWith("cache/discover-public/v1/")) {
      inFlightHeads += 1;
      maxInFlightHeads = Math.max(maxInFlightHeads, inFlightHeads);
      await new Promise((resolve) => setTimeout(resolve, 10));
      inFlightHeads -= 1;
    }
    return origHead(key);
  };

  t.mock.method(globalThis, "fetch", async (input) => {
    const url = String(input);
    if (url.endsWith("/v1/discover/catalog/source-directory")) {
      return Response.json({ sources: [source] });
    }
    throw new Error(`unexpected fetch: ${url}`);
  });

  await runDailyReading(env, { kind: "discover_publish", day: today });
  assert.ok(maxInFlightHeads >= 4, `expected parallel R2 HEAD checks (concurrency 16), got max ${maxInFlightHeads}`);
  const published = await bucket.get(PUBLISHED_READING_KEY);
  assert.ok(published, "discover_publish should write current.json");
  const publishedData = await published.json();
  assert.equal(publishedData.item_count, 24);
});

test("Recommender P0-3 Edge: podcast servingAuthority uses purpose=acquisition with 60s isolate cache and fail-closed invalidation", async (t) => {
  resetDiscoverCacheForTests();
  resetPublishedReadingCacheForTests();
  const bucket = createConditionalR2Bucket();
  const nowIso = new Date().toISOString();
  const podcastSource = CURATED_DISCOVER_SOURCES.find((row) => row.adapter === "apple_podcasts_episodes");
  assert.ok(podcastSource);

  const episodes = parseApplePodcastsTopEpisodesJson(
    {
      feed: {
        results: [
          {
            id: "4242",
            name: "Edge Performance Deep Dive",
            kind: "podcast-episodes",
            artistName: "Systems Show",
            url: "https://podcasts.apple.com/us/podcast/systems-show/id999?i=4242",
            releaseDate: nowIso,
          },
        ],
      },
    },
    podcastSource,
    nowIso
  );
  episodes[0].daily_feed_key = readingDigest(
    JSON.stringify([podcastSource.feedUrl, podcastSource.domain, podcastSource.adapter])
  );

  const snapshot = {
    version: 1,
    automated: true,
    podcast_sources_checked: true,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: nowIso.slice(0, 10),
    source_count: 1,
    synced_sources: 1,
    failed_sources: [],
    item_count: 1,
    items: episodes,
  };

  let directoryCalls = 0;
  let withdrawn = false;
  let failOutage = false;

  t.mock.method(globalThis, "fetch", async (input) => {
    const url = String(input);
    assert.equal(
      url,
      "https://backend.example/v1/discover/catalog/source-directory?purpose=acquisition",
      "podcast servingAuthority must use lightweight purpose=acquisition endpoint"
    );
    directoryCalls += 1;
    if (failOutage) return new Response(null, { status: 503 });
    return Response.json({
      purpose: "acquisition",
      sources: [
        {
          slug: podcastSource.slug,
          name: podcastSource.name,
          domain: podcastSource.domain,
          feed_url: podcastSource.feedUrl,
          adapter: podcastSource.adapter,
          kind: podcastSource.kind,
          source_category: podcastSource.sourceCategory,
          is_active: !withdrawn,
          is_withdrawn: withdrawn,
        },
      ],
    });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_PUBLIC_READING: "true",
    BACKEND_ORIGIN: "https://backend.example",
    WORKER_SHARED_SECRET: "secret",
  };

  assert.equal(SERVING_ACTIVE_SOURCES_TTL_MS, 60_000);

  // 3 consecutive Discover Home requests within 60s -> only 1 Django fetch!
  for (let i = 0; i < 3; i += 1) {
    const check = await servingAuthority(env, snapshot, episodes, undefined, createDiscoverRequestProofCache());
    assert.ok(check);
    assert.equal(check(episodes[0]), true);
  }
  assert.equal(directoryCalls, 1, "60s isolate cache must serve repeated Discover Home loads with 1 Django query");

  // Explicit invalidation reflects live withdrawal immediately
  withdrawn = true;
  invalidateServingActiveReadingSourcesCache(env);
  const afterWithdraw = await servingAuthority(env, snapshot, episodes, undefined, createDiscoverRequestProofCache());
  assert.ok(afterWithdraw);
  assert.equal(afterWithdraw(episodes[0]), false);
  assert.equal(directoryCalls, 2);

  // Outage is fail-closed and never cached
  invalidateServingActiveReadingSourcesCache(env);
  failOutage = true;
  const duringOutage = await servingAuthority(env, snapshot, episodes, undefined, createDiscoverRequestProofCache());
  assert.equal(duringOutage, null);
  failOutage = false;
  withdrawn = false;
  const afterRecovery = await servingAuthority(env, snapshot, episodes, undefined, createDiscoverRequestProofCache());
  assert.ok(afterRecovery);
  assert.equal(afterRecovery(episodes[0]), true);
  assert.equal(directoryCalls, 4);
});

test("publisherHost fast-path, mergeDiscoverSourceDirectories memoization, and sourceStateDigestWithFeedKey preserve exact parity", () => {
  assert.equal(publisherHost("https://WWW.Example.ORG/feed.xml"), "example.org");
  assert.equal(publisherHost("http://sub.example.com./rss?a=1"), "sub.example.com");
  assert.equal(publisherHost("https://user@WWW.Hosted.Example:8443/rss"), "hosted.example");
  assert.equal(publisherHost("not a valid url"), "not a valid url");

  const entries = [
    {
      slug: "alpha-feed",
      name: "Alpha",
      domain: "alpha.example.org",
      feed_url: "https://alpha.example.org/rss.xml",
      adapter: "rss",
      source_category: "independent_blog",
      topics: ["tech"],
      is_active: true,
      is_withdrawn: false,
    },
    {
      slug: "substack-custom",
      name: "Writer",
      domain: "writer.substack.com",
      feed_url: "https://writer.substack.com/feed",
      adapter: "rss",
      source_category: "substack",
      topics: ["essays"],
      is_active: true,
      is_withdrawn: false,
    },
  ];
  const merged = mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES.slice(0, 5), entries);
  const alpha = merged.find((s) => s.domain === "alpha.example.org");
  assert.ok(alpha);
  assert.equal(
    sourceStateDigestWithFeedKey(alpha, "https://alpha.example.org/rss.xml"),
    sourceStateDigest(alpha),
  );
});

test("EditionIndex precomputed ranking signals & fatigue cache preserve exact score/interleave parity at 2,605-item scale", () => {
  resetDiscoverCacheForTests();
  const nowMs = Date.now();
  const domains = [
    "nytimes.com",
    "arstechnica.com",
    "nature.com",
    "quantamagazine.org",
    "blog.pragmaticengineer.com",
    "make-it.cnbc.com",
    "aeon.co",
    "lwn.net",
  ];
  const topicsList = ["ai", "science", "tech", "economics", "policy"];
  const items = [];
  for (let i = 0; i < 2605; i += 1) {
    const dom = domains[i % domains.length];
    const ts = new Date(nowMs - (i % 96) * 3600_000).toISOString();
    items.push({
      id: `item-${i}`,
      canonical_url: `https://${dom}/2026/12/01/story-${i}`,
      title: `Technical deep dive ${i}`,
      summary: `Summary excerpt for item ${i} with enough length to qualify as excerpt.`,
      author: `Writer ${i % 25}`,
      source_slug: dom,
      source_name: dom,
      source_domain: dom,
      source_kind: "publisher",
      quality_weight: 0.72 + ((i % 25) / 100),
      topics: [topicsList[i % topicsList.length], topicsList[(i + 2) % topicsList.length]],
      detected_language: "en",
      reading_time_minutes: 3 + (i % 16),
      published_at: i === 77 ? "invalid-date" : ts,
      discovered_at: ts,
      jev_assessed: true,
      jev_triage_action: i % 19 === 0 ? "downrank" : "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_timeliness_type: i % 5 === 0 ? "evergreen_deep" : "timely_discussion",
      jev_composite_score: 0.55 + ((i % 40) / 100),
      jev_assessed_at: ts,
      approval_proof_cutoff_at: ts,
      content_kind: "article",
    });
  }

  const profile = {
    user_id: "perf-user",
    saved_urls: items.slice(0, 20).map((it) => it.canonical_url),
    opened_urls: Object.fromEntries(
      items.slice(5, 45).map((it, idx) => [it.canonical_url, new Date(nowMs - idx * 3600_000).toISOString()]),
    ),
    dismissed_urls: [items[2604].canonical_url],
    topic_weights: { ai: 1.4, science: 0.9 },
    source_weights: { "blog.pragmaticengineer.com": 0.6, "nytimes.com": 0.3 },
    seen_impressions: Object.fromEntries(
      items.slice(0, 120).map((it, idx) => [
        it.canonical_url,
        { count: (idx % 3) + 1, last_seen_at: new Date(nowMs - idx * 1800_000).toISOString() },
      ]),
    ),
    recent_signals: [],
    updated_at: new Date(nowMs).toISOString(),
  };

  const policy = { ...DEFAULT_DISCOVER_OPERATING_POLICY, digest: "parity-digest" };
  const snapshot = {
    schema_version: 2,
    daily_run_date: new Date(nowMs).toISOString().slice(0, 10),
    generated_at: new Date(nowMs).toISOString(),
    run_completed_at: new Date(nowMs).toISOString(),
    automated: true,
    podcast_sources_checked: true,
    items,
  };
  const env = { DISCOVER_PUBLIC_READING: "false" };
  const editionIndex = getOrBuildEditionIndex(snapshot, env, policy);
  const preferredTopics = new Set(["ai", "science", "tech"]);
  const fatigueLookup = buildExposureFatigueLookup(profile, nowMs);
  const positiveSourceHosts = buildPositiveSourceHostSet(profile);

  for (const slug of ["top_picks", "for_you", "deep_reads", "five_min_reads", "rising"]) {
    const baseline = buildSectionItems(slug, items, {
      nowMs,
      preferredTopics,
      profile,
      preFiltered: true,
      applyExposureFatigue: true,
    });
    const indexed = buildSectionItems(slug, items, {
      nowMs,
      preferredTopics,
      profile,
      preFiltered: true,
      applyExposureFatigue: true,
      editionIndex,
      fatigueLookup,
      positiveSourceHosts,
    });
    assert.deepEqual(
      indexed.map((r) => [r.item.canonical_url, r.score, r.rawScore, r.downrankFactor, r.reasonType, r.reasonLabel]),
      baseline.map((r) => [r.item.canonical_url, r.score, r.rawScore, r.downrankFactor, r.reasonType, r.reasonLabel]),
      `Section ${slug} indexed ranking must match unindexed baseline identically`,
    );

    if (slug === "top_picks") {
      const baseInterleaved = interleaveDiscoverHomePools(baseline, {
        nowMs,
        preferredTopics,
        profile,
      });
      const fastInterleaved = interleaveDiscoverHomePools(indexed, {
        nowMs,
        preferredTopics,
        profile,
        resolveItemSignals: (item) => editionIndex.itemMeta.get(item) ?? precomputeRankingItemSignals(item),
      });
      assert.deepEqual(
        fastInterleaved.map((r) => r.item.canonical_url),
        baseInterleaved.map((r) => r.item.canonical_url),
        "interleaveDiscoverHomePools with precomputed EditionIndex signals must match baseline order 1:1",
      );
    }
  }
});

test("handleDiscoverFeed overlaps warm card-chrome & Jev ledger R2 reads with Django and defers SVG heals", async () => {
  resetDiscoverCacheForTests();
  const now = Date.now();
  const today = new Date(now).toISOString().slice(0, 10);
  const items = [];
  for (let i = 0; i < 24; i += 1) {
    const dom = `pub${i}.example`;
    const url = `https://${dom}/2026/12/01/article-${i}`;
    const summary = `Summary excerpt for overlap test article ${i} containing substantive detail.`;
    const canonicalEvidence = JSON.stringify({
      content_kind: "article",
      domain: dom,
      evidence_level: "excerpt",
      excerpt: summary,
      source: dom,
      title: `Overlap Title ${i}`,
    });
    items.push({
      id: `ov-${i}`,
      canonical_url: url,
      title: `Overlap Title ${i}`,
      summary,
      author: `Author ${i}`,
      source_slug: dom,
      source_name: dom,
      source_domain: dom,
      daily_feed_key: `feed:${dom}`,
      source_kind: "publisher",
      quality_weight: 0.9,
      topics: ["ai", "tech"],
      detected_language: "en",
      reading_time_minutes: 6,
      published_at: new Date(now - i * 3600_000).toISOString(),
      discovered_at: new Date(now - i * 3600_000).toISOString(),
      jev_assessed: true,
      jev_triage_action: "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_score: 0.85,
      jev_quality_score: 0.85,
      jev_assessed_at: new Date(now).toISOString(),
      jev_evidence_level: "excerpt",
      jev_evidence_hash: await sha256Hex(canonicalEvidence),
      approval_proof_cutoff_at: new Date(now).toISOString(),
      content_kind: "article",
    });
  }

  const policy = { ...DEFAULT_DISCOVER_OPERATING_POLICY, digest: "ov-policy" };
  const recs = buildDiscoverRecommendations(items, today, new Set(items.map((i) => i.source_domain)), undefined, policy);
  const snapshot = {
    schema_version: 2,
    daily_run_date: today,
    generated_at: new Date(now).toISOString(),
    run_completed_at: new Date(now).toISOString(),
    automated: true,
    podcast_sources_checked: true,
    items,
    recommendations: recs,
  };

  const month = new Date(now).toISOString().slice(0, 7);
  const jevKey = `discover/jev-budget/v1/${month}.json`;
  const brands = {};
  const authors = {};
  for (let i = 0; i < 24; i += 1) {
    const dom = `pub${i}.example`;
    authors[`${dom}::author-${i}`] = {
      author_id: `00000000-0000-5000-8000-${String(i).padStart(12, "0")}`,
      avatar_r2_key: null,
      avatar_source_url: null,
      needs_revalidation: false,
    };
    brands[dom] = {
      schema_version: 1,
      domain: dom,
      site_name: dom,
      brand_color_hex: null,
      brand_color_source: "none",
      brand_colors: [],
      logo_light_r2_key: null,
      logo_dark_r2_key: null,
      logo_light_svg_r2_key: null,
      logo_dark_svg_r2_key: null,
      symbol_svg_r2_key: null,
      icon_r2_key: null,
      logo_source: "none",
      status: "resolved",
      firecrawl_used: false,
      firecrawl_attempted_at: null,
      svg_style_verified: true,
      updated_at: new Date(now).toISOString(),
    };
  }
  const chromePayload = { schema_version: 1, generated_at: new Date(now).toISOString(), authors, brands };

  const bucket = createConditionalR2Bucket();
  await bucket.put(PUBLISHED_READING_KEY, JSON.stringify(snapshot));
  await bucket.put("discover/operating-policy/current.json", JSON.stringify(policy));
  await bucket.put(DISCOVER_CARD_CHROME_KEY, JSON.stringify(chromePayload));
  await bucket.put(
    jevKey,
    JSON.stringify({
      month,
      monthly_budget_usd: 20,
      estimated_cost_usd: 0.5,
      calls: 5,
      updated_at: new Date(now).toISOString(),
      write_ids: [],
    }),
  );

  const env = {
    CONTENT_BUCKET: bucket,
    DISCOVER_PUBLIC_READING: "true",
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_JEV_PERSONALIZED_RERANK: "true",
    WORKER_SHARED_SECRET: "secret",
    AI: {
      async run() {
        return { response: JSON.stringify({ answers: Array.from({ length: 12 }, () => ({ rel: 0.9 })) }) };
      },
    },
  };
  const ctx = { waitUntil() {}, passThroughOnException() {} };

  // Request 1 warms card-chrome.json in isolate memory.
  const firstRes = await handleDiscoverFeed(
    new Request("https://getreaderpod.app/v1/discover/feed?topics=ai%2Ctech&user_id=user-ov", {
      headers: { Authorization: "Bearer tok" },
    }),
    env,
    ctx,
    async () =>
      Response.json(
        { personalization_state: "personalized", sections: [] },
        { status: 200, headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } },
      ),
  );
  assert.equal(firstRes.status, 200);

  // Request 2 (warm isolate): instrument R2 get timestamps vs Django projection resolve time.
  const events = [];
  const origGet = bucket.get.bind(bucket);
  bucket.get = async (key, options) => {
    events.push({ event: "r2_start", key, t: performance.now() });
    if (key === jevKey) {
      await new Promise((r) => setTimeout(r, 80));
    }
    const res = await origGet(key, options);
    events.push({ event: "r2_end", key, t: performance.now() });
    return res;
  };
  const slowProjection = async () => {
    events.push({ event: "django_start", t: performance.now() });
    await new Promise((r) => setTimeout(r, 110));
    events.push({ event: "django_end", t: performance.now() });
    return Response.json(
      { personalization_state: "personalized", sections: [] },
      { status: 200, headers: { "X-ReaderPod-Discover-Policy": "completed-v3", "X-ReaderPod-Discover-Completed-V3": "-" } },
    );
  };

  const secondRes = await handleDiscoverFeed(
    new Request("https://getreaderpod.app/v1/discover/feed?topics=ai%2Ctech&user_id=user-ov2", {
      headers: { Authorization: "Bearer tok" },
    }),
    env,
    ctx,
    slowProjection,
  );
  assert.equal(secondRes.status, 200);
  const secondBody = await secondRes.json();
  assert.ok(secondBody.sections.length > 0, "expected non-empty Discover sections in overlap test");

  const djangoStart = events.find((e) => e.event === "django_start");
  const djangoEnd = events.find((e) => e.event === "django_end");
  const chromeStart = events.find((e) => e.event === "r2_start" && e.key === DISCOVER_CARD_CHROME_KEY);
  const jevStarts = events.filter((e) => e.event === "r2_start" && e.key === jevKey);
  assert.ok(djangoStart && djangoEnd && chromeStart, "expected django and warm card-chrome events");
  assert.ok(
    chromeStart.t < djangoEnd.t,
    `warm card-chrome.json check must overlap before Django ends (chrome=${chromeStart.t}, djangoEnd=${djangoEnd.t})`,
  );
  assert.equal(jevStarts.length, 1, "Jev budget ledger must only be checked once per request");
  assert.ok(
    jevStarts[0].t <= djangoStart.t + 25,
    `Jev budget ledger must start in parallel with Django instead of serially after (jev=${jevStarts[0].t}, djangoStart=${djangoStart.t})`,
  );

  // Verify deferredTasks keeps unverified SVG heals off the synchronous lookupPublisherBrandBatch path.
  const svgBucket = createConditionalR2Bucket();
  await svgBucket.put(
    "publishers/by-domain/svgheal.example.json",
    JSON.stringify({
      schema_version: 1,
      domain: "svgheal.example",
      site_name: "SVG Heal",
      brand_color_hex: null,
      brand_color_source: "none",
      brand_colors: [],
      logo_light_r2_key: null,
      logo_dark_r2_key: null,
      logo_light_svg_r2_key: "publishers/assets/svgheal-light.svg",
      logo_dark_svg_r2_key: null,
      symbol_svg_r2_key: null,
      icon_r2_key: null,
      logo_source: "brandfetch",
      status: "resolved",
      firecrawl_used: false,
      firecrawl_attempted_at: null,
      svg_style_verified: false,
      updated_at: new Date(now).toISOString(),
    }),
  );
  await svgBucket.put("publishers/assets/svgheal-light.svg", "<svg><path fill=\"#000\"/></svg>");
  const deferredTasks = [];
  const brandRes = await lookupPublisherBrandBatch({ CONTENT_BUCKET: svgBucket }, ["svgheal.example"], undefined, {
    deferredTasks,
  });
  assert.equal(brandRes.get("svgheal.example")?.domain, "svgheal.example");
  assert.equal(
    svgBucket.stats.getCalls,
    1,
    "synchronous lookupPublisherBrandBatch with deferredTasks must only read the brand JSON and defer SVG inspection",
  );
  assert.equal(deferredTasks.length, 1, "expected SVG self-heal queued into deferredTasks");
  await Promise.all(deferredTasks.map((fn) => fn()));
  assert.ok(svgBucket.stats.getCalls >= 2, "running deferredTasks must execute SVG verification");

  // Unverified unstyled SVG brand hydrated via hydrateDiscoverCardsWithPublisherBrandRegistry + deferredTasks
  // must NOT poison card-chrome.json before healing completes, and must write only the healed verified record afterward.
  resetDiscoverCacheForTests();
  const healChromeBucket = createConditionalR2Bucket();
  await healChromeBucket.put(
    DISCOVER_CARD_CHROME_KEY,
    JSON.stringify({ schema_version: 1, generated_at: new Date(now).toISOString(), authors: {}, brands: {} }),
  );
  await healChromeBucket.put(
    "publishers/by-domain/broken-svg.example.json",
    JSON.stringify({
      schema_version: 1,
      domain: "broken-svg.example",
      site_name: "Broken SVG Pub",
      brand_color_hex: "#123456",
      brand_color_source: "brandfetch",
      brand_colors: [],
      logo_light_r2_key: "publishers/assets/broken-light.png",
      logo_dark_r2_key: null,
      logo_light_svg_r2_key: "publishers/assets/broken-light.svg",
      logo_dark_svg_r2_key: null,
      symbol_svg_r2_key: null,
      icon_r2_key: null,
      logo_source: "brandfetch",
      status: "resolved",
      firecrawl_used: false,
      firecrawl_attempted_at: null,
      svg_style_verified: false,
      updated_at: new Date(now).toISOString(),
    }),
  );
  await healChromeBucket.put(
    "publishers/assets/broken-light.svg",
    "<svg viewBox=\"0 0 100 20\"><path class=\"cls-1\" d=\"M0 0h10\"/><circle class=\"cls-2\" cx=\"5\" cy=\"5\" r=\"2\"/></svg>",
  );
  const waitUntilPromises = [];
  const healCtx = {
    waitUntil(p) {
      waitUntilPromises.push(Promise.resolve(p));
    },
    passThroughOnException() {},
  };
  const cardDeferred = [];
  const cardsToHydrate = [
    {
      canonical_url: "https://broken-svg.example/post-1",
      source_domain: "broken-svg.example",
      source_name: "Broken SVG Pub",
      author_name: "Ada",
      primary_author_id: null,
      author_avatar_url: null,
      authors: [{ name: "Ada" }],
    },
  ];
  await hydrateDiscoverCardsWithPublisherBrandRegistry(
    cardsToHydrate,
    { CONTENT_BUCKET: healChromeBucket },
    "https://getreaderpod.app/v1/discover/feed",
    healCtx,
    { deferredTasks: cardDeferred, requestCache: createDiscoverRequestProofCache() },
  );
  assert.equal(cardDeferred.length, 1, "expected only SVG heal in cardDeferred (never racing stale brand chrome write)");
  await Promise.all(cardDeferred.map((fn) => fn()));
  while (waitUntilPromises.length > 0) {
    await Promise.all(waitUntilPromises.splice(0, waitUntilPromises.length));
  }
  const updatedChrome = JSON.parse(healChromeBucket.store.get(DISCOVER_CARD_CHROME_KEY).bytes);
  const chromeEntry = updatedChrome.brands["broken-svg.example"];
  assert.ok(chromeEntry, "healed verified brand must be written to card-chrome.json after deferred heal");
  assert.equal(chromeEntry.svg_style_verified, true);
  assert.equal(chromeEntry.logo_light_svg_r2_key, null, "unstyled SVG must be stripped in card-chrome.json");
  assert.equal(chromeEntry.logo_light_r2_key, null);

  // Conditional ETag 304 reuse & fresh snapshot reload when card-chrome.json changes in R2.
  const loaded1 = await loadDiscoverCardChrome(healChromeBucket, createDiscoverRequestProofCache());
  assert.ok(loaded1?.brands["broken-svg.example"]);
  const beforeCalls = healChromeBucket.stats.fullBodyReads;
  const loaded2 = await loadDiscoverCardChrome(healChromeBucket, createDiscoverRequestProofCache());
  assert.equal(loaded2, loaded1);
  assert.equal(healChromeBucket.stats.fullBodyReads, beforeCalls, "unchanged ETag must take conditional 304 path");
  await healChromeBucket.put(
    DISCOVER_CARD_CHROME_KEY,
    JSON.stringify({
      ...updatedChrome,
      brands: { ...updatedChrome.brands, "newpub.example": { ...chromeEntry, domain: "newpub.example", site_name: "New Pub" } },
    }),
  );
  const loaded3 = await loadDiscoverCardChrome(healChromeBucket, createDiscoverRequestProofCache());
  assert.equal(loaded3?.brands["newpub.example"]?.site_name, "New Pub", "ETag change must reload updated card-chrome.json");
});
