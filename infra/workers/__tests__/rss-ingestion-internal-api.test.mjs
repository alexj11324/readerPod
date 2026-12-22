import assert from "node:assert/strict";
import test from "node:test";
import worker from "../index.ts";

import {
  DJANGO_CONTAINER_STEP_TIMEOUT,
  IMPORT_JOBS_QUEUE_NAME,
  RssIngestionWorkflow,
  handleIngestionQueue,
} from "../../workflows/rss-ingestion";

function jsonResponse(payload, status = 200) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

test("legacy import-job queue messages use the backend worker-secret contract", async () => {
  const originalFetch = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    return jsonResponse({ job_id: "job-1", status: "completed", deduplicated: false });
  };

  try {
    let acked = 0;
    const env = {
      BACKEND_ORIGIN: "https://backend.example.test",
      WORKER_SHARED_SECRET: "worker-secret-test",
      INGESTION_DLQ: { send: async () => undefined },
    };
    await handleIngestionQueue(
      {
        queue: IMPORT_JOBS_QUEUE_NAME,
        messages: [
          {
            id: "msg-1",
            attempts: 1,
            body: {
              kind: "import_job",
              jobId: "job-1",
              url: "https://example.org/article",
              userId: "user-1",
              sourceType: "web",
              idempotencyKey: "rss-import:test",
              enqueuedAt: "2026-12-10T00:00:00.000Z",
            },
            ack: () => { acked += 1; },
            retry: () => { throw new Error("unexpected retry"); },
          },
        ],
      },
      env,
      {}
    );

    assert.equal(acked, 1);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, "https://backend.example.test/v1/internal/imports/process");
    const headers = new Headers(calls[0].init.headers);
    assert.equal(headers.get("X-Worker-Secret"), "worker-secret-test");
    assert.equal(headers.get("X-ReaderPod-Worker-Secret"), null);
    assert.deepEqual(JSON.parse(calls[0].init.body), {
      job_id: "job-1",
      url: "https://example.org/article",
      user_id: "user-1",
      source_type: "web",
      idempotency_key: "rss-import:test",
    });
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("#166: mixed RSS import deliveries retry only active leases and preserve each job on replay", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    return new Response(
      `<!doctype html><html><head><title>Fixture ${url}</title></head><body><article><h1>Fixture</h1><p>${"Offline deterministic paragraph content for lease replay test. ".repeat(12)}</p></article></body></html>`,
      { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
    );
  };
  const jobs = [0, 1, 2].map(i => ({
    kind: "import_job", jobId: "job-" + i, url: "https://example.org/" + i,
    userId: "owner-" + i, sourceType: "web", idempotencyKey: "rss-import:f:job-" + i,
  }));
  try {
    for (let mask = 1; mask < 2 ** jobs.length - 1; mask++) {
      const pending = jobs.filter((_, i) => mask & (1 << i));
      const leased = new Set(pending.map(job => job.jobId));
      const requests = [];
      const env = {
        IMPORT_QUEUE: {}, RSS_QUEUE: {}, WORKER_SHARED_SECRET: "test-only",
        INGESTION_DLQ: { send: async () => assert.fail("an active lease is retryable") },
        DJANGO_BACKEND: { async __fetch(request) {
          const body = await request.json();
          requests.push([body.job_id, body.url, body.user_id, body.idempotency_key, request.headers.get("Idempotency-Key")]);
          if (leased.delete(body.job_id)) {
            return jsonResponse({ code: "import_processing_in_progress" }, 503);
          }
          return jsonResponse({ job_id: body.job_id, status: "completed", deduplicated: true });
        } },
      };
      for (const [attempts, batch] of [[1, jobs], [2, pending]]) {
        const messages = batch.map(job => ({
          body: { ...job }, id: job.jobId + "-" + attempts, attempts, events: [],
          ack() { this.events.push("ack"); },
          retry() { this.events.push("retry"); },
        }));
        await worker.queue({ queue: IMPORT_JOBS_QUEUE_NAME, messages }, env, {});
        for (const [i, message] of messages.entries()) {
          const retry = attempts === 1 && pending.includes(batch[i]);
          assert.deepEqual(message.events, [retry ? "retry" : "ack"], message.id);
        }
      }
      assert.deepEqual(requests.sort(), [...jobs, ...pending].map(job =>
        [job.jobId, job.url, job.userId, job.idempotencyKey, job.idempotencyKey]).sort());
    }
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("due-feed workflow consumes the snake_case internal API contract", async () => {
  const originalFetch = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    if (url.endsWith("/v1/internal/feeds/due")) {
      return jsonResponse({
        feeds: [
          {
            id: "feed-1",
            canonical_feed_url: "https://example.org/rss.xml",
            etag: "etag-1",
            last_modified: "Wed, 10 Dec 2026 00:00:00 GMT",
          },
        ],
      });
    }
    if (url.endsWith("/v1/internal/feeds/feed-1/poll")) {
      return jsonResponse({
        feed_id: "feed-1",
        status: "ok",
        entries_created: 1,
        entries_skipped: 0,
        new_import_jobs: [
          {
            job_id: "job-1",
            url: "https://example.org/article",
            user_id: "user-1",
            source_type: "web",
          },
        ],
      });
    }
    throw new Error(`unexpected fetch ${url}`);
  };

  try {
    const sentBatches = [];
    const env = {
      BACKEND_ORIGIN: "https://backend.example.test",
      WORKER_SHARED_SECRET: "worker-secret-test",
      IMPORT_QUEUE: {
        sendBatch: async (messages) => { sentBatches.push(messages); },
      },
      INGESTION_DLQ: { send: async () => undefined },
    };
    const stepOptions = new Map();
    const step = {
      do: async (name, options, callback) => {
        stepOptions.set(name, options);
        return callback();
      },
    };
    const workflow = new RssIngestionWorkflow({}, env);
    const summary = await workflow.run(
      {
        instanceId: "rss-test-instance",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-10T00:00:00.000Z",
          idempotencyKey: "rss-due-test",
        },
      },
      step
    );

    assert.deepEqual(summary, {
      idempotencyKey: "rss-due-test",
      feedsProcessed: 1,
      feedsSucceeded: 1,
      feedsDeadLettered: 0,
      entriesEnqueued: 1,
    });
    assert.equal(calls.length, 2);
    assert.equal(stepOptions.get("resolve-due-feeds")?.timeout, DJANGO_CONTAINER_STEP_TIMEOUT);
    assert.equal(stepOptions.get("poll-feed-feed-1")?.timeout, DJANGO_CONTAINER_STEP_TIMEOUT);
    const pollPayload = JSON.parse(calls[1].init.body);
    assert.deepEqual(pollPayload, {
      feed_id: "feed-1",
      canonical_feed_url: "https://example.org/rss.xml",
      etag: "etag-1",
      last_modified: "Wed, 10 Dec 2026 00:00:00 GMT",
      triggered_at: "2026-12-10T00:00:00.000Z",
    });
    assert.equal(sentBatches.length, 1);
    assert.equal(sentBatches[0][0].body.jobId, "job-1");
    assert.equal(sentBatches[0][0].body.userId, "user-1");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("due-feed workflow uses the Django container binding without public edge loopback", async () => {
  const originalFetch = globalThis.fetch;
  const edgeCalls = [];
  globalThis.fetch = async (...args) => {
    edgeCalls.push(args);
    throw new Error("public fetch must not be used when DJANGO_BACKEND is bound");
  };
  const containerCalls = [];

  try {
    const sentBatches = [];
    const env = {
      DJANGO_BACKEND: {
        __fetch: async (request) => {
          const url = new URL(request.url);
          const body = request.method === "POST" ? await request.text() : "";
          containerCalls.push({ url, method: request.method, headers: request.headers, body });
          if (url.pathname === "/v1/internal/feeds/due") {
            return jsonResponse({
              feeds: [{ id: "feed-1", canonical_feed_url: "https://example.org/rss.xml" }],
            });
          }
          if (url.pathname === "/v1/internal/feeds/feed-1/poll") {
            return jsonResponse({
              feed_id: "feed-1",
              status: "ok",
              entries_created: 1,
              entries_skipped: 0,
              new_import_jobs: [
                {
                  job_id: "job-1",
                  url: "https://example.org/article",
                  user_id: "user-1",
                  source_type: "web",
                },
              ],
            });
          }
          return jsonResponse({ code: "unexpected_path" }, 500);
        },
      },
      WORKER_SHARED_SECRET: "worker-secret-test",
      IMPORT_QUEUE: {
        sendBatch: async (messages) => { sentBatches.push(messages); },
      },
      INGESTION_DLQ: { send: async () => undefined },
    };
    const step = { do: async (_name, _options, callback) => callback() };
    const workflow = new RssIngestionWorkflow({}, env);
    const summary = await workflow.run(
      {
        instanceId: "rss-container-test",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-10T00:00:00.000Z",
          idempotencyKey: "rss-container-test",
        },
      },
      step
    );

    assert.equal(summary.feedsSucceeded, 1);
    assert.equal(summary.entriesEnqueued, 1);
    assert.equal(edgeCalls.length, 0);
    assert.equal(containerCalls.length, 2);
    assert.equal(containerCalls[0].url.hostname, "django.readerpod.internal");
    assert.equal(containerCalls[0].headers.get("X-Worker-Secret"), "worker-secret-test");
    assert.equal(sentBatches.length, 1);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("due-feed workflow chunks more than 100 import jobs across multiple queue batches", async () => {
  const originalFetch = globalThis.fetch;
  const jobs = Array.from({ length: 101 }, (_, index) => ({
    job_id: `job-${index}`,
    url: `https://example.org/articles/${index}`,
    user_id: "user-1",
    source_type: "web",
  }));
  globalThis.fetch = async (url) => {
    if (url.endsWith("/v1/internal/feeds/due")) {
      return jsonResponse({
        feeds: [{ id: "feed-1", canonical_feed_url: "https://example.org/rss.xml" }],
      });
    }
    if (url.endsWith("/v1/internal/feeds/feed-1/poll")) {
      return jsonResponse({
        feed_id: "feed-1",
        status: "ok",
        entries_created: jobs.length,
        entries_skipped: 0,
        new_import_jobs: jobs,
      });
    }
    throw new Error(`unexpected fetch ${url}`);
  };

  try {
    const sentBatches = [];
    const env = {
      BACKEND_ORIGIN: "https://backend.example.test",
      WORKER_SHARED_SECRET: "worker-secret-test",
      IMPORT_QUEUE: {
        sendBatch: async (messages) => {
          if (messages.length > 100) throw new Error("batch too large");
          sentBatches.push(messages);
        },
      },
      INGESTION_DLQ: { send: async () => undefined },
    };
    const step = { do: async (_name, _options, callback) => callback() };
    const workflow = new RssIngestionWorkflow({}, env);
    const summary = await workflow.run(
      {
        instanceId: "rss-large-batch-test",
        payload: {
          kind: "poll_due_feeds",
          triggeredAt: "2026-12-10T00:00:00.000Z",
          idempotencyKey: "rss-large-batch-test",
        },
      },
      step
    );

    assert.equal(summary.entriesEnqueued, 101);
    assert.deepEqual(sentBatches.map((batch) => batch.length), [100, 1]);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("polling preserves every import identity across container retries and queue boundaries", async t => {
  const network = t.mock.method(globalThis, "fetch", () => assert.fail("unexpected public loopback"));
  for (const count of [0, 1, 99, 100, 101, 199, 200, 201, 307]) {
    const jobs = Array.from({ length: count }, (_, i) => ({
      job_id: "job-" + i, user_id: "owner-" + (i % 3), url: "https://example.org/" + i, source_type: "web",
    }));
    const keys = [];
    const batches = [];
    const env = {
      DJANGO_BACKEND: {
        __fetch: async request => {
          const url = new URL(request.url);
          assert.equal(url.hostname, "django.readerpod.internal");
          assert.equal(request.headers.get("X-Worker-Secret"), "internal-only");
          keys.push(request.headers.get("Idempotency-Key"));
          if (keys.length === 1) return jsonResponse({}, 503);
          if (url.pathname === "/v1/internal/feeds/due") {
            return jsonResponse({ feeds: [{ id: "f", canonical_feed_url: "https://example.org/feed" }] });
          }
          assert.equal(url.pathname, "/v1/internal/feeds/f/poll");
          return jsonResponse({ feed_id: "f", status: "ok", entries_created: count,
            entries_skipped: 0, new_import_jobs: jobs });
        },
      },
      IMPORT_QUEUE: { sendBatch: async messages => batches.push(messages) },
      WORKER_SHARED_SECRET: "internal-only",
      INGESTION_DLQ: { send: async () => assert.fail("unexpected dead letter") },
    };
    const step = {
      async do(name, options, perform) {
        if (!name.startsWith("enqueue-")) assert.equal(options.timeout, "2 minutes");
        if (name === "resolve-due-feeds") {
          assert.ok(options.retries.limit > 0);
          await assert.rejects(perform, /503/);
        }
        return perform();
      },
    };
    const summary = await new RssIngestionWorkflow({}, env).run({
      instanceId: "history", payload: { kind: "poll_due_feeds", idempotencyKey: "history" },
    }, step);
    assert.deepEqual(keys, ["history:due", "history:due", "history:feed:f"]);
    assert.equal(summary.entriesEnqueued, count);
    assert.equal(batches.length, Math.ceil(count / 100));
    assert.ok(batches.every(batch => batch.length > 0 && batch.length <= 100));
    assert.deepEqual(batches.flat().map(({ body }) => [body.jobId, body.userId, body.url, body.idempotencyKey]),
      jobs.map(job => [job.job_id, job.user_id, job.url, "rss-import:f:" + job.job_id]));
  }
  assert.equal(network.mock.callCount(), 0);
});

test("readerpod-import-jobs pre-extracts public web URLs via Edge Defuddle SSOT and memoizes duplicate URLs per batch", async () => {
  const originalFetch = globalThis.fetch;
  const targetUrl = "https://example-digest.org/post/9001";
  let upstreamFetches = 0;
  const fixtureHtml = `<!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <title>Unified Edge Extraction Architecture - Example Digest</title>
      <meta property="og:title" content="Unified Edge Extraction Architecture - Example Digest">
      <meta property="og:image" content="https://rssfile.example-digest.org/2026/12/21/0b3f591f672a710eee075e3577386bc4.jpeg?imageMogr2/auto-orient/ignore-error/1">
      <meta name="author" content="Ada Lovelace">
    </head>
    <body>
      <main>
        <article>
          <div class="article__header__meta">
            <span class="article__header__tag">
              <img class="article__header__tag__icon" src="https://cdn-static.example-digest.org/ui/img-placeholder.png" alt="Featured">
            </span>
          </div>
          <h1>Unified Edge Extraction Architecture</h1>
          <div class="el-popover author-popover" role="tooltip" aria-hidden="true" style="display:none;">
            <img src="https://cdnfile.example-digest.org/2022/04/09/9f95c026becfa98a89156fea4a0f4b29.jpeg?thumbnail/!72x72r" alt="HiddenAuthor">
          </div>
          <div class="article__header__banner">
            <img src="https://cdnfile.example-digest.org/2026/12/21/0b3f591f672a710eee075e3577386bc4.jpeg?imageMogr2/auto-orient/thumbnail/!1374x/gravity/center/crop/1374x/ignore-error/1" alt="Unified Edge Extraction Architecture">
          </div>
          <p>Background RSS import jobs must share the exact same Cloudflare Edge Defuddle extraction pipeline as synchronous library saves so cover images, prose, and locators never diverge.</p>
          <figure>
            <img src="https://cdnfile.example-digest.org/2026/12/21/0c8325de5b40feb78c37cc47f78d7184.jpg">
          </figure>
          <p>Pre-extracting once at the Edge and forwarding markdown_v1 content directly to Django eliminates duplicate origin fetches and seals off primitive fallback scraping in production.</p>
        </article>
      </main>
    </body>
    </html>`;

  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === targetUrl) {
      upstreamFetches += 1;
      return new Response(fixtureHtml, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }
    throw new Error(`Unexpected upstream fetch: ${url}`);
  };

  const backendRequests = [];
  const env = {
    IMPORT_QUEUE: {},
    RSS_QUEUE: {},
    WORKER_SHARED_SECRET: "edge-ssot-secret",
    INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ delivery") },
    DJANGO_BACKEND: {
      async __fetch(request) {
        const body = await request.json();
        backendRequests.push({
          pathname: new URL(request.url).pathname,
          workerSecret: request.headers.get("X-Worker-Secret"),
          body,
        });
        return jsonResponse({ job_id: body.job_id, status: "completed", deduplicated: false });
      },
    },
  };

  try {
    let acked = 0;
    const messages = [
      {
        id: "msg-a",
        attempts: 1,
        body: {
          kind: "import_job",
          jobId: "job-a",
          url: targetUrl,
          userId: "user-a",
          sourceType: "web",
          idempotencyKey: "rss-import:f:job-a",
          enqueuedAt: "2026-12-22T00:00:00.000Z",
        },
        ack() { acked += 1; },
        retry() { assert.fail("unexpected retry for msg-a"); },
      },
      {
        id: "msg-b",
        attempts: 1,
        body: {
          kind: "import_job",
          jobId: "job-b",
          url: targetUrl,
          userId: "user-b",
          idempotencyKey: "rss-import:f:job-b",
          enqueuedAt: "2026-12-22T00:00:00.000Z",
        },
        ack() { acked += 1; },
        retry() { assert.fail("unexpected retry for msg-b"); },
      },
    ];

    await worker.queue({ queue: IMPORT_JOBS_QUEUE_NAME, messages }, env, { waitUntil() {} });

    assert.equal(acked, 2);
    assert.equal(upstreamFetches, 1, "Duplicate article URLs in one batch must only fetch origin once");
    assert.equal(backendRequests.length, 2);

    for (const req of backendRequests) {
      assert.equal(req.pathname, "/v1/internal/imports/process");
      assert.equal(req.workerSecret, "edge-ssot-secret");
      assert.equal(req.body.url, targetUrl, "Original job submitted URL must be preserved verbatim");
      const pre = req.body.preextracted_content;
      assert.ok(pre, "preextracted_content must be attached for public web import_job");
      assert.equal(pre.extractor_provider, "dom_defuddle");
      assert.equal(pre.content_format, "markdown_v1");
      assert.ok(typeof pre.markdown_body === "string" && pre.markdown_body.length > 0);
      assert.ok(typeof pre.content_sha256 === "string" && pre.content_sha256.length === 64);
      assert.equal(pre.blocks[0].block_type, "cover");
      assert.ok(pre.blocks[0].media_ref.includes("rssfile.example-digest.org"));
      assert.equal(pre.blocks.filter((b) => b.plain_text === "Image").length, 0);
      assert.equal(pre.blocks.filter((b) => (b.media_ref || "").includes("img-placeholder")).length, 0);
      assert.equal(pre.blocks.filter((b) => (b.plain_text || "").includes("HiddenAuthor")).length, 0);
    }
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("readerpod-import-jobs retries transient 503 (evicting batch memo) and skips non-web URLs even when sourceType is web", async () => {
  const originalFetch = globalThis.fetch;
  const fetchedUrls = [];
  let flakyAttempts = 0;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    fetchedUrls.push(url);
    if (url === "https://flaky-origin.example.org/post/1") {
      flakyAttempts += 1;
      // First job fails transiently (503) across resolve + extract; second job in same batch retries fresh after memo eviction and succeeds!
      if (flakyAttempts <= 2) {
        return new Response("Upstream temporarily unavailable", { status: 503 });
      }
      return new Response(
        "<!doctype html><html><head><title>Recovered Article</title></head><body><article><h1>Recovered Article</h1><p>" +
          "Recovered paragraph text after transient 503 memo eviction. ".repeat(10) +
          "</p></article></body></html>",
        { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
      );
    }
    throw new Error(`Unexpected upstream fetch for non-web target: ${url}`);
  };

  const backendBodies = [];
  const env = {
    IMPORT_QUEUE: {},
    RSS_QUEUE: {},
    WORKER_SHARED_SECRET: "edge-ssot-secret",
    INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ delivery") },
    DJANGO_BACKEND: {
      async __fetch(request) {
        const body = await request.json();
        backendBodies.push(body);
        return jsonResponse({ job_id: body.job_id, status: "completed", deduplicated: false });
      },
    },
  };

  try {
    const events = {};
    const makeMsg = (id, body) => ({
      id,
      attempts: 1,
      body,
      ack() { events[id] = "ack"; },
      retry(opts) { events[id] = { retry: opts?.delaySeconds ?? true }; },
    });

    const messages = [
      makeMsg("msg-web-503-first", {
        kind: "import_job",
        jobId: "job-web-503-1",
        url: "https://flaky-origin.example.org/post/1",
        userId: "user-1",
        sourceType: "web",
        idempotencyKey: "rss-import:f:job-web-503-1",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
      makeMsg("msg-web-503-second", {
        kind: "import_job",
        jobId: "job-web-503-2",
        url: "https://flaky-origin.example.org/post/1",
        userId: "user-2",
        sourceType: "web",
        idempotencyKey: "rss-import:f:job-web-503-2",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
      makeMsg("msg-web-pdf", {
        kind: "import_job",
        jobId: "job-web-pdf",
        url: "https://docs.example.org/whitepaper.pdf",
        userId: "user-1",
        sourceType: "web",
        idempotencyKey: "rss-import:f:job-web-pdf",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
      makeMsg("msg-web-mp3", {
        kind: "import_job",
        jobId: "job-web-mp3",
        url: "https://cdn.example.org/audio/ep-1.mp3",
        userId: "user-1",
        sourceType: "web",
        idempotencyKey: "rss-import:f:job-web-mp3",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
      makeMsg("msg-web-youtube", {
        kind: "import_job",
        jobId: "job-web-youtube",
        url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        userId: "user-1",
        sourceType: "web",
        idempotencyKey: "rss-import:f:job-web-youtube",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
      makeMsg("msg-podcast", {
        kind: "import_job",
        jobId: "job-podcast",
        url: "https://shows.example.org/episode-42",
        userId: "user-1",
        sourceType: "podcast",
        idempotencyKey: "rss-import:f:job-podcast",
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      }),
    ];

    await worker.queue({ queue: IMPORT_JOBS_QUEUE_NAME, messages }, env, { waitUntil() {} });

    // First flaky message must retry (transient 503), NOT ack or forward empty payload;
    // second message for same URL in same batch must NOT hit a poisoned memo entry and succeeds!
    assert.ok(typeof events["msg-web-503-first"] === "object" && events["msg-web-503-first"].retry > 0);
    assert.equal(events["msg-web-503-second"], "ack");
    assert.equal(events["msg-web-pdf"], "ack");
    assert.equal(events["msg-web-mp3"], "ack");
    assert.equal(events["msg-web-youtube"], "ack");
    assert.equal(events["msg-podcast"], "ack");

    assert.deepEqual([...new Set(fetchedUrls)], ["https://flaky-origin.example.org/post/1"]);
    assert.equal(backendBodies.length, 5);
    const recoveredBody = backendBodies.find((b) => b.job_id === "job-web-503-2");
    assert.ok(recoveredBody?.preextracted_content?.blocks?.length > 0);
    for (const nonWebId of ["job-web-pdf", "job-web-mp3", "job-web-youtube", "job-podcast"]) {
      const found = backendBodies.find((b) => b.job_id === nonWebId);
      assert.ok(found, `missing backend request for ${nonWebId}`);
      assert.equal(found.preextracted_content, undefined);
    }
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("readerpod-import-jobs preserves structured non-2xx terminal states (451 blocklist, 403 paywall, 422 MIME, 404 fetch_failed)", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.includes("paywall-403.example.org")) {
      return new Response("Forbidden", { status: 403 });
    }
    if (url.includes("missing-404.example.org")) {
      return new Response("Not Found", { status: 404 });
    }
    if (url.includes("binary-422.example.org")) {
      return new Response("%PDF-1.7", { status: 200, headers: { "Content-Type": "application/pdf" } });
    }
    throw new Error(`Unexpected fetch: ${url}`);
  };

  const forwarded = new Map();
  const env = {
    IMPORT_QUEUE: {},
    RSS_QUEUE: {},
    WORKER_SHARED_SECRET: "edge-ssot-secret",
    EXTRACTION_DOMAIN_BLOCKLIST: "blocked-pub.example.org",
    INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ delivery") },
    DJANGO_BACKEND: {
      async __fetch(request) {
        const body = await request.json();
        forwarded.set(body.job_id, body);
        return jsonResponse({ job_id: body.job_id, status: "fallback", deduplicated: false });
      },
    },
  };

  try {
    let acked = 0;
    const cases = [
      { jobId: "job-451", url: "https://blocked-pub.example.org/story" },
      { jobId: "job-403", url: "https://paywall-403.example.org/story" },
      { jobId: "job-422", url: "https://binary-422.example.org/file" },
      { jobId: "job-404", url: "https://missing-404.example.org/gone" },
    ];
    const messages = cases.map((c) => ({
      id: c.jobId,
      attempts: 1,
      body: {
        kind: "import_job",
        jobId: c.jobId,
        url: c.url,
        userId: "user-1",
        sourceType: "web",
        idempotencyKey: `rss-import:${c.jobId}`,
        enqueuedAt: "2026-12-22T00:00:00.000Z",
      },
      ack() { acked += 1; },
      retry() { assert.fail(`unexpected retry for ${c.jobId}`); },
    }));

    await worker.queue({ queue: IMPORT_JOBS_QUEUE_NAME, messages }, env, { waitUntil() {} });
    assert.equal(acked, 4);

    assert.equal(forwarded.get("job-451").preextracted_content.access_state, "paywall_preview");
    assert.equal(forwarded.get("job-451").preextracted_content.fallback_reason, "domain_blocklisted");
    assert.equal(forwarded.get("job-451").preextracted_content.extractor_provider, "domain_blocklist");

    assert.equal(forwarded.get("job-403").preextracted_content.access_state, "paywall_preview");
    assert.equal(forwarded.get("job-403").preextracted_content.fallback_reason, "http_403");

    assert.equal(forwarded.get("job-422").preextracted_content.access_state, "unsupported_format");
    assert.equal(forwarded.get("job-422").preextracted_content.fallback_reason, "unsupported_mime");

    assert.equal(forwarded.get("job-404").preextracted_content.access_state, "fetch_failed");
    assert.equal(forwarded.get("job-404").preextracted_content.fallback_reason, "http_404");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("readerpod-import-jobs retries withheld 503 outages and forwards terminal publication_withheld verdict on withheld 404", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    throw new Error(`withheld public reading must not hit origin: ${String(input)}`);
  };

  const targetUrl = "https://example-digest.org/post/withheld-404";
  const digestBuf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(targetUrl));
  const digestHex = Array.from(new Uint8Array(digestBuf), (b) => b.toString(16).padStart(2, "0")).join("");

  const forwarded = [];
  const makeEnv = (bucket) => ({
    IMPORT_QUEUE: {},
    RSS_QUEUE: {},
    WORKER_SHARED_SECRET: "edge-ssot-secret",
    DISCOVER_PUBLIC_READING: "true",
    DISCOVER_AUTOMATIC_READING: "true",
    CONTENT_BUCKET: bucket,
    INGESTION_DLQ: { send: async () => assert.fail("unexpected DLQ delivery") },
    DJANGO_BACKEND: {
      async __fetch(request) {
        const body = await request.json();
        forwarded.push(body);
        return jsonResponse({ job_id: body.job_id, status: "fallback", deduplicated: false });
      },
    },
  });

  try {
    // 1. Transient R2 outage (bucket.get throws) -> handleWebExtract returns 503 X-Discover-Reading: withheld -> queue retries!
    let retried503 = 0;
    const failingBucket = {
      async get() { throw new Error("R2 transient outage"); },
    };
    await worker.queue(
      {
        queue: IMPORT_JOBS_QUEUE_NAME,
        messages: [
          {
            id: "msg-withheld-503",
            attempts: 1,
            body: {
              kind: "import_job",
              jobId: "job-withheld-503",
              url: targetUrl,
              userId: "user-1",
              sourceType: "web",
              idempotencyKey: "rss-import:withheld-503",
              enqueuedAt: "2026-12-22T00:00:00.000Z",
            },
            ack() { assert.fail("withheld 503 must retry, never ack"); },
            retry() { retried503 += 1; },
          },
        ],
      },
      makeEnv(failingBucket),
      { waitUntil() {} }
    );
    assert.equal(retried503, 1);
    assert.equal(forwarded.length, 0);

    // 2. Explicit admin withdrawal -> handleWebExtract returns 404 X-Discover-Reading: withheld -> terminal bodyless verdict!
    let acked404 = 0;
    const withdrawnBucket = {
      async get(key) {
        if (key.includes("publication")) {
          return {
            async json() {
              return {
                automated: true,
                schema_version: 2,
                generated_at: "2026-12-22T00:00:00Z",
                items: [],
                withdrawn_article_digests: [digestHex],
              };
            },
          };
        }
        return null;
      },
    };
    await worker.queue(
      {
        queue: IMPORT_JOBS_QUEUE_NAME,
        messages: [
          {
            id: "msg-withheld-404",
            attempts: 1,
            body: {
              kind: "import_job",
              jobId: "job-withheld-404",
              url: targetUrl,
              userId: "user-1",
              sourceType: "web",
              idempotencyKey: "rss-import:withheld-404",
              enqueuedAt: "2026-12-22T00:00:00.000Z",
            },
            ack() { acked404 += 1; },
            retry() { assert.fail("withheld 404 is terminal and must not retry"); },
          },
        ],
      },
      makeEnv(withdrawnBucket),
      { waitUntil() {} }
    );
    assert.equal(acked404, 1);
    assert.equal(forwarded.length, 1);
    assert.equal(forwarded[0].preextracted_content.access_state, "metadata_only");
    assert.equal(forwarded[0].preextracted_content.fallback_reason, "publication_withheld");
    assert.equal(forwarded[0].preextracted_content.extractor_provider, "publication_withheld");
    assert.deepEqual(forwarded[0].preextracted_content.blocks, []);
  } finally {
    globalThis.fetch = originalFetch;
  }
});
