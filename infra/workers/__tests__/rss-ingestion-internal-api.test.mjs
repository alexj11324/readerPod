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
  const jobs = [0, 1, 2].map(i => ({
    kind: "import_job", jobId: "job-" + i, url: "https://example.org/" + i,
    userId: "owner-" + i, sourceType: "web", idempotencyKey: "rss-import:f:job-" + i,
  }));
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
