import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import zlib from "node:zlib";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  CONTAINER_FEED_FETCH_TIMEOUT_MS,
  RADAR_CACHE_R2_KEY,
  RSSHUB_CONTAINER_CACHE_SOURCE,
  discoverAuthorViaLayer1,
  loadRssHubRadarRules,
  resolveRssHubTransport,
} from "../author-rsshub.ts";
import {
  DEFAULT_CONTAINER_FETCH_TIMEOUT_MS,
  RSSHUB_CONTAINER_PORT,
  RSSHUB_CONTAINER_SLEEP_AFTER,
  RSSHUB_INTERNAL_STOP_PATH,
  RSSHUB_KEEP_WARM_HEADER,
  RssHubContainer,
  fetchFromRssHubContainer,
  fetchFromRssHubContainerDetailed,
  stopRssHubContainer,
} from "../rsshub-container.ts";
import worker, { RssHubContainer as ExportedRssHubContainer } from "../index.ts";
import {
  DEFAULT_UPSTREAM_WAIT_MS,
  NYT_AUTHOR_RADAR_RULE,
  createRssHubAdapterServer,
  mergeExtensionRadarRules,
} from "../../containers/rsshub/adapter.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_DIR = path.resolve(__dirname, "../..");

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
        body: null,
        httpMetadata: entry.options?.httpMetadata,
        customMetadata: entry.options?.customMetadata,
        async json() {
          return JSON.parse(
            typeof entry.value === "string"
              ? entry.value
              : new TextDecoder().decode(bytes)
          );
        },
        async text() {
          return typeof entry.value === "string"
            ? entry.value
            : new TextDecoder().decode(bytes);
        },
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      store.set(key, { value, options });
    },
    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) store.delete(k);
    },
  };
}

function createWaitUntilCtx(idName = "rsshub-test-do") {
  const pending = [];
  return {
    id: { toString: () => idName },
    pending,
    waitUntil(promise) {
      pending.push(Promise.resolve(promise));
    },
    async flush() {
      await Promise.all(pending);
    },
  };
}

function createRssHubTestHarness(handler) {
  const doCtx = createWaitUntilCtx("rsshub-primary");
  const container = new RssHubContainer(doCtx, {});
  const containerFetchCalls = [];
  const bindingFetchCalls = [];
  let stopCount = 0;

  container.containerFetch = async (request, port) => {
    const url = new URL(request.url);
    containerFetchCalls.push({
      method: request.method,
      pathname: url.pathname,
      port,
      keepWarmHeaderPresent: request.headers.has(RSSHUB_KEEP_WARM_HEADER),
      accept: request.headers.get("Accept"),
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
          const url = new URL(req.url);
          bindingFetchCalls.push({
            method: req.method,
            pathname: url.pathname,
            keepWarm: req.headers.get(RSSHUB_KEEP_WARM_HEADER),
          });
          return container.fetch(req);
        },
      };
    },
  };

  return {
    doCtx,
    container,
    binding,
    containerFetchCalls,
    bindingFetchCalls,
    getStopCount: () => stopCount,
  };
}

describe("Serverless Run-and-Stop RssHubContainer (Task 1)", () => {
  it("configures port 1200, 60s idle sleepAfter, 24s REQUEST_TIMEOUT, 28s default fetch timeout, 15s adapter wait, and exports from worker entrypoint", () => {
    assert.equal(ExportedRssHubContainer, RssHubContainer);

    const doCtx = createWaitUntilCtx();
    const container = new RssHubContainer(doCtx, {});
    assert.equal(container.defaultPort, 1200);
    assert.equal(container.defaultPort, RSSHUB_CONTAINER_PORT);
    assert.equal(container.sleepAfter, "60s");
    assert.equal(container.sleepAfter, RSSHUB_CONTAINER_SLEEP_AFTER);
    assert.equal(DEFAULT_CONTAINER_FETCH_TIMEOUT_MS, 28_000);
    assert.equal(DEFAULT_UPSTREAM_WAIT_MS, 15_000);
    assert.equal(container.envVars.NODE_ENV, "production");
    assert.equal(container.envVars.PORT, "1200");
    assert.equal(container.envVars.CACHE_TYPE, "memory");
    assert.equal(container.envVars.CACHE_EXPIRE, "300");
    assert.equal(container.envVars.REQUEST_TIMEOUT, "24000");
    assert.equal(container.envVars.DISALLOW_ROBOT, "true");
  });

  it("buffers full streaming response body without triggering immediate stop() so back-to-back retries reuse the warm container", async () => {
    const events = [];
    const doCtx = createWaitUntilCtx();
    const container = new RssHubContainer(doCtx, {});
    let callCount = 0;

    container.containerFetch = async (request, port) => {
      callCount += 1;
      assert.equal(port, 1200);
      assert.equal(request.headers.has(RSSHUB_KEEP_WARM_HEADER), false);
      events.push(`containerFetch:start:${callCount}`);
      const chunks = ["<?xml version=\"1.0\"?>", `<rss><channel><title>Feed ${callCount}</title></channel></rss>`];
      let idx = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (idx < chunks.length) {
            events.push(`stream:chunk:${callCount}:${idx}`);
            controller.enqueue(new TextEncoder().encode(chunks[idx]));
            idx += 1;
          } else {
            events.push(`stream:eof:${callCount}`);
            controller.close();
          }
        },
      });
      return new Response(stream, {
        status: 200,
        headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
      });
    };

    container.stop = async () => {
      events.push("container:stop");
    };

    const resp1 = await container.fetch(
      new Request("http://rsshub.internal/example/feed", { method: "GET" })
    );
    await doCtx.flush();

    assert.equal(resp1.status, 200);
    assert.equal(resp1.headers.get("content-type"), "application/rss+xml; charset=utf-8");
    assert.equal(
      await resp1.text(),
      '<?xml version="1.0"?><rss><channel><title>Feed 1</title></channel></rss>'
    );
    assert.equal(doCtx.pending.length, 0, "Interactive single request must NOT schedule immediate stop()");

    // Immediate back-to-back retry reuses the warm container without hitting a mid-shutdown race.
    const resp2 = await container.fetch(
      new Request("http://rsshub.internal/example/feed", { method: "GET" })
    );
    await doCtx.flush();

    assert.equal(resp2.status, 200);
    assert.equal(
      await resp2.text(),
      '<?xml version="1.0"?><rss><channel><title>Feed 2</title></channel></rss>'
    );
    assert.deepEqual(events, [
      "containerFetch:start:1",
      "stream:chunk:1:0",
      "stream:chunk:1:1",
      "stream:eof:1",
      "containerFetch:start:2",
      "stream:chunk:2:0",
      "stream:chunk:2:1",
      "stream:eof:2",
    ]);
  });

  it("defers stop() when keepWarm: true and shuts down immediately when stopRssHubContainer() is called", async () => {
    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      return new Response(`<rss><channel><title>${url.pathname}</title></channel></rss>`, {
        status: 200,
        headers: { "Content-Type": "application/rss+xml" },
      });
    });

    const env = { RSSHUB_CONTAINER: harness.binding };

    const resp1 = await fetchFromRssHubContainer(env, "/batch/author-1", { keepWarm: true });
    assert.ok(resp1);
    assert.equal(resp1.status, 200);
    assert.match(await resp1.text(), /\/batch\/author-1/);

    const resp2 = await fetchFromRssHubContainer(env, "/batch/author-2", { keepWarm: true });
    assert.ok(resp2);
    assert.equal(resp2.status, 200);
    assert.match(await resp2.text(), /\/batch\/author-2/);

    await harness.doCtx.flush();
    assert.equal(harness.getStopCount(), 0, "keepWarm=true requests must NOT stop container prematurely");
    assert.equal(harness.containerFetchCalls.length, 2);
    assert.equal(
      harness.containerFetchCalls.every((c) => c.keepWarmHeaderPresent === false),
      true,
      "Internal X-RssHub-Keep-Warm header must be stripped before forwarding to RSSHub"
    );

    const stopped = await stopRssHubContainer(env);
    assert.equal(stopped, true);
    assert.equal(harness.getStopCount(), 1, "stopRssHubContainer() must immediately invoke this.stop()");
    assert.equal(
      harness.bindingFetchCalls.at(-1)?.pathname,
      RSSHUB_INTERNAL_STOP_PATH
    );
  });

  it("refuses POST /__internal/stop while a request is active, stays warm on completion, and stops cleanly once idle", async () => {
    const doCtx = createWaitUntilCtx();
    const container = new RssHubContainer(doCtx, {});
    let releaseFirst;
    const firstGate = new Promise((resolve) => {
      releaseFirst = resolve;
    });
    let stopCount = 0;

    container.containerFetch = async () => {
      await firstGate;
      return new Response("<rss/>", { status: 200 });
    };
    container.stop = async () => {
      stopCount += 1;
    };

    const inflightPromise = container.fetch(
      new Request("http://rsshub.internal/slow-route", { method: "GET" })
    );

    const midStopResp = await container.fetch(
      new Request(`http://rsshub.internal${RSSHUB_INTERNAL_STOP_PATH}`, { method: "POST" })
    );
    const midStopJson = await midStopResp.json();
    assert.equal(midStopResp.status, 200);
    assert.equal(midStopJson.stopped, false);
    assert.equal(midStopJson.reason, "active_requests");
    assert.equal(midStopJson.active_requests, 1);
    assert.equal(stopCount, 0);

    releaseFirst();
    const finishedResp = await inflightPromise;
    await doCtx.flush();

    assert.equal(finishedResp.status, 200);
    assert.equal(await finishedResp.text(), "<rss/>");
    assert.equal(stopCount, 0, "Completing a single request must leave container warm until sleepAfter or explicit stop");

    const idleStopResp = await container.fetch(
      new Request(`http://rsshub.internal${RSSHUB_INTERNAL_STOP_PATH}`, { method: "POST" })
    );
    const idleStopJson = await idleStopResp.json();
    assert.equal(idleStopResp.status, 200);
    assert.equal(idleStopJson.stopped, true);
    assert.equal(idleStopJson.active_requests, 0);
    assert.equal(stopCount, 1);
  });

  it("distinguishes timeout from general unavailability in fetchFromRssHubContainerDetailed while preserving null fallback in fetchFromRssHubContainer", async () => {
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
    const slowEnv = { RSSHUB_CONTAINER: slowHarness.binding };

    const detailedTimeout = await fetchFromRssHubContainerDetailed(slowEnv, "/sspai/index", {
      timeoutMs: 25,
    });
    assert.deepEqual(detailedTimeout, { ok: false, reason: "timeout" });
    assert.equal(slowHarness.getStopCount(), 0, "Timed-out request must not trigger immediate container stop");

    const legacyTimeout = await fetchFromRssHubContainer(slowEnv, "/sspai/index", {
      timeoutMs: 25,
    });
    assert.equal(legacyTimeout, null);

    const brokenHarness = createRssHubTestHarness(async () => {
      throw new Error("container proxy failed");
    });
    const brokenEnv = { RSSHUB_CONTAINER: brokenHarness.binding };
    const detailedUnavailable = await fetchFromRssHubContainerDetailed(brokenEnv, "/sspai/index");
    assert.deepEqual(detailedUnavailable, { ok: false, reason: "unavailable" });
    assert.equal(await fetchFromRssHubContainer(brokenEnv, "/sspai/index"), null);
  });

  it("avoids waking RssHubContainer on unmatched domain when Radar rules hit R2 cache", async () => {
    const bucket = createMemoryR2();
    const radarRules = {
      "example-journal.org": {
        _name: "Example Journal",
        ".": [
          {
            title: "Author Feed",
            source: ["/profile/:slug", "/profile/:slug/*"],
            target: "/example-journal/author/:slug",
          },
        ],
      },
    };
    await bucket.put(
      RADAR_CACHE_R2_KEY,
      JSON.stringify({
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: radarRules,
      })
    );

    const harness = createRssHubTestHarness(async () => {
      throw new Error("RssHubContainer MUST NOT be woken for unmatched domain on warm R2 Radar cache");
    });

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const res = await discoverAuthorViaLayer1(
        {
          domain: "unmatched-site.example",
          authorName: "Alex Rivera",
          isPersonalSite: false,
          profileUrl: "https://unmatched-site.example/writers/alex-rivera",
        },
        {
          RSSHUB_BASE_URL: "",
          RSSHUB_CONTAINER: harness.binding,
          CONTENT_BUCKET: bucket,
        }
      );

      assert.equal(res.layer, "none");
      assert.equal(harness.bindingFetchCalls.length, 0, "Zero calls to RSSHUB_CONTAINER binding");
      assert.equal(harness.containerFetchCalls.length, 0, "Container must never wake");
      assert.equal(harness.getStopCount(), 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("routes Layer 1 via RSSHUB_CONTAINER when RSSHUB_BASE_URL is empty, caches Radar rules in R2, and stays warm within sleepAfter", async () => {
    const radarRules = {
      "example-journal.org": {
        _name: "Example Journal",
        ".": [
          {
            title: "Author Feed",
            source: ["/profile/:slug", "/profile/:slug/*"],
            target: "/example-journal/author/:slug",
          },
        ],
      },
    };

    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/api/radar/rules") {
        return Response.json(radarRules);
      }
      if (url.pathname === "/example-journal/author/oliver-bullough") {
        return new Response(
          `<?xml version="1.0" encoding="UTF-8"?>
          <rss version="2.0">
            <channel>
              <title>Oliver Bullough</title>
              <description>Investigative author covering finance and kleptocracy.</description>
              <image><url>https://cdn.example-journal.org/oliver-portrait.jpg</url></image>
              <item><title>Dispatch 1</title><link>https://example-journal.org/d1</link></item>
              <item><title>Dispatch 2</title><link>https://example-journal.org/d2</link></item>
              <item><title>Dispatch 3</title><link>https://example-journal.org/d3</link></item>
            </channel>
          </rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml; charset=utf-8" } }
        );
      }
      return new Response("Not Found", { status: 404 });
    });

    const bucket = createMemoryR2();
    const env = {
      RSSHUB_BASE_URL: "",
      RSSHUB_CONTAINER: harness.binding,
      CONTENT_BUCKET: bucket,
    };

    assert.equal(resolveRssHubTransport(env).kind, "container");

    // 1. Cold R2 Radar cache + matched route:
    //    loads /api/radar/rules, then fetches matched route without stopping immediately.
    const firstRes = await discoverAuthorViaLayer1(
      {
        domain: "example-journal.org",
        authorName: "Oliver Bullough",
        isPersonalSite: false,
        profileUrl: "https://www.example-journal.org/profile/oliver-bullough",
      },
      env
    );
    await harness.doCtx.flush();

    assert.equal(firstRes.layer, "rsshub");
    assert.equal(firstRes.rsshubRoute, "/example-journal/author/oliver-bullough");
    assert.equal(firstRes.feedUrl, null, "Internal container route must not emit unfetchable pseudo-URL as feedUrl");
    assert.equal(firstRes.articles.length, 3);
    assert.equal(firstRes.avatarUrl, "https://cdn.example-journal.org/oliver-portrait.jpg");
    assert.ok(bucket.store.has(RADAR_CACHE_R2_KEY), "Radar rules must be persisted in R2");
    assert.deepEqual(
      harness.containerFetchCalls.map((c) => c.pathname),
      ["/api/radar/rules", "/example-journal/author/oliver-bullough"]
    );
    assert.equal(harness.getStopCount(), 0, "Interactive matched feed must rely on sleepAfter instead of stopping immediately");

    // 2. Warm R2 Radar cache + matched route: skips /api/radar/rules completely and reuses warm container.
    const secondRes = await discoverAuthorViaLayer1(
      {
        domain: "example-journal.org",
        authorName: "Oliver Bullough",
        isPersonalSite: false,
        profileUrl: "https://www.example-journal.org/profile/oliver-bullough",
      },
      env
    );
    await harness.doCtx.flush();

    assert.equal(secondRes.layer, "rsshub");
    assert.equal(secondRes.articles.length, 3);
    assert.deepEqual(
      harness.containerFetchCalls.map((c) => c.pathname),
      [
        "/api/radar/rules",
        "/example-journal/author/oliver-bullough",
        "/example-journal/author/oliver-bullough",
      ]
    );
    assert.equal(harness.getStopCount(), 0);

    // 3. Warm R2 Radar cache via loadRssHubRadarRules directly does not touch container
    const cachedRules = await loadRssHubRadarRules(env);
    assert.ok(cachedRules);
    assert.equal(harness.containerFetchCalls.length, 3);
  });

  it("stops container immediately when cold Radar cache populates but domain does not match any route", async () => {
    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/api/radar/rules") {
        return Response.json({
          "other-domain.org": {
            ".": [{ source: ["/author/:id"], target: "/other/author/:id" }],
          },
        });
      }
      return new Response("Not Found", { status: 404 });
    });

    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });
      const res = await discoverAuthorViaLayer1(
        {
          domain: "no-match-cold.example",
          authorName: "Sam Lee",
          isPersonalSite: false,
          profileUrl: "https://no-match-cold.example/writers/sam-lee",
        },
        {
          RSSHUB_BASE_URL: "",
          RSSHUB_CONTAINER: harness.binding,
          CONTENT_BUCKET: bucket,
        }
      );
      await harness.doCtx.flush();

      assert.equal(res.layer, "none");
      assert.deepEqual(
        harness.containerFetchCalls.map((c) => c.pathname),
        ["/api/radar/rules"]
      );
      assert.equal(harness.getStopCount(), 1, "Must stop immediately after cold Radar fetch yields no match");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("prioritizes HTTP RSSHUB_BASE_URL over RSSHUB_CONTAINER when both are configured", async () => {
    const harness = createRssHubTestHarness(async () => {
      throw new Error("RSSHUB_CONTAINER should not be called when RSSHUB_BASE_URL is configured");
    });

    const env = {
      RSSHUB_BASE_URL: "https://rsshub.custom.internal",
      RSSHUB_CONTAINER: harness.binding,
      CONTENT_BUCKET: createMemoryR2(),
    };
    const transport = resolveRssHubTransport(env);
    assert.equal(transport.kind, "http");
    assert.equal(transport.baseUrl, "https://rsshub.custom.internal");

    const originalFetch = globalThis.fetch;
    const httpCalls = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        httpCalls.push(url);
        if (url === "https://rsshub.custom.internal/api/radar/rules") {
          return Response.json({});
        }
        if (url === "https://rsshub.custom.internal/twitter/user/paulg") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel>
              <title>Paul Graham</title>
              <item><title>Founder Mode</title><link>https://x.com/paulg/status/1</link></item>
            </channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await discoverAuthorViaLayer1(
        {
          domain: "x.com",
          authorName: "Paul Graham",
          handle: "paulg",
          isPersonalSite: false,
        },
        env
      );
      assert.equal(res.layer, "rsshub");
      assert.equal(res.feedUrl, null);
      assert.equal(harness.bindingFetchCalls.length, 0);
      assert.ok(httpCalls.includes("https://rsshub.custom.internal/twitter/user/paulg"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("worker.queue() keeps RssHubContainer warm during author_enrich batch and calls clean stop in finally", async () => {
    const bucket = createMemoryR2();
    const radarRules = {
      "batch-journal.example": {
        ".": [
          {
            title: "Author Feed",
            source: ["/profile/:slug"],
            target: "/batch-journal/author/:slug",
          },
        ],
      },
    };
    await bucket.put(
      RADAR_CACHE_R2_KEY,
      JSON.stringify({
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: radarRules,
      })
    );

    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/batch-journal/author/dana-cho") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel>
            <title>Dana Cho</title>
            <description>Essays on industrial design.</description>
            <item><title>Essay 1</title><link>https://batch-journal.example/e1</link></item>
            <item><title>Essay 2</title><link>https://batch-journal.example/e2</link></item>
            <item><title>Essay 3</title><link>https://batch-journal.example/e3</link></item>
          </channel></rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      return new Response("Not Found", { status: 404 });
    });

    const originalFetch = globalThis.fetch;
    const acked = [];
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://batch-journal.example/articles/design-systems") {
          return new Response(
            `<!doctype html><html><head>
              <script type="application/ld+json">${JSON.stringify({
                "@context": "https://schema.org",
                "@type": "NewsArticle",
                author: {
                  "@type": "Person",
                  name: "Dana Cho",
                  url: "https://batch-journal.example/profile/dana-cho",
                },
                publisher: { "@type": "NewsMediaOrganization", name: "Batch Journal" },
              })}</script>
            </head><body><article>Long article body.</article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const queueCtx = createWaitUntilCtx("queue-ctx");
      const batch = {
        queue: "readerpod-import-jobs",
        messages: [
          {
            id: "msg-author-1",
            timestamp: new Date(),
            attempts: 1,
            body: {
              kind: "author_enrich",
              domain: "batch-journal.example",
              authorName: "Dana Cho",
              articleUrl: "https://batch-journal.example/articles/design-systems",
              trigger: "manual_enrich",
              forceRefresh: true,
              idempotencyKey: "test-batch-dana-cho",
              enqueuedAt: new Date().toISOString(),
            },
            ack() {
              acked.push("msg-author-1");
            },
            retry() {
              throw new Error("Unexpected retry");
            },
          },
        ],
        ackAll() {},
        retryAll() {},
      };

      await worker.queue(
        batch,
        {
          CONTENT_BUCKET: bucket,
          RSSHUB_BASE_URL: "",
          RSSHUB_CONTAINER: harness.binding,
        },
        queueCtx
      );
      await queueCtx.flush();
      await harness.doCtx.flush();

      assert.deepEqual(acked, ["msg-author-1"]);
      const routeCalls = harness.bindingFetchCalls.filter(
        (c) => c.pathname === "/batch-journal/author/dana-cho"
      );
      assert.equal(routeCalls.length, 1);
      assert.equal(
        routeCalls[0].keepWarm,
        "1",
        "queue() batch should pass X-RssHub-Keep-Warm: 1 during batch processing"
      );
      assert.equal(
        harness.bindingFetchCalls.at(-1)?.pathname,
        RSSHUB_INTERNAL_STOP_PATH,
        "queue() must issue POST /__internal/stop cleanly at batch end"
      );
      assert.equal(harness.getStopCount(), 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });


  it("merges the container-level NYT author feed extension into Radar rules", () => {
    const merged = mergeExtensionRadarRules({
      "nytimes.com": {
        www: [{ title: "Existing", source: ["/existing"], target: "/nytimes/existing" }],
      },
    });
    assert.deepEqual(merged["nytimes.com"].www.at(-1), {
      title: "New York Times author",
      source: ["/by/:byline"],
      target: "/nytimes/author/:byline",
    });

    const mergedAgain = mergeExtensionRadarRules(merged);
    assert.equal(
      mergedAgain["nytimes.com"].www.filter((rule) => rule.target === NYT_AUTHOR_RADAR_RULE.target).length,
      1,
      "adapter rule merge must be idempotent"
    );
    assert.equal(RADAR_CACHE_R2_KEY, "authors/rsshub-radar-rules/v2.json");
  });

  it("proxies validated NYT author slugs to the first-party feed and rejects invalid slugs", async () => {
    const server = createRssHubAdapterServer();
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const address = server.address();
    const port = typeof address === "object" && address ? address.port : 0;
    const originalFetch = globalThis.fetch;
    const upstreamFeedCalls = [];
    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("http://127.0.0.1:")) return originalFetch(input, init);
        upstreamFeedCalls.push(url);
        if (url === "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/sven-beckert/rss.xml") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0"><channel><title>NYT &gt; Sven Beckert</title></channel></rss>`,
            { status: 200, headers: { "content-type": "application/rss+xml" } }
          );
        }
        return new Response("not found", { status: 404 });
      };

      const feedResp = await originalFetch(`http://127.0.0.1:${port}/nytimes/author/sven-beckert`);
      assert.equal(feedResp.status, 200);
      assert.match(await feedResp.text(), /Sven Beckert/);
      assert.deepEqual(upstreamFeedCalls, [
        "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/by/sven-beckert/rss.xml",
      ]);

      const invalidResp = await originalFetch(`http://127.0.0.1:${port}/nytimes/author/Sven%20Beckert`);
      assert.equal(invalidResp.status, 404);
    } finally {
      globalThis.fetch = originalFetch;
      await new Promise((resolve) => server.close(resolve));
    }
  });

  it("waits for cold-start upstream and merges gzip-compressed Radar rules at proxy level", async () => {
    const upstream = http.createServer((req, res) => {
      assert.equal(req.url, "/api/radar/rules");
      assert.equal(req.headers["accept-encoding"], "identity");
      const body = zlib.gzipSync(
        Buffer.from(
          JSON.stringify({
            "example.com": {
              www: [{ title: "Existing", source: ["/author/:id"], target: "/example/author/:id" }],
            },
          })
        )
      );
      res.writeHead(200, {
        "content-type": "application/json",
        "content-encoding": "gzip",
        "content-length": body.length,
      });
      res.end(body);
    });

    const adapter = createRssHubAdapterServer();
    await new Promise((resolve) => adapter.listen(0, "127.0.0.1", resolve));
    const adapterAddress = adapter.address();
    const adapterPort = typeof adapterAddress === "object" && adapterAddress ? adapterAddress.port : 0;

    const requestPromise = fetch(`http://127.0.0.1:${adapterPort}/api/radar/rules`);
    await new Promise((resolve) => setTimeout(resolve, 100));
    await new Promise((resolve) => upstream.listen(1201, "127.0.0.1", resolve));

    try {
      const response = await requestPromise;
      assert.equal(response.status, 200);
      const payload = await response.json();
      assert.deepEqual(payload["nytimes.com"].www.at(-1), {
        title: "New York Times author",
        source: ["/by/:byline"],
        target: "/nytimes/author/:byline",
      });
    } finally {
      await Promise.all([
        new Promise((resolve) => adapter.close(resolve)),
        new Promise((resolve) => upstream.close(resolve)),
      ]);
    }
  });

  it("validates Dockerfile, wrangler.jsonc v2 migration, and zero hardcoded editorial domains (AGENTS.md D9)", () => {
    const dockerfile = fs.readFileSync(
      path.join(INFRA_DIR, "containers/rsshub/Dockerfile"),
      "utf8"
    );
    assert.match(dockerfile, /^FROM diygod\/rsshub:latest/m);
    assert.match(dockerfile, /EXPOSE 1200/);
    for (const token of [
      "NODE_ENV=production",
      "PORT=1200",
      "CACHE_TYPE=memory",
      "CACHE_EXPIRE=300",
      "REQUEST_TIMEOUT=12000",
      "DISALLOW_ROBOT=true",
    ]) {
      assert.ok(dockerfile.includes(token), `Dockerfile must configure ${token}`);
    }

    const wrangler = JSON.parse(
      fs.readFileSync(path.join(INFRA_DIR, "wrangler.jsonc"), "utf8")
    );
    const djangoContainer = wrangler.containers.find(
      (c) => c.class_name === "DjangoBackendContainer"
    );
    assert.ok(djangoContainer, "DjangoBackendContainer must remain intact");
    assert.equal(djangoContainer.max_instances, 4);

    const rsshubContainer = wrangler.containers.find(
      (c) => c.class_name === "RssHubContainer"
    );
    const { image, ...rsshubSettings } = rsshubContainer;
    const [repository, digest] = image.split("@");
    assert.equal(repository, `registry.cloudflare.com/${wrangler.vars.CF_ACCOUNT_ID}/readerpod-edge-gateway-rsshubcontainer`);
    assert.match(digest, /^sha256:[a-f0-9]{64}$/);
    assert.deepEqual(rsshubSettings, {
      class_name: "RssHubContainer",
      max_instances: 2,
      rollout_step_percentage: 100,
      rollout_active_grace_period: 0,
    });

    const rsshubBinding = wrangler.durable_objects.bindings.find(
      (b) => b.name === "RSSHUB_CONTAINER"
    );
    assert.deepEqual(rsshubBinding, {
      name: "RSSHUB_CONTAINER",
      class_name: "RssHubContainer",
    });

    const v2Migration = wrangler.migrations.find((m) => m.tag === "v2");
    assert.deepEqual(v2Migration, {
      tag: "v2",
      new_sqlite_classes: ["RssHubContainer"],
    });

    const containerSrc = fs.readFileSync(
      path.join(INFRA_DIR, "workers/rsshub-container.ts"),
      "utf8"
    );
    const bannedEditorialDomains = [
      '"theguardian.com"',
      '"nytimes.com"',
      '"theatlantic.com"',
      '"newyorker.com"',
      '"economist.com"',
    ];
    for (const banned of bannedEditorialDomains) {
      assert.equal(
        containerSrc.includes(banned),
        false,
        `rsshub-container.ts must not hardcode editorial domain ${banned}`
      );
    }
  });

  it("skips container-unsupported social routes on RSSHUB_CONTAINER while keeping publisher routes", async () => {
    const bucket = createMemoryR2();
    const radarRules = {
      "x.com": {
        ".": [
          {
            title: "Twitter Spaces",
            source: ["/:user"],
            target: "/twitter/spaces/:user",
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
      "journal-social.example": {
        ".": [
          {
            title: "Author Feed",
            source: ["/writers/:slug"],
            target: "/journal-social/author/:slug",
          },
        ],
      },
    };
    await bucket.put(
      RADAR_CACHE_R2_KEY,
      JSON.stringify({
        base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
        cached_at: Date.now(),
        rules: radarRules,
      })
    );

    const harness = createRssHubTestHarness(async (request) => {
      const url = new URL(request.url);
      if (url.pathname === "/journal-social/author/morgan-lin") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel>
            <title>Morgan Lin</title>
            <item><title>Shipping Fast</title><link>https://journal-social.example/shipping-fast</link></item>
          </channel></rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      return new Response("Cookie auth required", { status: 503 });
    });

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("Not Found", { status: 404 });

      const res = await discoverAuthorViaLayer1(
        {
          domain: "journal-social.example",
          authorName: "Morgan Lin",
          handle: "morganlin",
          isPersonalSite: false,
          profileUrl: "https://journal-social.example/writers/morgan-lin",
          sameAs: [
            "https://x.com/morganlin",
            "https://www.facebook.com/morganlinpage",
          ],
        },
        {
          RSSHUB_BASE_URL: "",
          RSSHUB_CONTAINER: harness.binding,
          CONTENT_BUCKET: bucket,
        }
      );
      await harness.doCtx.flush();

      assert.equal(res.layer, "rsshub");
      assert.equal(res.rsshubRoute, "/journal-social/author/morgan-lin");
      const probedPaths = harness.containerFetchCalls.map((c) => c.pathname);
      assert.deepEqual(probedPaths, ["/journal-social/author/morgan-lin"]);
      assert.equal(
        probedPaths.some((p) => p.startsWith("/twitter/") || p.startsWith("/facebook/")),
        false,
        "RssHubContainer must skip /twitter/* and /facebook/* social routes that require auth cookies"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("aligns feed timeout above 24s REQUEST_TIMEOUT and handles container proxy aborts without unhandled throws", async () => {
    const doCtx = createWaitUntilCtx();
    const container = new RssHubContainer(doCtx, {});
    assert.ok(
      CONTAINER_FEED_FETCH_TIMEOUT_MS > Number(container.envVars.REQUEST_TIMEOUT),
      "Worker feed fetch timeout must exceed RSSHub REQUEST_TIMEOUT (24s) so upstream timeouts return cleanly"
    );
    assert.ok(
      CONTAINER_FEED_FETCH_TIMEOUT_MS < DEFAULT_CONTAINER_FETCH_TIMEOUT_MS,
      "Worker feed fetch timeout must fit within DEFAULT_CONTAINER_FETCH_TIMEOUT_MS (28s)"
    );

    let containerFetchCalls = 0;
    container.containerFetch = async () => {
      containerFetchCalls += 1;
      throw new DOMException("The operation was aborted", "AbortError");
    };

    const abortedController = new AbortController();
    abortedController.abort();
    const preAbortedResp = await container.fetch(
      new Request("http://rsshub.internal/youtube/user/%40BradFeld", {
        method: "GET",
        signal: abortedController.signal,
      })
    );
    assert.equal(preAbortedResp.status, 504);
    assert.equal(containerFetchCalls, 0, "Pre-aborted requests must not wake or call containerFetch");

    const proxyAbortResp = await container.fetch(
      new Request("http://rsshub.internal/youtube/user/%40BradFeld", { method: "GET" })
    );
    assert.equal(proxyAbortResp.status, 504);
    const proxyAbortJson = await proxyAbortResp.json();
    assert.equal(proxyAbortJson.code, "RSSHUB_CONTAINER_TIMEOUT");
  });
});
