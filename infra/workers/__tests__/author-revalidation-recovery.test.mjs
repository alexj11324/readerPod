import assert from "node:assert/strict";
import { it } from "node:test";
import { enqueueColdStartInitialAndRevalidate, processAuthorColdStartQueueMessage } from "../author-cold-start.ts";

function memoryBucket() {
  const data = new Map();
  return {
    data,
    async get(key) {
      const value = data.get(key);
      return value ? { etag: "receipt", async json() { return JSON.parse(value); } } : null;
    },
    async put(key, text) {
      data.set(key, text);
      return { etag: "receipt" };
    },
  };
}

const job = {
  trigger: "cold_start", authorName: "Writer One", domain: "author.example", forceRefresh: true,
  authorId: "writer-one", seedFeedUrls: ["https://author.example/feed"],
  seedArticleUrls: ["https://author.example/post"],
};

it("repairs a transient delayed-send failure without redispatching the initial job", async () => {
  const calls = [];
  const queue = {
    async send(body, options) {
      calls.push({ body, options });
      if (calls.length === 2) throw new Error("temporary queue fault");
    },
  };
  const result = await enqueueColdStartInitialAndRevalidate({ CONTENT_BUCKET: memoryBucket(), IMPORT_QUEUE: queue }, job);
  assert.equal(result.enqueued, true);
  assert.equal(result.revalidationFailed, undefined);
  assert.deepEqual(calls.map((c) => c.body.trigger), ["cold_start", "incomplete_revalidate", "incomplete_revalidate"]);
  assert.equal(calls[2].options.delaySeconds, 1800);
  assert.equal(calls[2].body.disablePaidFallback, true);
  assert.equal(calls[2].body.forceRefresh, undefined);
});

it("replays only missing delayed jobs from the immutable run manifest and honors the original due time", async () => {
  const bucket = memoryBucket();
  const calls = [];
  let unavailable = true;
  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: {
      async send(body, options) {
        calls.push({ body, options });
        if (unavailable && body.trigger === "incomplete_revalidate") throw new Error("unavailable");
      },
    },
  };
  const entries = [];
  for (const name of ["One", "Two"]) {
    const result = await enqueueColdStartInitialAndRevalidate(env, { ...job, authorId: name, authorName: "Writer " + name });
    assert.equal(result.revalidationFailed, true);
    entries.push({ seed_key: name, pending_revalidation: result.pendingRevalidation });
  }
  entries[0].pending_revalidation.due_ms = Date.now() - 1000;
  entries[1].pending_revalidation.due_ms = Date.now() + 60_000;
  const key = "authors/cold-start/v1/runs/recover.json";
  const manifest = JSON.stringify({ run_id: "recover", entries, selected_count: 2, queued_count: 2 });
  await bucket.put(key, manifest);
  const deliver = async (attempts) => {
    const outcomes = [];
    await processAuthorColdStartQueueMessage({
      body: { kind: "author_cold_start", runId: "recover" }, attempts,
      ack() { outcomes.push("ack"); },
      retry(options) { outcomes.push(options.delaySeconds); },
    }, env);
    return outcomes;
  };
  calls.length = 0;
  env.IMPORT_QUEUE.send = async (body, options) => {
    calls.push({ body, options });
    if (body.authorId === "One" && unavailable) throw new Error("unavailable");
  };
  assert.deepEqual(await deliver(2), [120]);
  assert.deepEqual(calls.map((c) => c.body.authorId), ["One", "Two"]);
  assert.equal(calls[0].options?.delaySeconds ?? 0, 0);
  assert.ok(calls[1].options.delaySeconds > 0 && calls[1].options.delaySeconds <= 60);
  unavailable = false;
  assert.deepEqual(await deliver(3), ["ack"]);
  assert.deepEqual(await deliver(4), ["ack"]);
  assert.deepEqual(calls.map((c) => c.body.authorId), ["One", "Two", "One"]);
  for (const { body } of calls) {
    assert.equal(body.trigger, "incomplete_revalidate");
    assert.equal(body.disablePaidFallback, true);
    assert.equal(body.forceRefresh, undefined);
    assert.deepEqual(body.seedFeedUrls, job.seedFeedUrls);
    assert.deepEqual(body.seedArticleUrls, job.seedArticleUrls);
  }
  assert.equal(bucket.data.get(key), manifest);
  assert.equal(JSON.parse(bucket.data.get("authors/cold-start/v1/runs/recover.status.json")).revalidations_recovered, 2);
});
