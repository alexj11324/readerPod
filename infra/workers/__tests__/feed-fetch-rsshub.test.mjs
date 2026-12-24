import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  RADAR_CACHE_R2_KEY,
  RSSHUB_CONTAINER_CACHE_SOURCE,
} from "../author-rsshub.ts";
import {
  FEED_CACHE_STATUS_HEADER,
  RSSHUB_FEED_CACHE_PREFIX,
  RSSHUB_FEED_CACHE_TTL_MS,
  RSSHUB_FEED_STALE_TTL_MS,
  RSSHUB_FETCH_TIMEOUT_MS,
  RSSHUB_STALE_REVALIDATE_SOFT_TIMEOUT_MS,
  buildRssHubFeedCacheKey,
  fetchRawRssHubRoute,
  handleFeedFetch,
} from "../feed-fetch.ts";
import {
  RssHubContainer,
  RSSHUB_KEEP_WARM_HEADER,
} from "../rsshub-container.ts";
import {
  BLOCKED_RSSHUB_NAMESPACES,
  READERPOD_FEED_UA,
  RSSHUB_RAW_R2_CACHE_PREFIX,
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
  sha256Hex,
} from "../rsshub-route.ts";
import {
  RssIngestionWorkflow,
  buildRssHubRawCacheKey,
} from "../../workflows/rss-ingestion.ts";

function createMemoryR2() {
  const store = new Map();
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
        async json() {
          return JSON.parse(
            typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes)
          );
        },
        async text() {
          return typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes);
        },
      };
    },
    async put(key, value, options) {
      store.set(key, { value, options });
    },
  };
}

function createRssHubTestHarness(handler) {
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
  const calls = [];
  let stopCount = 0;

  container.containerFetch = async (request, port) => {
    const url = new URL(request.url);
    calls.push({
      method: request.method,
      pathname: url.pathname,
      search: url.search,
      port,
      keepWarmHeaderPresent: request.headers.has(RSSHUB_KEEP_WARM_HEADER),
    });
    return handler(request, port);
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
          return container.fetch(req);
        },
      };
    },
  };

  return { binding, calls, doCtx, getStopCount: () => stopCount };
}

const SSPAI_RSSHUB_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
  <channel>
    <title>少数派 - 首页</title>
    <link>https://sspai.com</link>
    <description>少数派首页精选全文</description>
    <item>
      <title>用自动化工作流重塑个人阅读体验</title>
      <link>/post/121048</link>
      <guid>https://sspai.com/post/121048</guid>
      <author>少数派作者</author>
      <pubDate>Sat, 19 Dec 2026 08:00:00 GMT</pubDate>
      <description><![CDATA[
        <p><img src="//cdnfile.sspai.com/2026/12/19/hero.jpeg?imageView2/2/w/1120/q/90&amp;format=webp" alt="封面" /></p>
        <p>过去一年里，我们尝试把日常阅读的 RSS 订阅、稍后阅读队列与双语对照整合成一套统一的工作流。相比依赖网页抓取，通过 RSSHub 直接读取结构化接口不仅可以拿到完整正文，也能保留所有配图与排版层次。</p>
        <h2>为什么选择统一订阅源</h2>
        <p>在实际使用过程中，我们发现稳定可靠的来源比数量更重要。本文会详细介绍如何配置多语言源列表、验证图片防盗链回退策略，以及在移动设备上保持流畅阅读体验的关键技巧。</p>
        <p><img data-original="https://cdnfile.sspai.com/2026/12/19/inline-1.png?imageMogr2/auto-orient&amp;quality=85" src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==" alt="配图" /></p>
      ]]></description>
    </item>
  </channel>
</rss>`;

describe("RSSHub Route Grammar Validator & Origin Mapper (rsshub-route.ts)", () => {
  it("accepts valid rsshub://<namespace>/<path> routes and normalizes trailing slashes & namespace casing", async () => {
    assert.equal(isRssHubUrl("rsshub://sspai/index"), true);
    assert.equal(isRssHubUrl("https://sspai.com/feed"), false);

    const sspai = parseSafeRssHubUrl("RSSHUB://SSPAI/index/");
    assert.ok(sspai);
    assert.equal(sspai.canonicalUrl, "rsshub://sspai/index");
    assert.equal(sspai.namespace, "sspai");
    assert.equal(sspai.routePath, "/sspai/index");
    assert.equal(sspai.upstreamSiteUrl, "https://sspai.com/");
    assert.equal(sspai.siteDomain, "sspai.com");

    const yt = parseSafeRssHubUrl("rsshub://youtube/user/@3blue1brown");
    assert.ok(yt);
    assert.equal(yt.routePath, "/youtube/user/@3blue1brown");
    assert.equal(yt.upstreamSiteUrl, "https://www.youtube.com/");

    assert.equal(normalizeRssHubRoutePathToUrl("/github/trending/daily/any"), "rsshub://github/trending/daily/any");
    assert.equal(parseSafeRssHubUrl("rsshub://nasa/apod")?.siteDomain, "apod.nasa.gov");
    assert.equal(parseSafeRssHubUrl("rsshub://bsky/profile/bsky.app")?.siteDomain, "bsky.app");
    assert.equal(READERPOD_FEED_UA, "ReaderPod/1.0 (+https://getreaderpod.app)");
    assert.equal(
      await buildRssHubRawCacheKey("rsshub://sspai/index"),
      `${RSSHUB_RAW_R2_CACHE_PREFIX}${await sha256Hex("rsshub://sspai/index")}.xml`
    );
  });

  it("blocks admin/internal namespaces, path traversal, double slashes, and control characters", () => {
    const rejected = [
      ...Array.from(BLOCKED_RSSHUB_NAMESPACES, (ns) => `rsshub://${ns}/probe`),
      "rsshub://api/radar/rules",
      "rsshub://__internal/stop",
      "rsshub://internal/status",
      "rsshub://healthz/check",
      "rsshub://metrics/prom",
      "rsshub://sspai/__internal/debug",
      "rsshub://sspai/../api/namespace",
      "rsshub://sspai/%2e%2e/api",
      "rsshub://sspai//index",
      "rsshub://sspai/",
      "rsshub://sspai",
      "rsshub://sspai/index\r\nX-Inject: 1",
      "rsshub://user:pass@sspai/index",
      "rsshub://sspai/index#frag",
    ];
    for (const bad of rejected) {
      assert.equal(parseSafeRssHubUrl(bad), null, `Expected rejection for ${bad}`);
    }
    assert.ok(parseSafeRssHubUrl("rsshub://github/api/changelog"), "Valid nested /api path segment should be allowed");
  });

  it("derives canonical HTTPS upstream origin and never returns rsshub:// or internal container hosts", () => {
    const fromParsed = resolveRssHubUpstreamOrigin("sspai", "https://sspai.com/matrix");
    assert.equal(fromParsed.siteUrl, "https://sspai.com/matrix");
    assert.equal(fromParsed.siteDomain, "sspai.com");

    const ignoringInternal = resolveRssHubUpstreamOrigin("sspai", "http://rsshub.internal/sspai/index");
    assert.equal(ignoringInternal.siteUrl, "https://sspai.com/");
    assert.equal(ignoringInternal.siteDomain, "sspai.com");

    const ignoringRssHubApp = resolveRssHubUpstreamOrigin("github", "https://rsshub.app/github/trending");
    assert.equal(ignoringRssHubApp.siteUrl, "https://github.com/");
  });

  it("matches protocol-adapter platform URLs for YouTube, GitHub, Telegram, Bilibili, Reddit, and Substack", () => {
    assert.equal(
      matchProtocolRssHubRoutes("https://www.youtube.com/@AndrejKarpathy")[0]?.feedUrl,
      "rsshub://youtube/user/@AndrejKarpathy"
    );
    assert.deepEqual(
      matchProtocolRssHubRoutes("https://github.com/swiftlang/swift").map((m) => m.feedUrl),
      ["rsshub://github/release/swiftlang/swift", "rsshub://github/issue/swiftlang/swift"]
    );
    assert.equal(
      matchProtocolRssHubRoutes("https://t.me/durov")[0]?.feedUrl,
      "rsshub://telegram/channel/durov"
    );
    assert.equal(
      matchProtocolRssHubRoutes("https://space.bilibili.com/2267573")[0]?.feedUrl,
      "rsshub://bilibili/user/video/2267573"
    );
    assert.equal(
      matchProtocolRssHubRoutes("https://www.reddit.com/r/MachineLearning")[0]?.feedUrl,
      "rsshub://reddit/subreddit/MachineLearning"
    );
    assert.equal(
      matchProtocolRssHubRoutes("https://oneusefulthing.substack.com/")[0]?.feedUrl,
      "https://oneusefulthing.substack.com/feed"
    );
  });
});

describe("Edge Feed Fetch RSSHub Container Routing, 15m R2 Cache & Radar Fallback", () => {
  it("routes rsshub://sspai/index through RssHubContainer, promotes full HTML description, resolves upstream HTTPS site_url, and caches in R2 for 15m", async () => {
    const bucket = createMemoryR2();
    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      assert.equal(url.pathname, "/sspai/index");
      return new Response(SSPAI_RSSHUB_XML, {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8", ETag: '"rsshub-sspai-1"' },
      });
    });

    const env = {
      CONTENT_BUCKET: bucket,
      RSSHUB_CONTAINER: harness.binding,
      RSSHUB_BASE_URL: "",
    };

    const req1 = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Request-Id": "req-rsshub-sspai-1" },
      body: JSON.stringify({ url: "rsshub://sspai/index", max_entries: 10 }),
    });
    const resp1 = await handleFeedFetch(req1, env);
    await harness.doCtx.flush();

    assert.equal(resp1.status, 200);
    assert.equal(resp1.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
    const data1 = await resp1.json();
    assert.equal(data1.status, "ok");
    assert.equal(data1.feed_url, "rsshub://sspai/index");
    assert.equal(data1.resolved_feed_url, "rsshub://sspai/index");
    assert.equal(data1.site_url, "https://sspai.com/");
    assert.equal(data1.title, "少数派 - 首页");
    assert.equal(data1.entries.length, 1);

    const entry = data1.entries[0];
    assert.equal(entry.url, "https://sspai.com/post/121048");
    assert.equal(entry.body_completeness, "full");
    assert.equal(entry.has_full_content, true);
    assert.ok(entry.content_html && entry.content_html.includes("inline-1.png"));
    assert.equal(
      entry.cover_image_url,
      "https://cdnfile.sspai.com/2026/12/19/hero.jpeg?imageView2/2/w/1120/q/90&format=webp"
    );

    const cacheKey = await buildRssHubFeedCacheKey("rsshub://sspai/index");
    assert.ok(cacheKey.startsWith(RSSHUB_FEED_CACHE_PREFIX));
    assert.ok(bucket.store.has(cacheKey), "Parsed RSSHub feed must be cached in R2");
    assert.equal(harness.calls.length, 1);
    assert.equal(
      harness.getStopCount(),
      0,
      "Single interactive request must stay warm within sleepAfter instead of stopping immediately"
    );

    // Second fetch hits the 15-minute R2 cache without waking RssHubContainer again!
    const req2 = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: "rsshub://sspai/index", max_entries: 10 }),
    });
    const resp2 = await handleFeedFetch(req2, env);
    assert.equal(resp2.status, 200);
    assert.equal(resp2.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    const data2 = await resp2.json();
    assert.equal(data2.resolved_feed_url, "rsshub://sspai/index");
    assert.equal(data2.entries.length, 1);
    assert.equal(harness.calls.length, 1, "Warm 15m R2 cache must NOT wake RssHubContainer");
  });

  it("fails closed with 503 rsshub_unavailable when RSSHub transport is not configured and 422 on disallowed rsshub:// paths", async () => {
    const unavailableResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://sspai/index" }),
      }),
      {}
    );
    assert.equal(unavailableResp.status, 503);
    assert.equal((await unavailableResp.json()).error_category, "rsshub_unavailable");

    const invalidResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://api/radar/rules" }),
      }),
      {}
    );
    assert.equal(invalidResp.status, 422);
    assert.equal((await invalidResp.json()).error_category, "invalid_url");
  });

  it("falls back to R2-cached Radar rules when an HTML page omits <link rel=alternate> and tags discovered_via=rsshub_radar", async () => {
    const bucket = createMemoryR2();
    await bucket.put(
      RADAR_CACHE_R2_KEY,
      JSON.stringify({
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: {
          "example-platform.org": {
            _name: "Example Platform",
            ".": [
              {
                title: "Channel Posts",
                source: ["/channel/:slug"],
                target: "/example-platform/channel/:slug",
              },
            ],
          },
        },
      })
    );

    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/example-platform/channel/systems") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel><title>Systems Channel</title><link>https://example-platform.org/channel/systems</link><item><title>Post One</title><link>https://example-platform.org/posts/1</link><description>Short note.</description></item></channel></rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      return new Response("Not Found", { status: 404 });
    });

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response("<!doctype html><html><head><title>Systems</title></head><body>No RSS link</body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });

    try {
      const resp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://example-platform.org/channel/systems", discover: true }),
        }),
        { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding }
      );
      await harness.doCtx.flush();

      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.resolved_feed_url, "rsshub://example-platform/channel/systems");
      assert.equal(data.site_url, "https://example-platform.org/channel/systems");
      assert.equal(data.discovered_via, "rsshub_radar");
      assert.equal(data.entries.length, 1);
      assert.deepEqual(
        harness.calls.map((c) => c.pathname),
        ["/example-platform/channel/systems"]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("RssIngestionWorkflow fetches due rsshub:// feeds via RSSHUB_CONTAINER and stages XML in R2 before Django internal poll", async () => {
    const bucket = createMemoryR2();
    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      assert.equal(url.pathname, "/sspai/index");
      return new Response(SSPAI_RSSHUB_XML, {
        status: 200,
        headers: { "Content-Type": "application/rss+xml", ETag: '"wf-etag-1"' },
      });
    });

    const backendCalls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      backendCalls.push({ url, init });
      if (String(url).endsWith("/v1/internal/feeds/due")) {
        return Response.json({
          feeds: [
            {
              id: "feed-sspai-1",
              canonical_feed_url: "rsshub://sspai/index",
              etag: "",
              last_modified: "",
            },
          ],
        });
      }
      if (String(url).endsWith("/v1/internal/feeds/feed-sspai-1/poll")) {
        return Response.json({
          feed_id: "feed-sspai-1",
          status: "ok",
          entries_created: 1,
          entries_skipped: 0,
          new_import_jobs: [],
        });
      }
      throw new Error(`Unexpected fetch ${url}`);
    };

    try {
      const env = {
        CONTENT_BUCKET: bucket,
        RSSHUB_CONTAINER: harness.binding,
        BACKEND_ORIGIN: "https://backend.example.test",
        WORKER_SHARED_SECRET: "worker-secret-test",
        IMPORT_QUEUE: { sendBatch: async () => undefined },
        INGESTION_DLQ: { send: async () => undefined },
      };
      const step = { do: async (_name, _opts, fn) => fn() };
      const workflow = new RssIngestionWorkflow({}, env);
      const summary = await workflow.run(
        {
          instanceId: "rss-rsshub-wf-1",
          payload: {
            kind: "poll_due_feeds",
            triggeredAt: "2026-12-19T08:00:00Z",
            idempotencyKey: "rss-rsshub-wf-1",
          },
        },
        step
      );
      await harness.doCtx.flush();

      assert.equal(summary.feedsProcessed, 1);
      assert.equal(summary.feedsSucceeded, 1);
      assert.equal(harness.calls.length, 1);
      assert.equal(harness.calls[0].pathname, "/sspai/index");

      const rawKey = await buildRssHubRawCacheKey("rsshub://sspai/index");
      assert.ok(bucket.store.has(rawKey), "Workflow must stage raw RSSHub XML in R2 for Django poll");
      const pollBody = JSON.parse(backendCalls[1].init.body);
      assert.equal(pollBody.canonical_feed_url, "rsshub://sspai/index");
      assert.equal(pollBody.etag, '"wf-etag-1"');
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("returns 504 timeout (not 503 rsshub_unavailable) on RssHubContainer timeout and preserves 503 on non-timeout container failures", async () => {
    assert.equal(RSSHUB_FETCH_TIMEOUT_MS, 28_000);

    // 1. Real timeout expiry via fetchRawRssHubRoute({ timeoutMs: 25 })
    const slowHarness = createRssHubTestHarness(
      (request) =>
        new Promise((_resolve, reject) => {
          if (request.signal.aborted) {
            reject(new DOMException("The operation was aborted.", "AbortError"));
            return;
          }
          request.signal.addEventListener(
            "abort",
            () => {
              reject(new DOMException("The operation was aborted.", "AbortError"));
            },
            { once: true }
          );
        })
    );
    const route = parseSafeRssHubUrl("rsshub://sspai/index");
    assert.ok(route);
    const rawTimeout = await fetchRawRssHubRoute(
      route,
      { RSSHUB_CONTAINER: slowHarness.binding, RSSHUB_BASE_URL: "" },
      { timeoutMs: 25 }
    );
    assert.equal(rawTimeout.ok, false);
    assert.equal(rawTimeout.status, 504);
    assert.equal(rawTimeout.category, "timeout");
    assert.equal(rawTimeout.message, "RSSHub route request timed out.");
    assert.equal(slowHarness.getStopCount(), 0);

    // 2. Full handleFeedFetch HTTP response on container AbortError -> 504 timeout
    const abortHarness = createRssHubTestHarness(async () => {
      throw new DOMException("The operation was aborted.", "AbortError");
    });
    const timeoutResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Request-Id": "req-rsshub-timeout-1" },
        body: JSON.stringify({ url: "rsshub://sspai/index" }),
      }),
      { CONTENT_BUCKET: createMemoryR2(), RSSHUB_CONTAINER: abortHarness.binding, RSSHUB_BASE_URL: "" }
    );
    assert.equal(timeoutResp.status, 504);
    const timeoutBody = await timeoutResp.json();
    assert.equal(timeoutBody.code, "timeout");
    assert.equal(timeoutBody.error_category, "timeout");
    assert.equal(timeoutBody.message, "RSSHub route request timed out.");
    assert.equal(abortHarness.getStopCount(), 0);

    // 3. Non-timeout container error still classifies as 503 rsshub_unavailable
    const unavailableHarness = createRssHubTestHarness(async () => {
      throw new Error("container connection reset");
    });
    const unavailableResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://sspai/index" }),
      }),
      { CONTENT_BUCKET: createMemoryR2(), RSSHUB_CONTAINER: unavailableHarness.binding, RSSHUB_BASE_URL: "" }
    );
    assert.equal(unavailableResp.status, 503);
    const unavailableBody = await unavailableResp.json();
    assert.equal(unavailableBody.code, "rsshub_unavailable");
    assert.equal(unavailableBody.error_category, "rsshub_unavailable");
  });

  it("reuses the warm RssHubContainer across back-to-back retry requests without stopping mid-retry and populates R2 cache on recovery", async () => {
    const bucket = createMemoryR2();
    let attempt = 0;
    const harness = createRssHubTestHarness(async () => {
      attempt += 1;
      if (attempt === 1) {
        throw new DOMException("The operation was aborted.", "AbortError");
      }
      return new Response(SSPAI_RSSHUB_XML, {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
      });
    });

    const env = {
      CONTENT_BUCKET: bucket,
      RSSHUB_CONTAINER: harness.binding,
      RSSHUB_BASE_URL: "",
    };

    const firstResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://sspai/index", max_entries: 10 }),
      }),
      env
    );
    await harness.doCtx.flush();
    assert.equal(firstResp.status, 504);
    assert.equal((await firstResp.json()).error_category, "timeout");
    assert.equal(harness.getStopCount(), 0, "Timed-out attempt must leave container warm for immediate retry");

    // Immediate back-to-back retry hits the warm container cleanly and populates R2 cache.
    const retryResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "rsshub://sspai/index", max_entries: 10 }),
      }),
      env
    );
    await harness.doCtx.flush();
    assert.equal(retryResp.status, 200);
    const retryData = await retryResp.json();
    assert.equal(retryData.status, "ok");
    assert.equal(retryData.entries.length, 1);
    assert.equal(harness.calls.length, 2);
    assert.equal(harness.getStopCount(), 0);

    const cacheKey = await buildRssHubFeedCacheKey("rsshub://sspai/index");
    assert.ok(bucket.store.has(cacheKey), "Successful retry must populate 15m R2 cache");
  });

  it("emits non-blocking privacy-safe edge_feed_fetch_failed telemetry on RSSHub rsshub_unavailable, timeout, and http_5xx failures", async () => {
    const originalFetch = globalThis.fetch;
    const posthogEvents = [];

    const createCtx = () => {
      const pending = [];
      return {
        pending,
        waitUntil(promise) {
          pending.push(Promise.resolve(promise));
        },
        async flush() {
          await Promise.all(pending);
        },
      };
    };

    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("posthog.com/capture")) {
        posthogEvents.push(JSON.parse(String(init?.body || "{}")));
        return new Response(JSON.stringify({ status: 1 }), { status: 200 });
      }
      throw new Error(`Unexpected external fetch: ${target}`);
    };

    try {
      // 1. RSSHub transport unconfigured -> 503 rsshub_unavailable
      const ctx1 = createCtx();
      const unavailResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-rsshub-unavail-1" },
          body: JSON.stringify({ url: "rsshub://sspai/index?secret=dontleak" }),
        }),
        { POSTHOG_PROJECT_TOKEN: "phc_test_rsshub_token" },
        ctx1
      );
      await ctx1.flush();
      assert.equal(unavailResp.status, 503);
      assert.equal(ctx1.pending.length, 1);

      // 2. RSSHub container AbortError -> 504 timeout
      const abortHarness = createRssHubTestHarness(async () => {
        throw new DOMException("The operation was aborted.", "AbortError");
      });
      const ctx2 = createCtx();
      const timeoutResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-rsshub-to-2" },
          body: JSON.stringify({ url: "rsshub://sspai/index" }),
        }),
        {
          CONTENT_BUCKET: createMemoryR2(),
          RSSHUB_CONTAINER: abortHarness.binding,
          RSSHUB_BASE_URL: "",
          POSTHOG_PROJECT_TOKEN: "phc_test_rsshub_token",
        },
        ctx2
      );
      await ctx2.flush();
      assert.equal(timeoutResp.status, 504);

      // 3. RSSHub container upstream HTTP 502 -> 502 http_5xx with upstream_status=502
      const err502Harness = createRssHubTestHarness(async () => new Response("Bad Gateway", { status: 502 }));
      const ctx3 = createCtx();
      const err502Resp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-rsshub-502-3" },
          body: JSON.stringify({ url: "rsshub://sspai/index" }),
        }),
        {
          CONTENT_BUCKET: createMemoryR2(),
          RSSHUB_CONTAINER: err502Harness.binding,
          RSSHUB_BASE_URL: "",
          POSTHOG_PROJECT_TOKEN: "phc_test_rsshub_token",
        },
        ctx3
      );
      await ctx3.flush();
      assert.equal(err502Resp.status, 502);

      assert.equal(posthogEvents.length, 3);

      assert.equal(posthogEvents[0].event, "edge_feed_fetch_failed");
      assert.equal(posthogEvents[0].properties.error_code, "rsshub_unavailable");
      assert.equal(posthogEvents[0].properties.is_rsshub, true);
      assert.equal(posthogEvents[0].properties.upstream_status, null);
      assert.equal(posthogEvents[0].properties.http_status, 503);
      assert.ok(!JSON.stringify(posthogEvents[0]).includes("dontleak"));
      assert.ok(!JSON.stringify(posthogEvents[0]).includes("rsshub://"));

      assert.equal(posthogEvents[1].event, "edge_feed_fetch_failed");
      assert.equal(posthogEvents[1].properties.error_code, "timeout");
      assert.equal(posthogEvents[1].properties.is_rsshub, true);
      assert.equal(posthogEvents[1].properties.upstream_status, null);
      assert.equal(posthogEvents[1].properties.http_status, 504);

      assert.equal(posthogEvents[2].event, "edge_feed_fetch_failed");
      assert.equal(posthogEvents[2].properties.error_code, "http_5xx");
      assert.equal(posthogEvents[2].properties.is_rsshub, true);
      assert.equal(posthogEvents[2].properties.upstream_status, 502);
      assert.equal(posthogEvents[2].properties.http_status, 502);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

function buildSspaiRssXml(itemTitle, postId = "121048") {
  return `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
  <channel>
    <title>少数派 - 首页</title>
    <link>https://sspai.com</link>
    <description>少数派首页精选全文</description>
    <item>
      <title>${itemTitle}</title>
      <link>/post/${postId}</link>
      <guid>https://sspai.com/post/${postId}</guid>
      <author>少数派作者</author>
      <pubDate>Tue, 22 Dec 2026 08:00:00 GMT</pubDate>
      <description><![CDATA[<p>RSSHub 缓存回退与后台刷新测试正文。</p>]]></description>
    </item>
  </channel>
</rss>`;
}

function createWaitUntilCtx() {
  const pending = [];
  return {
    pending,
    waitUntil(promise) {
      pending.push(Promise.resolve(promise));
    },
    async flush() {
      await Promise.all(pending);
    },
  };
}

async function seedRssHubCacheEntry(bucket, canonicalUrl, { ageMs, title = "旧缓存文章", postId = "100001" }) {
  const key = await buildRssHubFeedCacheKey(canonicalUrl);
  const payload = {
    cached_at: Date.now() - ageMs,
    resolved_feed_url: canonicalUrl,
    site_url: "https://sspai.com/",
    upstream_status: 200,
    etag: '"cached-etag-1"',
    last_modified: null,
    document: {
      parser_version: "feedsmith_v1",
      format: "rss",
      feed_url: canonicalUrl,
      base_url: "https://sspai.com/",
      site_url: "https://sspai.com/",
      title: "少数派 - 首页",
      description: "少数派首页精选全文",
      avatar_url: null,
      author_name: null,
      distinct_authors: ["少数派作者"],
      entries: [
        {
          guid: `https://sspai.com/post/${postId}`,
          url: `https://sspai.com/post/${postId}`,
          title,
          published_at: "2026-12-21T08:00:00.000Z",
          updated_at: null,
          authors: ["少数派作者"],
          primary_author: "少数派作者",
          summary_text: "缓存文章摘要",
          content_html: "<p>缓存文章正文</p>",
          content_text: "缓存文章正文",
          has_full_content: true,
          body_completeness: "full",
          source_name: "少数派 - 首页",
          cover_image_url: null,
          enclosures: [],
          podcast: null,
          categories: [],
        },
      ],
    },
  };
  await bucket.put(key, JSON.stringify(payload), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
  });
  return key;
}

describe("Edge RSSHub R2 Stale-While-Revalidate, Stale-If-Error & Single-Flight Dedup", () => {
  it("exports 15m fresh TTL, 24h stale TTL, and 4s default soft revalidation timeout", () => {
    assert.equal(RSSHUB_FEED_CACHE_TTL_MS, 15 * 60 * 1000);
    assert.equal(RSSHUB_FEED_STALE_TTL_MS, 24 * 60 * 60 * 1000);
    assert.equal(RSSHUB_STALE_REVALIDATE_SOFT_TIMEOUT_MS, 4_000);
  });

  it("1. fresh R2 cache (< 15m) returns immediately with X-ReaderPod-Feed-Cache: HIT and 0 container fetches", async () => {
    const bucket = createMemoryR2();
    const canonicalUrl = "rsshub://sspai/swr-fresh";
    await seedRssHubCacheEntry(bucket, canonicalUrl, {
      ageMs: 5 * 60 * 1000,
      title: "新鲜缓存文章",
      postId: "200001",
    });

    const harness = createRssHubTestHarness(async () => {
      throw new Error("Container must NOT be called for fresh R2 cache");
    });

    const ctx = createWaitUntilCtx();
    const resp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-fresh-1" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" },
      ctx,
      { staleRevalidateSoftTimeoutMs: 40 }
    );
    await ctx.flush();

    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    assert.equal(resp.headers.get("X-Request-Id"), "req-swr-fresh-1");
    const data = await resp.json();
    assert.equal(data.status, "ok");
    assert.equal(data.entries[0].title, "新鲜缓存文章");
    assert.equal(harness.calls.length, 0);
    assert.equal(ctx.pending.length, 0);
  });

  it("2. stale R2 cache (> 15m, < 24h) + fast live refresh (< softTimeoutMs) returns fresh live entries and updates R2", async () => {
    const bucket = createMemoryR2();
    const canonicalUrl = "rsshub://sspai/swr-fast-live";
    const cacheKey = await seedRssHubCacheEntry(bucket, canonicalUrl, {
      ageMs: 30 * 60 * 1000,
      title: "旧缓存文章",
      postId: "200002",
    });
    const beforeCached = await (await bucket.get(cacheKey)).json();

    const harness = createRssHubTestHarness(async () => {
      return new Response(buildSspaiRssXml("实时刷新文章", "200099"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8", ETag: '"live-etag-2"' },
      });
    });

    const env = { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" };
    const ctx = createWaitUntilCtx();
    const resp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-fast-1" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      env,
      ctx,
      { staleRevalidateSoftTimeoutMs: 500 }
    );
    await ctx.flush();

    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
    const data = await resp.json();
    assert.equal(data.status, "ok");
    assert.equal(data.entries[0].title, "实时刷新文章");
    assert.equal(data.entries[0].url, "https://sspai.com/post/200099");
    assert.equal(harness.calls.length, 1);

    const afterCached = await (await bucket.get(cacheKey)).json();
    assert.ok(afterCached.cached_at > beforeCached.cached_at, "R2 cached_at must advance after live refresh");
    assert.equal(afterCached.document.entries[0].title, "实时刷新文章");

    // Subsequent fetch hits the newly fresh R2 cache without waking the container.
    const resp2 = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      env
    );
    assert.equal(resp2.status, 200);
    assert.equal(resp2.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    assert.equal((await resp2.json()).entries[0].title, "实时刷新文章");
    assert.equal(harness.calls.length, 1);
  });

  it("3. stale R2 cache (> 15m, < 24h) + slow cold-boot container (> softTimeoutMs) returns STALE promptly while ctx.waitUntil updates R2", async () => {
    const bucket = createMemoryR2();
    const canonicalUrl = "rsshub://sspai/swr-slow-cold-boot";
    const cacheKey = await seedRssHubCacheEntry(bucket, canonicalUrl, {
      ageMs: 2 * 60 * 60 * 1000,
      title: "冷启动期间的旧缓存文章",
      postId: "300001",
    });

    let releaseContainer;
    const containerGate = new Promise((resolve) => {
      releaseContainer = resolve;
    });

    const harness = createRssHubTestHarness(async () => {
      await containerGate;
      return new Response(buildSspaiRssXml("后台冷启动刷新后的新文章", "300002"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8", ETag: '"bg-etag-3"' },
      });
    });

    const env = { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" };
    const ctx = createWaitUntilCtx();

    const startedAt = Date.now();
    const resp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-slow-1" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      env,
      ctx,
      { staleRevalidateSoftTimeoutMs: 40 }
    );
    const elapsedMs = Date.now() - startedAt;

    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "STALE");
    assert.equal(resp.headers.get("Cache-Control"), "no-store");
    assert.equal(resp.headers.get("X-Request-Id"), "req-swr-slow-1");
    assert.ok(elapsedMs < 300, `Expected prompt stale response near 40ms soft timeout, got ${elapsedMs}ms`);
    const staleData = await resp.json();
    assert.equal(staleData.status, "ok");
    assert.equal(staleData.entries[0].title, "冷启动期间的旧缓存文章");
    assert.equal(ctx.pending.length, 1, "Background refresh must be attached to ctx.waitUntil");
    assert.equal(harness.calls.length, 1);

    // Release the slow container and let ctx.waitUntil finish populating R2.
    releaseContainer();
    await ctx.flush();

    const updated = await (await bucket.get(cacheKey)).json();
    assert.equal(updated.document.entries[0].title, "后台冷启动刷新后的新文章");

    // Next user pull immediately gets fresh HIT with the new entry and 0 container calls.
    const nextResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      env
    );
    assert.equal(nextResp.status, 200);
    assert.equal(nextResp.headers.get(FEED_CACHE_STATUS_HEADER), "HIT");
    assert.equal((await nextResp.json()).entries[0].title, "后台冷启动刷新后的新文章");
    assert.equal(harness.calls.length, 1);
  });

  it("4. stale R2 cache (> 15m, < 24h) + live 504/503/502/parse failures fall back cleanly to STALE (HTTP 200, zero user-facing 504)", async () => {
    const originalFetch = globalThis.fetch;
    const posthogEvents = [];
    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("posthog.com/capture")) {
        posthogEvents.push(JSON.parse(String(init?.body || "{}")));
        return new Response(JSON.stringify({ status: 1 }), { status: 200 });
      }
      throw new Error(`Unexpected fetch: ${target}`);
    };

    try {
      const failureModes = [
        {
          name: "504 timeout",
          route: "rsshub://sspai/swr-sie-504",
          handler: async () => {
            throw new DOMException("The operation was aborted.", "AbortError");
          },
        },
        {
          name: "503 unavailable",
          route: "rsshub://sspai/swr-sie-503",
          handler: async () => {
            throw new Error("container connection reset");
          },
        },
        {
          name: "502 bad gateway",
          route: "rsshub://sspai/swr-sie-502",
          handler: async () => new Response("Bad Gateway", { status: 502 }),
        },
        {
          name: "parse_failed invalid body",
          route: "rsshub://sspai/swr-sie-parse",
          handler: async () => new Response("<html>not xml</html>", { status: 200, headers: { "Content-Type": "text/html" } }),
        },
      ];

      for (const mode of failureModes) {
        const bucket = createMemoryR2();
        await seedRssHubCacheEntry(bucket, mode.route, {
          ageMs: 6 * 60 * 60 * 1000,
          title: `降级缓存-${mode.name}`,
          postId: "400001",
        });
        const harness = createRssHubTestHarness(mode.handler);
        const ctx = createWaitUntilCtx();

        const resp = await handleFeedFetch(
          new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
            method: "POST",
            headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-sie-1" },
            body: JSON.stringify({ url: mode.route, max_entries: 10 }),
          }),
          {
            CONTENT_BUCKET: bucket,
            RSSHUB_CONTAINER: harness.binding,
            RSSHUB_BASE_URL: "",
            POSTHOG_PROJECT_TOKEN: "phc_test_sie_token",
          },
          ctx,
          { staleRevalidateSoftTimeoutMs: 500 }
        );
        await ctx.flush();

        assert.equal(resp.status, 200, `Expected HTTP 200 stale-if-error fallback for ${mode.name}`);
        assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "STALE");
        const data = await resp.json();
        assert.equal(data.status, "ok");
        assert.equal(data.entries[0].title, `降级缓存-${mode.name}`);
      }

      assert.equal(posthogEvents.length, 0, "Stale-if-error 200 fallback must not emit edge_feed_fetch_failed");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("5. expired R2 cache (> 24h) or missing cache waits full live fetch and returns honest 504/503 + edge_feed_fetch_failed telemetry", async () => {
    const originalFetch = globalThis.fetch;
    const posthogEvents = [];
    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("posthog.com/capture")) {
        posthogEvents.push(JSON.parse(String(init?.body || "{}")));
        return new Response(JSON.stringify({ status: 1 }), { status: 200 });
      }
      throw new Error(`Unexpected fetch: ${target}`);
    };

    try {
      // 5a. Expired R2 cache (> 24h) + container timeout -> honest 504 + telemetry
      const expiredBucket = createMemoryR2();
      const expiredRoute = "rsshub://sspai/swr-expired-24h";
      await seedRssHubCacheEntry(expiredBucket, expiredRoute, {
        ageMs: RSSHUB_FEED_STALE_TTL_MS + 60_000,
        title: "已超过24小时的过期缓存",
        postId: "500001",
      });
      const timeoutHarness = createRssHubTestHarness(async () => {
        throw new DOMException("The operation was aborted.", "AbortError");
      });
      const ctx1 = createWaitUntilCtx();
      const resp1 = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-expired-1" },
          body: JSON.stringify({ url: expiredRoute }),
        }),
        {
          CONTENT_BUCKET: expiredBucket,
          RSSHUB_CONTAINER: timeoutHarness.binding,
          RSSHUB_BASE_URL: "",
          POSTHOG_PROJECT_TOKEN: "phc_test_expired_token",
        },
        ctx1,
        { staleRevalidateSoftTimeoutMs: 40 }
      );
      await ctx1.flush();

      assert.equal(resp1.status, 504);
      const body1 = await resp1.json();
      assert.equal(body1.error_category, "timeout");
      assert.equal(timeoutHarness.calls.length, 1);

      // 5b. Missing cache + container unavailable -> honest 503 + telemetry
      const unavailHarness = createRssHubTestHarness(async () => {
        throw new Error("container unreachable");
      });
      const ctx2 = createWaitUntilCtx();
      const resp2 = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-swr-missing-2" },
          body: JSON.stringify({ url: "rsshub://sspai/swr-cold-missing" }),
        }),
        {
          CONTENT_BUCKET: createMemoryR2(),
          RSSHUB_CONTAINER: unavailHarness.binding,
          RSSHUB_BASE_URL: "",
          POSTHOG_PROJECT_TOKEN: "phc_test_expired_token",
        },
        ctx2,
        { staleRevalidateSoftTimeoutMs: 40 }
      );
      await ctx2.flush();

      assert.equal(resp2.status, 503);
      const body2 = await resp2.json();
      assert.equal(body2.error_category, "rsshub_unavailable");

      assert.equal(posthogEvents.length, 2);
      assert.equal(posthogEvents[0].event, "edge_feed_fetch_failed");
      assert.equal(posthogEvents[0].properties.error_code, "timeout");
      assert.equal(posthogEvents[0].properties.http_status, 504);
      assert.equal(posthogEvents[1].event, "edge_feed_fetch_failed");
      assert.equal(posthogEvents[1].properties.error_code, "rsshub_unavailable");
      assert.equal(posthogEvents[1].properties.http_status, 503);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("6. single-flight deduplication: two concurrent requests for the same stale route trigger only 1 container fetch", async () => {
    const bucket = createMemoryR2();
    const canonicalUrl = "rsshub://sspai/swr-single-flight";
    const cacheKey = await seedRssHubCacheEntry(bucket, canonicalUrl, {
      ageMs: 45 * 60 * 1000,
      title: "并发前的旧缓存",
      postId: "600001",
    });

    let releaseContainer;
    const containerGate = new Promise((resolve) => {
      releaseContainer = resolve;
    });

    const harness = createRssHubTestHarness(async () => {
      await containerGate;
      return new Response(buildSspaiRssXml("单飞去重刷新后的文章", "600002"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
      });
    });

    const env = { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" };
    const ctx1 = createWaitUntilCtx();
    const ctx2 = createWaitUntilCtx();

    const req1 = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Request-Id": "req-sf-1" },
      body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
    });
    const req2 = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Request-Id": "req-sf-2" },
      body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
    });

    const [resp1, resp2] = await Promise.all([
      handleFeedFetch(req1, env, ctx1, { staleRevalidateSoftTimeoutMs: 40 }),
      handleFeedFetch(req2, env, ctx2, { staleRevalidateSoftTimeoutMs: 40 }),
    ]);

    assert.equal(resp1.status, 200);
    assert.equal(resp2.status, 200);
    assert.equal(resp1.headers.get(FEED_CACHE_STATUS_HEADER), "STALE");
    assert.equal(resp2.headers.get(FEED_CACHE_STATUS_HEADER), "STALE");
    assert.equal(harness.calls.length, 1, "Two concurrent stale pulls must trigger only 1 container fetch");
    assert.equal(
      ctx1.pending.length + ctx2.pending.length,
      1,
      "Only the single-flight creator should attach ctx.waitUntil; concurrent joiner must not"
    );

    // Finish background refresh and verify R2 is updated cleanly and in-flight map cleaned up.
    releaseContainer();
    await Promise.all([ctx1.flush(), ctx2.flush()]);

    const updated = await (await bucket.get(cacheKey)).json();
    assert.equal(updated.document.entries[0].title, "单飞去重刷新后的文章");
    assert.equal(harness.calls.length, 1);

    // Re-seed stale cache and verify a new refresh can run after single-flight cleanup.
    await seedRssHubCacheEntry(bucket, canonicalUrl, {
      ageMs: 45 * 60 * 1000,
      title: "第二轮过期缓存",
      postId: "600003",
    });
    const harness2 = createRssHubTestHarness(async () => {
      return new Response(buildSspaiRssXml("第二轮刷新成功", "600004"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
      });
    });
    const ctx3 = createWaitUntilCtx();
    const resp3 = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 10 }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness2.binding, RSSHUB_BASE_URL: "" },
      ctx3,
      { staleRevalidateSoftTimeoutMs: 500 }
    );
    await ctx3.flush();
    assert.equal(resp3.status, 200);
    assert.equal(resp3.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
    assert.equal((await resp3.json()).entries[0].title, "第二轮刷新成功");
    assert.equal(harness2.calls.length, 1, "Single-flight map must be cleaned up in finally so subsequent refreshes execute");
  });

  it("7. cold/expired miss registers ctx.waitUntil strictly on the single-flight creator (not joiner) while deduplicating to 1 fetch", async () => {
    for (const scenario of [
      { name: "missing cache", seedExpired: false, route: "rsshub://sspai/swr-cold-sf-missing" },
      { name: "expired >24h cache", seedExpired: true, route: "rsshub://sspai/swr-cold-sf-expired" },
    ]) {
      const bucket = createMemoryR2();
      if (scenario.seedExpired) {
        await seedRssHubCacheEntry(bucket, scenario.route, {
          ageMs: RSSHUB_FEED_STALE_TTL_MS + 60_000,
          title: "超过24小时的旧缓存",
          postId: "700000",
        });
      }

      let releaseContainer;
      let notifyContainerEntered;
      const containerEntered = new Promise((resolve) => {
        notifyContainerEntered = resolve;
      });
      const containerGate = new Promise((resolve) => {
        releaseContainer = resolve;
      });

      const harness = createRssHubTestHarness(async () => {
        notifyContainerEntered();
        await containerGate;
        return new Response(buildSspaiRssXml(`冷启动单飞成功-${scenario.name}`, "700001"), {
          status: 200,
          headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
        });
      });

      const env = { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" };
      const creatorCtx = createWaitUntilCtx();
      const joinerCtx = createWaitUntilCtx();

      // Start Request A (creator) first and wait until it enters the container so creator/joiner ordering is deterministic.
      const p1 = handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-cold-creator-1" },
          body: JSON.stringify({ url: scenario.route, max_entries: 10 }),
        }),
        env,
        creatorCtx
      );
      await containerEntered;

      // Start Request B (joiner) while creator's flight is active.
      const p2 = handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-cold-joiner-2" },
          body: JSON.stringify({ url: scenario.route, max_entries: 10 }),
        }),
        env,
        joinerCtx
      );

      // Yield briefly so joiner reaches inFlightRssHubRefreshes before releasing the container.
      await new Promise((resolve) => setTimeout(resolve, 15));
      assert.equal(creatorCtx.pending.length, 1, `${scenario.name}: creator must anchor ctx.waitUntil before yielding`);
      assert.equal(joinerCtx.pending.length, 0, `${scenario.name}: joiner must NOT attach foreign flight to ctx.waitUntil`);
      assert.equal(harness.calls.length, 1, `${scenario.name}: concurrent cold/expired requests must share 1 container fetch`);

      releaseContainer();
      const [resp1, resp2] = await Promise.all([p1, p2]);
      await Promise.all([creatorCtx.flush(), joinerCtx.flush()]);

      assert.equal(resp1.status, 200);
      assert.equal(resp2.status, 200);
      assert.equal(resp1.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
      assert.equal(resp2.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
      assert.equal((await resp1.json()).entries[0].title, `冷启动单飞成功-${scenario.name}`);
      assert.equal((await resp2.json()).entries[0].title, `冷启动单飞成功-${scenario.name}`);
      assert.equal(harness.calls.length, 1);
    }
  });

  it("8. single-flight map cleans up after failed refreshes (504/503) so subsequent requests trigger fresh container fetches", async () => {
    for (const failure of [
      {
        name: "504 timeout",
        route: "rsshub://sspai/swr-cleanup-504",
        expectedStatus: 504,
        failFn: async () => {
          throw new DOMException("The operation was aborted.", "AbortError");
        },
      },
      {
        name: "503 unavailable",
        route: "rsshub://sspai/swr-cleanup-503",
        expectedStatus: 503,
        failFn: async () => {
          throw new Error("container connection reset");
        },
      },
    ]) {
      const bucket = createMemoryR2();
      let attempt = 0;
      const harness = createRssHubTestHarness(async () => {
        attempt += 1;
        if (attempt === 1) {
          return failure.failFn();
        }
        return new Response(buildSspaiRssXml(`失败后重试成功-${failure.name}`, "800001"), {
          status: 200,
          headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
        });
      });

      const env = { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" };
      const ctx1 = createWaitUntilCtx();
      const resp1 = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: failure.route, max_entries: 10 }),
        }),
        env,
        ctx1
      );
      await ctx1.flush();
      assert.equal(resp1.status, failure.expectedStatus);
      assert.equal(harness.calls.length, 1);

      // Next request must NOT observe a stuck rejected/failed single-flight promise; it must fetch live and succeed.
      const ctx2 = createWaitUntilCtx();
      const resp2 = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: failure.route, max_entries: 10 }),
        }),
        env,
        ctx2
      );
      await ctx2.flush();
      assert.equal(resp2.status, 200, `${failure.name}: subsequent request must recover after single-flight cleanup`);
      assert.equal(resp2.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
      assert.equal((await resp2.json()).entries[0].title, `失败后重试成功-${failure.name}`);
      assert.equal(harness.calls.length, 2);
    }
  });

  it("9. slices STALE responses to max_entries and handles ctx === undefined with post-soft-timeout failure cleanly (zero unhandled rejections)", async () => {
    const bucket = createMemoryR2();
    const canonicalUrl = "rsshub://sspai/swr-stale-slice-and-no-ctx";
    const key = await buildRssHubFeedCacheKey(canonicalUrl);

    const makeEntry = (idx) => ({
      guid: `https://sspai.com/post/90000${idx}`,
      url: `https://sspai.com/post/90000${idx}`,
      title: `缓存条目 ${idx}`,
      published_at: `2026-12-21T0${idx}:00:00.000Z`,
      updated_at: null,
      authors: ["少数派作者"],
      primary_author: "少数派作者",
      summary_text: `摘要 ${idx}`,
      content_html: `<p>正文 ${idx}</p>`,
      content_text: `正文 ${idx}`,
      has_full_content: true,
      body_completeness: "full",
      source_name: "少数派 - 首页",
      cover_image_url: null,
      enclosures: [],
      podcast: null,
      categories: [],
    });

    await bucket.put(
      key,
      JSON.stringify({
        cached_at: Date.now() - 2 * 60 * 60 * 1000,
        resolved_feed_url: canonicalUrl,
        site_url: "https://sspai.com/",
        upstream_status: 200,
        etag: '"stale-multi-1"',
        last_modified: null,
        document: {
          parser_version: "feedsmith_v1",
          format: "rss",
          feed_url: canonicalUrl,
          base_url: "https://sspai.com/",
          site_url: "https://sspai.com/",
          title: "少数派 - 首页",
          description: "少数派首页精选全文",
          avatar_url: null,
          author_name: null,
          distinct_authors: ["少数派作者"],
          entries: [makeEntry(1), makeEntry(2), makeEntry(3), makeEntry(4), makeEntry(5)],
        },
      }),
      { httpMetadata: { contentType: "application/json; charset=utf-8" } }
    );

    let failSlowContainer;
    const containerGate = new Promise((_resolve, reject) => {
      failSlowContainer = reject;
    });
    let settledCount = 0;
    const harness = createRssHubTestHarness(async () => {
      try {
        await containerGate;
        return new Response("", { status: 500 });
      } finally {
        settledCount += 1;
      }
    });

    // Pass ctx === undefined and softTimeoutMs: 30; container rejects AFTER soft timeout returns STALE.
    const resp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Request-Id": "req-stale-slice-1" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 2 }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" },
      undefined,
      { staleRevalidateSoftTimeoutMs: 30 }
    );

    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get(FEED_CACHE_STATUS_HEADER), "STALE");
    const data = await resp.json();
    assert.equal(data.entries.length, 2, "STALE response must strictly slice entries to max_entries");
    assert.deepEqual(
      data.entries.map((e) => e.title),
      ["缓存条目 1", "缓存条目 2"]
    );

    // Reject the in-flight container AFTER handleFeedFetch already returned STALE;
    // under --unhandled-rejections=throw any leaked rejection would crash the test process.
    failSlowContainer(new Error("late container crash after soft timeout"));
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(settledCount, 1);

    // Confirm single-flight map cleaned up even after late post-timeout failure without ctx.
    const recoveryHarness = createRssHubTestHarness(async () => {
      return new Response(buildSspaiRssXml("晚失败后恢复成功", "900099"), {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
      });
    });
    const recoveryResp = await handleFeedFetch(
      new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: canonicalUrl, max_entries: 5 }),
      }),
      { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: recoveryHarness.binding, RSSHUB_BASE_URL: "" },
      undefined,
      { staleRevalidateSoftTimeoutMs: 500 }
    );
    assert.equal(recoveryResp.status, 200);
    assert.equal(recoveryResp.headers.get(FEED_CACHE_STATUS_HEADER), "MISS");
    assert.equal((await recoveryResp.json()).entries[0].title, "晚失败后恢复成功");
    assert.equal(recoveryHarness.calls.length, 1);
  });

  it("refuses container-unsupported social routes (/twitter/*, /facebook/*) on RSSHUB_CONTAINER without waking it", async () => {
    const bucket = createMemoryR2();
    await bucket.put(
      RADAR_CACHE_R2_KEY,
      JSON.stringify({
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: {
          "x.com": {
            ".": [
              {
                title: "Twitter User",
                source: ["/:id"],
                target: "/twitter/user/:id",
              },
            ],
          },
          "facebook.com": {
            www: [
              {
                title: "Facebook Page",
                source: ["/:page"],
                target: "/facebook/page/:page",
              },
            ],
          },
        },
      })
    );

    const harness = createRssHubTestHarness(async () => {
      throw new Error("RssHubContainer must not be invoked for /twitter/* or /facebook/*");
    });

    // 1. Direct rsshub://twitter/... and rsshub://facebook/... routes fail closed without waking container.
    for (const socialRoute of ["rsshub://twitter/user/paulg", "rsshub://facebook/page/example"]) {
      const resp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: socialRoute, max_entries: 5 }),
        }),
        { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" }
      );
      assert.equal(resp.status, 503);
      assert.equal((await resp.json()).error_category, "rsshub_unavailable");
    }

    // 2. HTTP URL fallback via Radar skips social routes when transport is container.
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const fallbackResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://x.com/paulg", max_entries: 5 }),
        }),
        { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: harness.binding, RSSHUB_BASE_URL: "" }
      );
      assert.notEqual(fallbackResp.status, 200);
      assert.equal(harness.calls.length, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
