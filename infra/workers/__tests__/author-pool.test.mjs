import { test } from "node:test";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import {
  AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS,
  replayDjangoAuthorSync,
  scheduleDjangoAuthorSync,
} from "../author-registry.ts";
import { handleAuthorEnrichQueue } from "../authors.ts";
import {
  DJANGO_ALL_CONTAINER_INSTANCES,
  DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE,
  DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE,
  DJANGO_PRIMARY_CONTAINER_INSTANCE,
  bufferContainerProxyResponse,
  drainContainerResponseBody,
  selectAuthorSyncContainerInstance,
} from "../django-container.ts";

test("bulk author writes use a separate Django container from user requests and health checks in production and pin to primary in staging", () => {
  assert.equal(selectAuthorSyncContainerInstance(), DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE);
  assert.equal(
    selectAuthorSyncContainerInstance({ READERPOD_ENVIRONMENT: "production" }),
    DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE
  );
  assert.equal(
    selectAuthorSyncContainerInstance({ READERPOD_ENVIRONMENT: "staging" }),
    DJANGO_PRIMARY_CONTAINER_INSTANCE
  );
  assert.notEqual(DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE, DJANGO_PRIMARY_CONTAINER_INSTANCE);
  assert.ok(DJANGO_ALL_CONTAINER_INSTANCES.includes(DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE));

  const registry = readFileSync(new URL("../author-registry.ts", import.meta.url), "utf8");
  const sync = registry.slice(
    registry.indexOf("export function scheduleDjangoAuthorSync"),
    registry.indexOf("async function enrichDedupKey")
  );
  assert.match(sync, /selectAuthorSyncContainerInstance\(env\)/);
  assert.match(sync, /fetchDjangoWithCapacityFallback\(/);
  assert.doesNotMatch(sync, /getContainer\(.*"primary"/);
});

test("bulk author sync falls back from author-sync to replica-1 on container capacity 500/503 without touching primary", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = {
    author_id: id,
    domain: "example.com",
    display_name: "A Writer",
    normalized_name: "a writer",
    articles: [],
    article_count: 0,
    same_as: [],
    is_personal_site: false,
    schema_version: 2,
    updated_at: "2026-12-22T14:25:00.000Z",
    enrichment_status: "partial",
  };

  for (const [status, body] of [
    [
      500,
      "Failed to start container: Maximum number of running container instances exceeded. Try again later, or try configuring a higher value for max_instances",
    ],
    [503, "There is no Container instance available at this time."],
  ]) {
    const calledInstances = [];
    const receipts = [];
    const env = {
      CONTENT_BUCKET: {
        get: async (key) => (key.startsWith("authors/by-id/") ? { json: async () => record } : null),
        put: async (key) => receipts.push(key),
      },
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              calledInstances.push(name);
              const payload = await req.json();
              assert.equal(payload.author_id, id);
              if (name === "author-sync") {
                return new Response(body, { status });
              }
              return Response.json({ article_count: 0 });
            },
          };
        },
      },
    };

    const result = await replayDjangoAuthorSync(env, id);
    assert.equal(result, "synced");
    assert.deepEqual(calledInstances, ["author-sync", "replica-1"]);
    assert.equal(receipts.length, 1);
  }
});

test("bulk author sync pins directly to primary in staging (max_instances: 1)", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = {
    author_id: id,
    domain: "example.com",
    display_name: "A Writer",
    normalized_name: "a writer",
    articles: [],
    article_count: 0,
    same_as: [],
    is_personal_site: false,
    schema_version: 2,
    updated_at: "2026-12-22T14:25:00.000Z",
    enrichment_status: "partial",
  };
  const calledInstances = [];
  let task;
  scheduleDjangoAuthorSync(
    {
      READERPOD_ENVIRONMENT: "staging",
      CONTENT_BUCKET: { get: async () => null, put: async () => {} },
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              calledInstances.push(name);
              await req.json();
              return Response.json({ article_count: 0 });
            },
          };
        },
      },
    },
    record,
    { ctx: { waitUntil(t) { task = t; } } }
  );
  await task;
  assert.deepEqual(calledInstances, ["primary"]);
});

test("bulk author sync attaches an AbortSignal timeout on DJANGO_BACKEND container fetch", async () => {
  const id = "d7a89c2e-5f44-4d30-9f5c-112233445566";
  const record = {
    author_id: id,
    domain: "example.com",
    display_name: "Signal Writer",
    normalized_name: "signal writer",
    articles: [],
    article_count: 0,
    same_as: [],
    is_personal_site: false,
    schema_version: 2,
    updated_at: "2026-12-24T07:00:00.000Z",
    enrichment_status: "partial",
  };
  let seenSignal;
  await scheduleDjangoAuthorSync(
    {
      READERPOD_ENVIRONMENT: "production",
      CONTENT_BUCKET: { get: async () => null, put: async () => {} },
      DJANGO_BACKEND: {
        __getContainer() {
          return {
            async fetch(req) {
              seenSignal = req.signal;
              await req.json();
              return Response.json({ article_count: 0 });
            },
          };
        },
      },
    },
    record
  );
  assert.ok(seenSignal instanceof AbortSignal, "container fetch must carry an AbortSignal timeout");
  assert.equal(seenSignal.aborted, false);
});

test("handleAuthorEnrichQueue awaits waitUntil Django sync fetches before resolving", async () => {
  const r2Store = new Map();
  let etagCounter = 1;
  const r2 = {
    async get(key) {
      const entry = r2Store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        async json() {
          return JSON.parse(entry.value);
        },
        async text() {
          return entry.value;
        },
      };
    },
    async put(key, value) {
      const str = typeof value === "string" ? value : JSON.stringify(value);
      const etag = `etag-${etagCounter++}`;
      r2Store.set(key, { value: str, etag });
      return { key, etag };
    },
    async delete(key) {
      r2Store.delete(key);
    },
  };

  const timeline = [];
  const originalFetch = globalThis.fetch;
  try {
    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      if (url === "https://sync-test.example/articles/one") {
        return new Response(
          `<!doctype html><html><head>
            <script type="application/ld+json">${JSON.stringify({
              "@context": "https://schema.org",
              "@type": "Article",
              author: { "@type": "Person", name: "Pat Queue", url: "https://sync-test.example/pat" },
            })}</script>
          </head><body><article>Body</article></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html" } }
        );
      }
      if (url === "https://sync-test.example/feed" || url === "https://sync-test.example/pat/feed") {
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel>
            <title>Pat Queue</title>
            <item><title>Essay One</title><link>https://sync-test.example/articles/one</link></item>
          </channel></rss>`,
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      return new Response("Not Found", { status: 404 });
    };

    const acked = [];
    const waitUntilPromises = [];
    const msg = {
      id: "msg-sync-await-1",
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "author_enrich",
        domain: "sync-test.example",
        authorName: "Pat Queue",
        articleUrl: "https://sync-test.example/articles/one",
        profileUrl: "https://sync-test.example/pat",
        trigger: "manual_enrich",
        forceRefresh: true,
        idempotencyKey: "msg-sync-await-1",
        enqueuedAt: new Date().toISOString(),
      },
      ack() {
        timeline.push("acked");
        acked.push("msg-sync-await-1");
      },
      retry() {
        throw new Error("Unexpected retry");
      },
    };

    const summary = await handleAuthorEnrichQueue(
      [msg],
      {
        READERPOD_ENVIRONMENT: "production",
        CONTENT_BUCKET: r2,
        DJANGO_BACKEND: {
          __getContainer(name) {
            return {
              async fetch(req) {
                await new Promise((r) => setTimeout(r, 40));
                await req.json();
                timeline.push(`django-sync:${name}`);
                return Response.json({ article_count: 1 });
              },
            };
          },
        },
      },
      {
        waitUntil(p) {
          waitUntilPromises.push(Promise.resolve(p));
        },
      }
    );

    assert.equal(summary.succeeded, 1);
    assert.deepEqual(acked, ["msg-sync-await-1"]);
    const syncIdx = timeline.indexOf("django-sync:author-sync");
    const ackIdx = timeline.indexOf("acked");
    assert.ok(syncIdx !== -1, "Django sync must finish before handleAuthorEnrichQueue resolves");
    assert.ok(syncIdx < ackIdx, "Django sync should finish before message ack returns from handler");
    assert.ok(waitUntilPromises.length > 0);
    await Promise.all(waitUntilPromises);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("queue batch wall-clock deadline reserves headroom under 15m limit and drains container responses without canceling streams", async () => {
  assert.ok(
    AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS <= 11 * 60 * 1000,
    "Queue batch wall-clock ceiling must leave multi-minute headroom below Cloudflare's 15m hard kill"
  );

  const workerIndex = readFileSync(new URL("../index.ts", import.meta.url), "utf8");
  assert.match(workerIndex, /Date\.now\(\)\s*\+\s*AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS/);
  assert.match(workerIndex, /bufferContainerProxyResponse\(upstream,\s*\{\s*preserveStreaming:\s*true\s*\}\)/);

  const sync = readFileSync(new URL("../author-registry.ts", import.meta.url), "utf8");
  assert.match(sync, /await drainContainerResponseBody\(response\)/);

  // Buffered JSON responses must finish reading inside bufferContainerProxyResponse while SSE stays streaming.
  let canceledJson = false;
  const jsonStream = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(JSON.stringify({ ok: true })));
      controller.close();
    },
    cancel() {
      canceledJson = true;
    },
  });
  const buffered = await bufferContainerProxyResponse(
    new Response(jsonStream, {
      status: 200,
      headers: { "Content-Type": "application/json", "Transfer-Encoding": "chunked" },
    }),
    { preserveStreaming: true }
  );
  assert.equal(canceledJson, false);
  assert.equal(buffered.headers.has("transfer-encoding"), false);
  assert.deepEqual(await buffered.json(), { ok: true });

  const sseStream = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode("data: ping\n\n"));
      controller.close();
    },
  });
  const rawSse = new Response(sseStream, {
    status: 200,
    headers: { "Content-Type": "text/event-stream" },
  });
  const preservedSse = await bufferContainerProxyResponse(rawSse, { preserveStreaming: true });
  assert.equal(preservedSse, rawSse, "Streaming SSE responses must not be buffered");

  let canceledDrain = false;
  const drainStream = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode('{"synced":true}'));
      controller.close();
    },
    cancel() {
      canceledDrain = true;
    },
  });
  const drainResp = new Response(drainStream, { status: 200 });
  await drainContainerResponseBody(drainResp);
  assert.equal(canceledDrain, false, "drainContainerResponseBody must read to EOF instead of canceling the stream");
  assert.equal(drainResp.bodyUsed, true);
});
