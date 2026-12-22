import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { RADAR_CACHE_R2_KEY, RSSHUB_CONTAINER_CACHE_SOURCE } from "../author-rsshub.ts";
import {
  DJANGO_INTERACTIVE_POOL,
  DJANGO_PRIMARY_CONTAINER_INSTANCE,
  resetWorkflowDjangoContainerPoolCursorForTests,
  selectWorkflowDjangoContainerPool,
} from "../django-container.ts";
import {
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  handleFeedResolvePost,
  preferDirectOfficialCandidates,
} from "../feed-directory.ts";
import {
  FEED_CACHE_STATUS_HEADER,
  buildRssHubFeedCacheKey,
  handleFeedFetch,
  serializeCanonicalFeedToRssXml,
} from "../feed-fetch.ts";
import { parseCanonicalFeed } from "../feed-parser.ts";
import {
  COLD_SUBSCRIBE_RSSHUB_TIMEOUT_MS,
  handleFeedSubscriptionPostWithRssHubAssist,
} from "../index.ts";
import {
  RSSHUB_INTERNAL_STOP_PATH,
  RSSHUB_KEEP_WARM_HEADER,
  RssHubContainer,
} from "../rsshub-container.ts";
import {
  DJANGO_CONTAINER_STEP_TIMEOUT,
  MAX_DUE_FEED_CONTINUATION_DEPTH,
  RSSHUB_BATCH_CONCURRENCY,
  RSS_POLL_QUEUE_NAME,
  RssIngestionWorkflow,
  buildRssHubRawCacheKey,
  handleIngestionQueue,
  partitionDueFeeds,
  resolveDueFeedRouteKind,
} from "../../workflows/rss-ingestion.ts";

function createMemoryR2(entries = []) {
  const store = new Map();
  for (const [k, v] of entries) {
    store.set(k, {
      value: typeof v === "string" || v instanceof Uint8Array ? v : JSON.stringify(v),
      options: {},
    });
  }
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const bytes =
        entry.value instanceof Uint8Array
          ? entry.value
          : new TextEncoder().encode(String(entry.value));
      return {
        key,
        size: bytes.byteLength,
        httpMetadata: entry.options?.httpMetadata,
        customMetadata: entry.options?.customMetadata,
        async text() {
          return typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes);
        },
        async json() {
          return JSON.parse(
            typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes)
          );
        },
      };
    },
    async put(key, value, options) {
      store.set(key, { value, options });
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function makeRssXml(title, siteUrl, itemPath = "/post/1") {
  return `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>${title}</title>
    <link>${siteUrl}</link>
    <description>${title} description</description>
    <item>
      <title>${title} Article 1</title>
      <link>${siteUrl.replace(/\/$/, "")}${itemPath}</link>
      <guid>${siteUrl.replace(/\/$/, "")}${itemPath}</guid>
      <author>Editorial Desk</author>
      <pubDate>Tue, 22 Dec 2026 08:00:00 GMT</pubDate>
      <description><![CDATA[<p>Full article summary for ${title} with enough content to verify canonical parsing cleanly.</p>]]></description>
    </item>
  </channel>
</rss>`;
}

function createTrackedRssHubHarness(handler) {
  const pending = [];
  const doCtx = {
    id: { toString: () => "rsshub-primary" },
    waitUntil(p) {
      pending.push(Promise.resolve(p));
    },
    async flush() {
      await Promise.all(pending);
    },
  };
  const container = new RssHubContainer(doCtx, {});
  const bindingCalls = [];
  const containerFetchCalls = [];
  let stopCount = 0;
  let activeInFlight = 0;
  let peakConcurrency = 0;

  container.containerFetch = async (request, port) => {
    activeInFlight += 1;
    peakConcurrency = Math.max(peakConcurrency, activeInFlight);
    const url = new URL(request.url);
    containerFetchCalls.push({
      method: request.method,
      pathname: url.pathname,
      port,
      keepWarmHeaderStripped: !request.headers.has(RSSHUB_KEEP_WARM_HEADER),
    });
    try {
      return await handler(request, port);
    } finally {
      activeInFlight -= 1;
    }
  };

  container.stop = async () => {
    stopCount += 1;
  };

  const binding = {
    idFromName(name) {
      return { toString: () => name };
    },
    get() {
      return {
        fetch(input, init) {
          const req = input instanceof Request ? input : new Request(input, init);
          const url = new URL(req.url);
          bindingCalls.push({
            method: req.method,
            pathname: url.pathname,
            keepWarmHeader: req.headers.get(RSSHUB_KEEP_WARM_HEADER),
          });
          return container.fetch(req);
        },
      };
    },
  };

  return {
    binding,
    bindingCalls,
    containerFetchCalls,
    doCtx,
    getStopCount: () => stopCount,
    getPeakConcurrency: () => peakConcurrency,
  };
}

describe("Spec 011 Phase 1A — T008 RssIngestionWorkflow Single-Window Batched RssHubContainer & Capacity Fallback", () => {
  it("partitions due feeds (honoring route_kind and pre-1A fallback), batches rsshub:// in ONE warm window with bounded concurrency, writes dual R2 caches, and stops container in finally", async () => {
    assert.ok(RSSHUB_BATCH_CONCURRENCY >= 4 && RSSHUB_BATCH_CONCURRENCY <= 6);

    const bucket = createMemoryR2();
    const harness = createTrackedRssHubHarness(async (request) => {
      const url = new URL(request.url);
      // Small async delay so bounded concurrency actually overlaps in flight.
      await new Promise((resolve) => setTimeout(resolve, 15));
      return new Response(makeRssXml(`Feed ${url.pathname}`, "https://sspai.com", url.pathname), {
        status: 200,
        headers: {
          "Content-Type": "application/rss+xml; charset=utf-8",
          ETag: `"etag-${url.pathname}"`,
          "Last-Modified": "Tue, 22 Dec 2026 08:00:00 GMT",
        },
      });
    });

    const rsshubFeeds = Array.from({ length: 8 }, (_, idx) => ({
      id: `rsshub-feed-${idx}`,
      canonical_feed_url: `rsshub://sspai/tag/${idx}`,
      // First 4 carry Phase 1A route_kind; last 4 omit it (pre-1A Django fallback)
      ...(idx < 4 ? { route_kind: "rsshub", effective_tier: "pro" } : {}),
    }));
    const directFeeds = [
      { id: "direct-1", canonical_feed_url: "https://example.org/rss.xml", route_kind: "direct", effective_tier: "pro" },
      { id: "direct-2", canonical_feed_url: "https://blog.example.net/atom.xml" }, // pre-1A omitted route_kind
    ];
    const allDueFeeds = [directFeeds[0], ...rsshubFeeds.slice(0, 4), directFeeds[1], ...rsshubFeeds.slice(4)];

    const partitioned = partitionDueFeeds(allDueFeeds);
    assert.equal(partitioned.directFeeds.length, 2);
    assert.equal(partitioned.rsshubFeeds.length, 8);
    assert.equal(resolveDueFeedRouteKind({ canonical_feed_url: "rsshub://sspai/index" }), "rsshub");
    assert.equal(resolveDueFeedRouteKind({ canonical_feed_url: "https://sspai.com/feed" }), "direct");

    const djangoPolls = [];
    const importBatches = [];
    const stepLog = [];
    const env = {
      CONTENT_BUCKET: bucket,
      RSSHUB_CONTAINER: harness.binding,
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        async __fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v1/internal/feeds/due") {
            return Response.json({ feeds: allDueFeeds, has_more: false, next_cursor: null });
          }
          if (url.pathname.endsWith("/poll")) {
            const body = await request.json();
            djangoPolls.push(body);
            return Response.json({
              feed_id: body.feed_id,
              status: "ok",
              entries_created: 1,
              entries_skipped: 0,
              new_import_jobs: [
                {
                  job_id: `job-${body.feed_id}`,
                  url: `https://sspai.com/articles/${body.feed_id}`,
                  user_id: "user-1",
                  source_type: "web",
                },
              ],
            });
          }
          return Response.json({ code: "unexpected" }, { status: 404 });
        },
      },
      IMPORT_QUEUE: {
        async sendBatch(messages) {
          assert.ok(messages.length <= 100, "IMPORT_QUEUE batch must stay <= 100");
          importBatches.push(messages);
        },
      },
      RSS_QUEUE: {
        async send() {
          assert.fail("No continuation should be enqueued when has_more is false");
        },
      },
      INGESTION_DLQ: {
        async send() {
          assert.fail("Unexpected dead-letter delivery");
        },
      },
    };

    const step = {
      async do(name, options, callback) {
        stepLog.push({ name, timeout: options?.timeout });
        return callback();
      },
    };

    const summary = await new RssIngestionWorkflow({}, env).run(
      {
        instanceId: "spec011-batch-1",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-22T12:00:00.000Z",
          idempotencyKey: "spec011-batch-1",
        },
      },
      step
    );
    await harness.doCtx.flush();

    assert.deepEqual(summary, {
      idempotencyKey: "spec011-batch-1",
      feedsProcessed: 10,
      feedsSucceeded: 10,
      feedsDeadLettered: 0,
      entriesEnqueued: 10,
    });

    // Dedicated batch step ran ONCE with 2-minute timeout before any poll-feed-* step.
    const batchStepIdx = stepLog.findIndex((s) => s.name === "batch-fetch-rsshub-feeds");
    const firstPollIdx = stepLog.findIndex((s) => s.name.startsWith("poll-feed-"));
    assert.ok(batchStepIdx > 0 && batchStepIdx < firstPollIdx);
    assert.equal(stepLog[batchStepIdx].timeout, DJANGO_CONTAINER_STEP_TIMEOUT);

    // Bounded concurrency strictly within 2..RSSHUB_BATCH_CONCURRENCY (4..6).
    assert.ok(
      harness.getPeakConcurrency() >= 2 && harness.getPeakConcurrency() <= RSSHUB_BATCH_CONCURRENCY,
      `Expected peak concurrency in [2, ${RSSHUB_BATCH_CONCURRENCY}], got ${harness.getPeakConcurrency()}`
    );

    // Every route request carried X-RssHub-Keep-Warm: 1, stripped before forwarding to RSSHub,
    // followed by exactly ONE POST /__internal/stop after all 8 fetches settled!
    const routeBindingCalls = harness.bindingCalls.filter((c) => c.pathname !== RSSHUB_INTERNAL_STOP_PATH);
    const stopBindingCalls = harness.bindingCalls.filter((c) => c.pathname === RSSHUB_INTERNAL_STOP_PATH);
    assert.equal(routeBindingCalls.length, 8);
    assert.ok(routeBindingCalls.every((c) => c.keepWarmHeader === "1"));
    assert.ok(harness.containerFetchCalls.every((c) => c.keepWarmHeaderStripped === true));
    assert.equal(stopBindingCalls.length, 1);
    assert.equal(harness.bindingCalls.at(-1)?.pathname, RSSHUB_INTERNAL_STOP_PATH);
    assert.equal(harness.getStopCount(), 1, "stopRssHubContainer() must stop VM exactly once in finally");

    // Dual R2 staging: BOTH feeds/rsshub-raw/v1/<sha256>.xml AND feeds/rsshub-cache/v1/<sha256>.json
    for (const feed of rsshubFeeds) {
      const rawKey = await buildRssHubRawCacheKey(feed.canonical_feed_url);
      const cacheKey = await buildRssHubFeedCacheKey(feed.canonical_feed_url);
      assert.ok(bucket.store.has(rawKey), `Missing raw XML bridge key for ${feed.canonical_feed_url}`);
      assert.ok(bucket.store.has(cacheKey), `Missing shared SWR cache key for ${feed.canonical_feed_url}`);
      const cached = await (await bucket.get(cacheKey)).json();
      assert.equal(cached.resolved_feed_url, feed.canonical_feed_url);
      assert.equal(cached.document.entries.length, 1);
    }

    // Subsequent Add Source preview (POST /v1/feeds/fetch) hits the refreshed R2 SWR cache with 0 container calls!
    const callsBeforePreview = harness.containerFetchCalls.length;
    const previewResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://sspai/tag/0" }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding }
    );
    assert.equal(previewResp.status, 200);
    assert.equal(previewResp.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    assert.equal(harness.containerFetchCalls.length, callsBeforePreview);

    // Zero background AI jobs emitted; only kind === "import_job".
    const allQueuedMessages = importBatches.flat();
    assert.equal(allQueuedMessages.length, 10);
    assert.ok(allQueuedMessages.every((m) => m.body.kind === "import_job"));

    // Django received feeds in original Pro-first priority order with staged ETags attached.
    assert.deepEqual(
      djangoPolls.map((p) => p.feed_id),
      allDueFeeds.map((f) => f.id)
    );
    const rsshub0Poll = djangoPolls.find((p) => p.feed_id === "rsshub-feed-0");
    assert.equal(rsshub0Poll.etag, '"/sspai/tag/0"'.replace('"/', '"etag-/'));
  });

  it("direct-only due batches execute with ZERO RssHubContainer calls (not even /__internal/stop)", async () => {
    const harness = createTrackedRssHubHarness(async () => {
      throw new Error("RssHubContainer must never be called for direct-only due batches");
    });
    const env = {
      CONTENT_BUCKET: createMemoryR2(),
      RSSHUB_CONTAINER: harness.binding,
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        async __fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v1/internal/feeds/due") {
            return Response.json({
              feeds: [
                { id: "d1", canonical_feed_url: "https://example.org/feed.xml", route_kind: "direct" },
                { id: "d2", canonical_feed_url: "https://example.net/atom.xml", route_kind: "direct" },
              ],
            });
          }
          const body = await request.json();
          return Response.json({
            feed_id: body.feed_id,
            status: "not_modified",
            entries_created: 0,
            entries_skipped: 0,
          });
        },
      },
      IMPORT_QUEUE: { sendBatch: async () => undefined },
      RSS_QUEUE: { send: async () => undefined },
      INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ") },
    };
    const stepNames = [];
    const summary = await new RssIngestionWorkflow({}, env).run(
      {
        instanceId: "direct-only-1",
        payload: { kind: "poll_due_feeds", triggeredAt: "2026-12-22T12:00:00Z", idempotencyKey: "direct-only-1" },
      },
      {
        async do(name, _opts, fn) {
          stepNames.push(name);
          return fn();
        },
      }
    );

    assert.equal(summary.feedsSucceeded, 2);
    assert.equal(stepNames.includes("batch-fetch-rsshub-feeds"), false);
    assert.equal(harness.bindingCalls.length, 0);
    assert.equal(harness.getStopCount(), 0);
  });

  it("unconditionally calls stopRssHubContainer(env) in finally on BOTH partial failure and total failure without aborting healthy siblings", async () => {
    // 1. Partial failure: 2 healthy + 1 HTTP 500 + 1 blocked invalid namespace
    const partialBucket = createMemoryR2();
    const partialHarness = createTrackedRssHubHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/sspai/broken") {
        return new Response("Upstream 500", { status: 500 });
      }
      return new Response(makeRssXml(`Healthy ${url.pathname}`, "https://sspai.com", url.pathname), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml" },
      });
    });

    const partialPolledIds = [];
    const partialDlq = [];
    const partialEnv = {
      CONTENT_BUCKET: partialBucket,
      RSSHUB_CONTAINER: partialHarness.binding,
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        async __fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v1/internal/feeds/due") {
            return Response.json({
              feeds: [
                { id: "ok-1", canonical_feed_url: "rsshub://sspai/ok1", route_kind: "rsshub" },
                { id: "bad-500", canonical_feed_url: "rsshub://sspai/broken", route_kind: "rsshub" },
                { id: "bad-ns", canonical_feed_url: "rsshub://api/forbidden", route_kind: "rsshub" },
                { id: "ok-2", canonical_feed_url: "rsshub://sspai/ok2", route_kind: "rsshub" },
              ],
            });
          }
          const body = await request.json();
          partialPolledIds.push(body.feed_id);
          return Response.json({ feed_id: body.feed_id, status: "ok", entries_created: 1, entries_skipped: 0 });
        },
      },
      IMPORT_QUEUE: { sendBatch: async () => undefined },
      RSS_QUEUE: { send: async () => undefined },
      INGESTION_DLQ: { send: async (entry) => partialDlq.push(entry) },
    };

    const partialSummary = await new RssIngestionWorkflow({}, partialEnv).run(
      {
        instanceId: "partial-fail-1",
        payload: { kind: "poll_due_feeds", triggeredAt: "2026-12-22T12:00:00Z", idempotencyKey: "partial-fail-1" },
      },
      { do: async (_n, _o, fn) => fn() }
    );

    assert.equal(partialSummary.feedsProcessed, 4);
    assert.equal(partialSummary.feedsSucceeded, 2);
    assert.equal(partialSummary.feedsDeadLettered, 2);
    assert.deepEqual(partialPolledIds, ["ok-1", "ok-2"], "Failed RSSHub routes must not trigger Django poll on stale R2 XML");
    assert.equal(partialDlq.length, 2);
    assert.equal(partialHarness.getStopCount(), 1, "stopRssHubContainer() must run in finally on partial failure");
    assert.ok(partialBucket.store.has(await buildRssHubRawCacheKey("rsshub://sspai/ok1")));
    assert.ok(partialBucket.store.has(await buildRssHubFeedCacheKey("rsshub://sspai/ok2")));

    // 2. Total failure: every RSSHub route throws / returns 503
    const totalHarness = createTrackedRssHubHarness(async () => {
      throw new Error("Simulated container crash");
    });
    const totalDlq = [];
    const totalEnv = {
      CONTENT_BUCKET: createMemoryR2(),
      RSSHUB_CONTAINER: totalHarness.binding,
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        async __fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v1/internal/feeds/due") {
            return Response.json({
              feeds: [
                { id: "fail-1", canonical_feed_url: "rsshub://sspai/f1", route_kind: "rsshub" },
                { id: "fail-2", canonical_feed_url: "rsshub://sspai/f2", route_kind: "rsshub" },
              ],
            });
          }
          throw new Error("Django poll must not run when all RSSHub routes failed");
        },
      },
      IMPORT_QUEUE: { sendBatch: async () => undefined },
      RSS_QUEUE: { send: async () => undefined },
      INGESTION_DLQ: { send: async (entry) => totalDlq.push(entry) },
    };

    const totalSummary = await new RssIngestionWorkflow({}, totalEnv).run(
      {
        instanceId: "total-fail-1",
        payload: { kind: "poll_due_feeds", triggeredAt: "2026-12-22T12:00:00Z", idempotencyKey: "total-fail-1" },
      },
      { do: async (_n, _o, fn) => fn() }
    );

    assert.equal(totalSummary.feedsSucceeded, 0);
    assert.equal(totalSummary.feedsDeadLettered, 2);
    assert.equal(totalDlq.length, 2);
    assert.equal(totalHarness.getStopCount(), 1, "stopRssHubContainer() must run in finally even on total failure");
  });

  it("routes Django backend calls via fetchDjangoWithCapacityFallback + pooled container selector with automatic capacity fallback and staging pinning", async () => {
    resetWorkflowDjangoContainerPoolCursorForTests();

    // Staging pins strictly to "primary" with no fallback (max_instances: 1).
    assert.deepEqual(selectWorkflowDjangoContainerPool({ READERPOD_ENVIRONMENT: "staging" }), {
      primaryInstance: DJANGO_PRIMARY_CONTAINER_INSTANCE,
      fallbackInstance: null,
    });

    // Production cycles across DJANGO_INTERACTIVE_POOL with capacity fallback.
    const selections = [
      selectWorkflowDjangoContainerPool({}),
      selectWorkflowDjangoContainerPool({}),
      selectWorkflowDjangoContainerPool({}),
    ];
    assert.deepEqual(
      selections.map((s) => s.primaryInstance),
      [...DJANGO_INTERACTIVE_POOL]
    );
    assert.ok(selections.every((s) => s.fallbackInstance && s.fallbackInstance !== s.primaryInstance));

    resetWorkflowDjangoContainerPoolCursorForTests();
    const containerAttempts = [];
    const env = {
      CONTENT_BUCKET: createMemoryR2(),
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        __getContainer(instanceName) {
          return {
            async fetch(request) {
              const url = new URL(request.url);
              containerAttempts.push({ instanceName, pathname: url.pathname });
              // Simulate capacity exhaustion on first attempt to "primary" -> must fall back to "replica-1"
              if (url.pathname === "/v1/internal/feeds/due" && instanceName === "primary") {
                return new Response("maximum number of running container instances reached", {
                  status: 503,
                });
              }
              if (url.pathname === "/v1/internal/feeds/due") {
                return Response.json({
                  feeds: [{ id: "f-cap", canonical_feed_url: "https://example.org/rss.xml", route_kind: "direct" }],
                });
              }
              return Response.json({
                feed_id: "f-cap",
                status: "not_modified",
                entries_created: 0,
                entries_skipped: 0,
              });
            },
          };
        },
      },
      IMPORT_QUEUE: { sendBatch: async () => undefined },
      RSS_QUEUE: { send: async () => undefined },
      INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ") },
    };

    const summary = await new RssIngestionWorkflow({}, env).run(
      {
        instanceId: "capacity-fallback-1",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-22T12:00:00Z",
          idempotencyKey: "capacity-fallback-1",
        },
      },
      { do: async (_n, _o, fn) => fn() }
    );

    assert.equal(summary.feedsSucceeded, 1);
    assert.deepEqual(containerAttempts.slice(0, 2), [
      { instanceName: "primary", pathname: "/v1/internal/feeds/due" },
      { instanceName: "replica-1", pathname: "/v1/internal/feeds/due" },
    ]);
  });

  it("enqueues bounded has_more/next_cursor continuations onto RSS_QUEUE, forwards cursor through handleIngestionQueue, and halts at MAX_DUE_FEED_CONTINUATION_DEPTH or repeated cursor", async () => {
    const queuedContinuations = [];
    const requestedPaths = [];
    const makeEnv = (dueResponse) => ({
      CONTENT_BUCKET: createMemoryR2(),
      WORKER_SHARED_SECRET: "spec011-secret",
      DJANGO_BACKEND: {
        async __fetch(request) {
          const url = new URL(request.url);
          requestedPaths.push(`${url.pathname}${url.search}`);
          if (url.pathname === "/v1/internal/feeds/due") {
            return Response.json(dueResponse);
          }
          const body = await request.json();
          return Response.json({
            feed_id: body.feed_id,
            status: "not_modified",
            entries_created: 0,
            entries_skipped: 0,
          });
        },
      },
      IMPORT_QUEUE: { sendBatch: async () => undefined },
      RSS_QUEUE: {
        async send(msg) {
          queuedContinuations.push(msg);
        },
      },
      INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ") },
    });

    // 1. Page 1 returns has_more: true + next_cursor -> enqueues continuationDepth: 1
    const summary1 = await new RssIngestionWorkflow(
      {},
      makeEnv({
        feeds: [{ id: "f1", canonical_feed_url: "https://example.org/1.xml", route_kind: "direct" }],
        has_more: true,
        next_cursor: "cursor-page-2",
      })
    ).run(
      {
        instanceId: "cont-1",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-22T12:00:00Z",
          idempotencyKey: "cron-rss-due-2026-12-22T12:00",
        },
      },
      { do: async (_n, _o, fn) => fn() }
    );

    assert.equal(summary1.continuationEnqueued, true);
    assert.equal(queuedContinuations.length, 1);
    assert.equal(queuedContinuations[0].kind, "poll_due_feeds");
    assert.equal(queuedContinuations[0].cursor, "cursor-page-2");
    assert.equal(queuedContinuations[0].continuationDepth, 1);

    // 2. handleIngestionQueue forwards cursor & continuationDepth into RSS_INGESTION_WORKFLOW.create
    const createdWorkflows = [];
    let acked = 0;
    await handleIngestionQueue(
      {
        queue: RSS_POLL_QUEUE_NAME,
        messages: [
          {
            id: "msg-cont-1",
            attempts: 1,
            body: queuedContinuations[0],
            ack() {
              acked += 1;
            },
            retry() {
              assert.fail("unexpected retry");
            },
          },
        ],
      },
      {
        RSS_INGESTION_WORKFLOW: {
          async create(spec) {
            createdWorkflows.push(spec);
          },
        },
        INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ") },
      },
      {}
    );
    assert.equal(acked, 1);
    assert.equal(createdWorkflows.length, 1);
    assert.equal(createdWorkflows[0].params.cursor, "cursor-page-2");
    assert.equal(createdWorkflows[0].params.continuationDepth, 1);

    // 3. Page 2 sends ?cursor=cursor-page-2 to Django; if cursor does not advance -> halts cleanly
    const summaryLoopGuard = await new RssIngestionWorkflow(
      {},
      makeEnv({
        feeds: [],
        has_more: true,
        next_cursor: "cursor-page-2",
      })
    ).run(
      {
        instanceId: "cont-loop",
        payload: createdWorkflows[0].params,
      },
      { do: async (_n, _o, fn) => fn() }
    );
    assert.equal(requestedPaths.includes("/v1/internal/feeds/due?cursor=cursor-page-2"), true);
    assert.equal(summaryLoopGuard.continuationEnqueued, undefined);
    assert.equal(queuedContinuations.length, 1, "Non-advancing cursor must NOT enqueue another continuation");

    // 4. Max continuation depth safety cap halts further continuations
    const summaryCap = await new RssIngestionWorkflow(
      {},
      makeEnv({
        feeds: [],
        has_more: true,
        next_cursor: "cursor-page-99",
      })
    ).run(
      {
        instanceId: "cont-cap",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-22T12:00:00Z",
          idempotencyKey: "cron-rss-cap",
          cursor: "cursor-page-10",
          continuationDepth: MAX_DUE_FEED_CONTINUATION_DEPTH,
        },
      },
      { do: async (_n, _o, fn) => fn() }
    );
    assert.equal(summaryCap.continuationEnqueued, undefined);
    assert.equal(queuedContinuations.length, 1, "MAX_DUE_FEED_CONTINUATION_DEPTH must halt further continuations");
  });
});

describe("Spec 011 Phase 1A — T009 Direct Official RSS Preference & Bounded Cold rsshub:// Subscribe Assist", () => {
  it("POST /v1/feeds/resolve prefers verified direct official RSS/Atom feeds over rsshub:// across URL, directory fallback, and keyword lookups", async () => {
    const snapshot = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-22T00:00:00.000Z",
      realtime_synced_at: "2026-12-22T00:00:00.000Z",
      registry_synced_at: "2026-12-22T00:00:00.000Z",
      items: [
        {
          id: "live-rsshub-with-fallback",
          title: "Fallback Test Publication",
          subtitle: "Has both rsshub route and direct official RSS fallback",
          feed_url: "rsshub://fallbackpub/index",
          fallback_feed_url: "https://fallbackpub.example.org/feed.xml",
          site_url: "https://fallbackpub.example.org",
          site_domain: "fallbackpub.example.org",
          language: "en",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "rsshub",
          provenance_sources: ["discover_authority"],
        },
        {
          id: "live-keyword-rsshub-first",
          title: "DualSource Digest",
          subtitle: "RSSHub listing in live snapshot",
          feed_url: "rsshub://dualsource/latest",
          fallback_feed_url: null,
          site_url: "https://dualsource.example.org",
          site_domain: "dualsource.example.org",
          language: "en",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "rsshub",
          provenance_sources: ["discover_authority"],
        },
      ],
      writers: [],
      starter_packs: [],
      route_builders: [],
    };
    const searchIndex = {
      schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
      generated_at: "2026-12-22T00:00:00.000Z",
      items: [
        {
          id: "reg-dualsource-direct",
          title: "DualSource Digest",
          subtitle: "Official direct RSS feed",
          feed_url: "https://dualsource.example.org/rss.xml",
          site_url: "https://dualsource.example.org",
          site_domain: "dualsource.example.org",
          language: "en",
          categories: ["engineering"],
          source_kind: "feed",
          transport: "direct_rss",
        },
      ],
    };
    const radarCache = {
      base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
      cached_at: Date.now(),
      rules: {
        "example.org": {
          _name: "Official Blog",
          blog: [{ title: "Posts", source: ["/"], target: "/official-blog/posts" }],
        },
      },
    };
    const bucket = createMemoryR2([
      [DIRECTORY_LIVE_SNAPSHOT_R2_KEY, snapshot],
      [DIRECTORY_SEARCH_INDEX_R2_KEY, searchIndex],
      [RADAR_CACHE_R2_KEY, radarCache],
    ]);
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };

    // 1. URL resolve: HTML <link rel="alternate"> discovered AFTER Radar rule MUST rank ahead of rsshub://!
    const urlResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "https://blog.example.org/" }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer },
      {
        fetchImpl: async () =>
          new Response(
            `<!doctype html><html><head><title>Official Blog</title><link rel="alternate" type="application/rss+xml" href="/official.xml" /></head><body>Hello</body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          ),
      }
    );
    assert.equal(urlResp.status, 200);
    const urlData = await urlResp.json();
    assert.equal(urlData.candidates[0]?.feed_url, "https://blog.example.org/official.xml");
    assert.equal(urlData.candidates[0]?.transport, "direct_rss");
    assert.equal(urlData.candidates[1]?.feed_url, "rsshub://official-blog/posts");

    // 2. Directory item carrying fallback_feed_url promotes direct official feed to index 0
    const fallbackResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "fallbackpub.example.org" }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }) }
    );
    const fallbackData = await fallbackResp.json();
    assert.equal(fallbackData.candidates[0]?.feed_url, "https://fallbackpub.example.org/feed.xml");
    assert.equal(fallbackData.candidates[0]?.transport, "direct_rss");
    assert.ok(fallbackData.candidates.some((c) => c.feed_url === "rsshub://fallbackpub/index"));

    // 3. Keyword search reorders direct official feed ahead of rsshub:// for the same site_domain
    const kwResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "DualSource", langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer }
    );
    const kwData = await kwResp.json();
    assert.equal(kwData.candidates[0]?.feed_url, "https://dualsource.example.org/rss.xml");
    assert.equal(kwData.candidates[0]?.transport, "direct_rss");
    assert.equal(kwData.candidates[1]?.feed_url, "rsshub://dualsource/latest");

    // 4. Unsafe SSRF fallback_feed_url is NEVER promoted
    const safeCheck = preferDirectOfficialCandidates([
      {
        id: "unsafe-fb",
        title: "Unsafe",
        subtitle: "Unsafe fallback",
        feed_url: "rsshub://test/route",
        fallback_feed_url: "http://127.0.0.1:8080/internal.xml",
        site_url: "https://example.org",
        site_domain: "example.org",
        language: "en",
        categories: [],
        source_kind: "feed",
        transport: "rsshub",
        discovered_via: "directory_live",
      },
    ]);
    assert.equal(safeCheck.length, 1);
    assert.equal(safeCheck[0].feed_url, "rsshub://test/route");
  });

  it("POST /v1/feeds/subscriptions hits R2 SWR cache with 0 container wakeups and synthesizes parseable raw XML bridge for Django", async () => {
    const canonicalUrl = "rsshub://sspai/index";
    const parsedDoc = parseCanonicalFeed(
      makeRssXml("少数派", "https://sspai.com", "/post/101"),
      "https://sspai.com/"
    );
    assert.ok(parsedDoc);
    const cacheKey = await buildRssHubFeedCacheKey(canonicalUrl);
    const rawKey = await buildRssHubRawCacheKey(canonicalUrl);
    const bucket = createMemoryR2([
      [
        cacheKey,
        {
          cached_at: Date.now(),
          resolved_feed_url: canonicalUrl,
          site_url: "https://sspai.com/",
          upstream_status: 200,
          etag: '"swr-etag-1"',
          last_modified: null,
          document: parsedDoc,
        },
      ],
    ]);

    const harness = createTrackedRssHubHarness(async () => {
      throw new Error("RssHubContainer must NOT wake on R2 SWR cache hit");
    });
    const queued = [];
    const resp = await handleFeedSubscriptionPostWithRssHubAssist(
      new Request("https://api.getreaderpod.app/v1/feeds/subscriptions", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: "Bearer test-jwt" },
        body: JSON.stringify({ feed_url: canonicalUrl }),
      }),
      {
        CONTENT_BUCKET: bucket,
        RSSHUB_CONTAINER: harness.binding,
        RSS_QUEUE: { send: async (msg) => queued.push(msg) },
      },
      undefined,
      {
        verifiedApiUserId: "user-1",
        forwardToDjango: async (forwarded) => {
          assert.deepEqual(await forwarded.json(), { feed_url: canonicalUrl });
          // Raw XML bridge must already be staged in R2 before Django executes!
          const stagedRaw = await bucket.get(rawKey);
          assert.ok(stagedRaw, "SWR JSON hit must stage feeds/rsshub-raw/v1/<sha256>.xml before forwarding to Django");
          const reparsed = parseCanonicalFeed(await stagedRaw.text(), "https://sspai.com/");
          assert.ok(reparsed && reparsed.entries.length === 1);
          assert.equal(reparsed.title, "少数派");
          return Response.json(
            {
              id: "sub-1",
              feed_source_id: "src-1",
              feed_url: canonicalUrl,
              title: "少数派",
              status: "active",
              last_polled_at: "2026-12-22T12:00:00Z",
            },
            { status: 201 }
          );
        },
      }
    );

    assert.equal(resp.status, 201);
    assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    assert.equal(resp.headers.get("X-ReaderPod-Initial-Sync"), "cache_hit");
    assert.equal(harness.bindingCalls.length, 0);
    assert.equal(queued.length, 0);

    // Direct sanity check on XML escaping in serializeCanonicalFeedToRssXml
    const escapedXml = serializeCanonicalFeedToRssXml(
      { ...parsedDoc, title: 'News & "Quotes" <Special>' },
      canonicalUrl
    );
    assert.ok(escapedXml.includes("News &amp; &quot;Quotes&quot; &lt;Special&gt;"));
  });

  it("POST /v1/feeds/subscriptions stages dual R2 keys on fast cold rsshub:// fetch and dispatches RSS_QUEUE poll_feed without hanging on slow/timeout", async () => {
    assert.equal(COLD_SUBSCRIBE_RSSHUB_TIMEOUT_MS, 8_000);

    // 1. Cold miss + fast container -> stages BOTH raw XML & SWR JSON cache before Django
    const fastBucket = createMemoryR2();
    const fastHarness = createTrackedRssHubHarness(async (request) => {
      assert.equal(new URL(request.url).pathname, "/sspai/cold-fast");
      return new Response(makeRssXml("Cold Fast", "https://sspai.com", "/post/fast"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml", ETag: '"cold-fast-etag"' },
      });
    });
    const fastQueued = [];
    const fastResp = await handleFeedSubscriptionPostWithRssHubAssist(
      new Request("https://api.getreaderpod.app/v1/feeds/subscriptions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ feed_url: "rsshub://sspai/cold-fast" }),
      }),
      {
        CONTENT_BUCKET: fastBucket,
        RSSHUB_CONTAINER: fastHarness.binding,
        RSS_QUEUE: { send: async (msg) => fastQueued.push(msg) },
      },
      undefined,
      {
        coldFetchTimeoutMs: 500,
        forwardToDjango: async () =>
          Response.json(
            {
              id: "sub-fast",
              feed_source_id: "src-fast",
              feed_url: "rsshub://sspai/cold-fast",
              title: "Cold Fast",
              status: "active",
              last_polled_at: "2026-12-22T12:00:00Z",
            },
            { status: 201 }
          ),
      }
    );

    assert.equal(fastResp.status, 201);
    assert.equal(fastResp.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
    assert.equal(fastResp.headers.get("X-ReaderPod-Initial-Sync"), "staged");
    assert.equal(fastHarness.containerFetchCalls.length, 1);
    assert.equal(fastHarness.bindingCalls[0].keepWarmHeader, null, "Interactive cold subscribe must respect sleepAfter lifecycle");
    assert.equal(fastQueued.length, 0);
    assert.ok(fastBucket.store.has(await buildRssHubRawCacheKey("rsshub://sspai/cold-fast")));
    assert.ok(fastBucket.store.has(await buildRssHubFeedCacheKey("rsshub://sspai/cold-fast")));

    // 2. Cold miss + hanging container (> timeout) -> NEVER hangs or 504s; returns 201 + initial_sync_status:"pending" + enqueues poll_feed!
    const slowHarness = createTrackedRssHubHarness(
      (request) =>
        new Promise((_resolve, reject) => {
          request.signal.addEventListener("abort", () => {
            reject(new DOMException("Aborted", "AbortError"));
          });
        })
    );
    const slowQueued = [];
    const startedMs = Date.now();
    const slowResp = await handleFeedSubscriptionPostWithRssHubAssist(
      new Request("https://api.getreaderpod.app/v1/feeds/subscriptions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ feed_url: "rsshub://sspai/cold-slow" }),
      }),
      {
        CONTENT_BUCKET: createMemoryR2(),
        RSSHUB_CONTAINER: slowHarness.binding,
        RSS_QUEUE: { send: async (msg) => slowQueued.push(msg) },
      },
      undefined,
      {
        coldFetchTimeoutMs: 40,
        forwardToDjango: async () =>
          Response.json(
            {
              id: "sub-slow",
              feed_source_id: "src-slow-uuid",
              feed_url: "rsshub://sspai/cold-slow",
              title: "rsshub://sspai/cold-slow",
              status: "active",
              last_polled_at: null,
            },
            { status: 201 }
          ),
      }
    );
    const elapsedMs = Date.now() - startedMs;
    assert.ok(elapsedMs < 500, `Bounded cold subscribe must return promptly after timeout, took ${elapsedMs}ms`);
    assert.equal(slowResp.status, 201);
    assert.equal(slowResp.headers.get("X-ReaderPod-Initial-Sync"), "pending");
    const slowBody = await slowResp.json();
    assert.equal(slowBody.initial_sync_status, "pending");
    assert.equal(slowQueued.length, 1);
    assert.equal(slowQueued[0].kind, "poll_feed");
    assert.equal(slowQueued[0].feedId, "src-slow-uuid");
    assert.equal(slowQueued[0].feedUrl, "rsshub://sspai/cold-slow");

    // 3. Pre-1A Django fallback (no feed_source_id) enqueues poll_due_feeds instead of bogus subscription UUID
    const pre1aQueued = [];
    const pre1aResp = await handleFeedSubscriptionPostWithRssHubAssist(
      new Request("https://api.getreaderpod.app/v1/feeds/subscriptions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ feed_url: "rsshub://sspai/pre1a" }),
      }),
      {
        CONTENT_BUCKET: createMemoryR2(),
        RSS_QUEUE: { send: async (msg) => pre1aQueued.push(msg) },
      },
      undefined,
      {
        coldFetchTimeoutMs: 25,
        forwardToDjango: async () =>
          Response.json(
            {
              id: "sub-pre1a",
              feed_url: "rsshub://sspai/pre1a",
              title: "rsshub://sspai/pre1a",
              status: "active",
              last_error_code: null,
            },
            { status: 201 }
          ),
      }
    );
    assert.equal(pre1aResp.status, 201);
    assert.equal(pre1aQueued.length, 1);
    assert.equal(pre1aQueued[0].kind, "poll_due_feeds");

    // 4. Direct HTTP(S) subscribe passes straight through with 0 R2/container/queue overhead
    const directQueued = [];
    const directResp = await handleFeedSubscriptionPostWithRssHubAssist(
      new Request("https://api.getreaderpod.app/v1/feeds/subscriptions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ feed_url: "https://sspai.com/feed" }),
      }),
      {
        CONTENT_BUCKET: {
          get: async () => {
            throw new Error("Direct HTTP(S) subscribe must not read R2");
          },
        },
        RSSHUB_CONTAINER: slowHarness.binding,
        RSS_QUEUE: { send: async (msg) => directQueued.push(msg) },
      },
      undefined,
      {
        forwardToDjango: async (forwarded) => {
          assert.deepEqual(await forwarded.json(), { feed_url: "https://sspai.com/feed" });
          return Response.json({ id: "sub-direct", feed_url: "https://sspai.com/feed", status: "active" }, { status: 201 });
        },
      }
    );
    assert.equal(directResp.status, 201);
    assert.equal(directQueued.length, 0);
  });
});
