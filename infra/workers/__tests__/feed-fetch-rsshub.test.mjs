import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  RADAR_CACHE_R2_KEY,
  RSSHUB_CONTAINER_CACHE_SOURCE,
} from "../author-rsshub.ts";
import {
  RSSHUB_FEED_CACHE_PREFIX,
  RSSHUB_FETCH_TIMEOUT_MS,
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
