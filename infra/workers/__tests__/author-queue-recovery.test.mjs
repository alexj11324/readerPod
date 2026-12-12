import assert from "node:assert/strict";
import { it } from "node:test";
import { enqueueColdStartInitialAndRevalidate, processAuthorColdStartQueueMessage } from "../author-cold-start.ts";
import { isJevConfigured } from "../jev.ts";
import {
  AUTHOR_ENRICH_LEASE_TTL_MS,
  AuthorEnrichLeaseContentionError,
  authorResolveEnvironmentForQueueTrigger,
  lookupAuthorRegistry,
  processAuthorEnrichQueueBatch,
} from "../author-registry.ts";

const seed = { kind: "author_enrich", domain: "writer.example", authorName: "Test Writer", trigger: "cold_start" };

it("free-only jobs disable both Jev transports without mutating the shared environment", () => {
  const env = Object.freeze({
    FIRECRAWL_API_KEY: "test", CF_AIG_TOKEN: "test", CF_AIG_FIRECRAWL_PROVIDER: "test",
    AI: { run: async () => assert.fail("no inference expected") }, TYPESAFE_API_KEY: "test",
  });
  for (const trigger of ["cold_start", "incomplete_revalidate", "deadline_continuation"]) {
    const isolated = authorResolveEnvironmentForQueueTrigger(env, trigger, { disablePaidFallback: true });
    assert.equal(isJevConfigured(isolated), false);
    assert.equal(isolated.FIRECRAWL_API_KEY, "");
    assert.equal(isolated.CF_AIG_TOKEN, "");
    assert.equal(isolated.CF_AIG_FIRECRAWL_PROVIDER, "");
  }
  const ordinaryColdStart = authorResolveEnvironmentForQueueTrigger(env, "cold_start");
  assert.equal(ordinaryColdStart.FIRECRAWL_API_KEY, "");
  assert.equal(isJevConfigured(ordinaryColdStart), true);
  assert.equal(authorResolveEnvironmentForQueueTrigger(env, "manual_enrich"), env);
});

function delivery(body, attempts) {
  return {
    body, attempts, id: "same-delivery-id", outcomes: [],
    ack() { this.outcomes.push("ack"); },
    retry({ delaySeconds }) { this.outcomes.push(delaySeconds); },
  };
}

it("retries claim I/O failures without acknowledging or overwriting the run", async () => {
  for (const phase of ["read", "write"]) {
    let puts = 0;
    const bucket = {
      async get() {
        if (phase === "read") throw new Error("R2 read failed");
        return null;
      },
      async put() { puts++; throw new Error("R2 write failed"); },
    };
    const message = delivery({ kind: "author_cold_start", runId: "io-failure" }, 3);
    await processAuthorColdStartQueueMessage(message, { CONTENT_BUCKET: bucket });
    assert.deepEqual(message.outcomes, [60]);
    assert.equal(puts, phase === "write" ? 1 : 0);
  }
});

it("recovers an uncertain claim after its TTL and acknowledges a completed run without redispatch", async () => {
  let receipt;
  let writes = 0;
  const bucket = {
    async get() { return receipt && { etag: "receipt", async json() { return receipt; } }; },
    async put(key, text) {
      if (key.endsWith(".status.json")) {
        receipt = JSON.parse(text);
        writes++;
        if (writes === 1) throw new Error("timeout after R2 committed");
      }
      return { etag: "receipt" };
    },
  };
  const body = {
    kind: "author_cold_start", runId: "uncertain-claim", requestedAt: new Date().toISOString(),
    options: {
      includeTraditionalSitemaps: false, includeBlueskyStarterPacks: false, includeXWorkMind: false,
      includeSubstack: false, includeSubstackReads: false, includeHackerBlogPosts: false,
      includeBlogroll: false, includeLongreads: false, includeAlDaily: false,
      includeMedium: false, includeFlipboard: false, includeKagiSmallWeb: false,
    },
  };
  const send = async (attempt) => {
    const message = delivery(body, attempt);
    await processAuthorColdStartQueueMessage(message, { CONTENT_BUCKET: bucket });
    return message.outcomes;
  };
  assert.deepEqual(await send(1), [60]);
  assert.equal(receipt.state, "running");
  const [delay] = await send(2);
  assert.equal(delay, 45 * 60);
  assert.equal(writes, 1);
  receipt.started_at = new Date(Date.now() - delay * 1000).toISOString();
  assert.deepEqual(await send(3), ["ack"]);
  assert.equal(receipt.state, "completed");
  assert.deepEqual(await send(4), ["ack"]);
  assert.equal(writes, 3);
});

it("lease contention survives a crashed holder and recovers within five queue retries", async () => {
  const ids = [];
  const delays = [];
  let recovered = 0;
  let elapsedMs = 0;
  for (let attempts = 1; attempts <= 6; attempts++) {
    const message = delivery(seed, attempts);
    const result = await processAuthorEnrichQueueBatch([message], {}, undefined, async (_, _env, _ctx, _deadline, id) => {
      ids.push(id);
      if (elapsedMs < AUTHOR_ENRICH_LEASE_TTL_MS) throw new AuthorEnrichLeaseContentionError("author-id");
      recovered++;
    });
    assert.equal(result.dropped, 0);
    if (result.succeeded) {
      assert.deepEqual(message.outcomes, ["ack"]);
      break;
    }
    assert.equal(result.retried, 1);
    const [delay] = message.outcomes;
    delays.push(delay);
    elapsedMs += delay * 1000;
  }
  assert.deepEqual(delays, [30, 60, 1800]);
  assert.deepEqual(ids, Array(4).fill("same-delivery-id"));
  assert.equal(recovered, 1);
});

it("preserves pending delivery and contention for platform DLQ while ordinary errors stay bounded", async () => {
  for (const error of [new AuthorEnrichLeaseContentionError("author-id"), new Error("author_continuation_delivery:send_failed")]) {
    for (const attempt of [3, 6]) {
      const message = delivery(seed, attempt);
      const result = await processAuthorEnrichQueueBatch([message], {}, undefined, async () => { throw error; });
      assert.equal(result.retried, 1);
      assert.equal(result.dropped, 0);
      assert.deepEqual(message.outcomes, [error instanceof AuthorEnrichLeaseContentionError ? 1800 : 30 * attempt]);
    }
  }
  const ordinary = delivery(seed, 3);
  const result = await processAuthorEnrichQueueBatch([ordinary], {}, undefined, async () => { throw new Error("ordinary error"); });
  assert.equal(result.dropped, 1);
  assert.deepEqual(ordinary.outcomes, ["ack"]);
});

it("preserves strict checkpoint reads on R2 failure, including alias resolution", async () => {
  const bucket = {
    async get(key) {
      if (key.endsWith("/alias.json")) return { async json() { return { alias_of: "canonical" }; } };
      throw new Error("R2 unavailable");
    },
  };
  const env = { CONTENT_BUCKET: bucket };
  for (const input of [{ authorId: "alias" }, { domain: seed.domain, authorName: seed.authorName }]) {
    assert.equal((await lookupAuthorRegistry(env, input)).hit, false);
    const message = delivery(seed, 3);
    const result = await processAuthorEnrichQueueBatch([message], env, undefined, async () => {
      await lookupAuthorRegistry(env, { ...input, strictRead: true });
    });
    assert.equal(result.retried, 1);
    assert.deepEqual(message.outcomes, [90]);
  }
  const missing = await lookupAuthorRegistry({ CONTENT_BUCKET: { async get() { return null; } } },
    { authorId: "missing", strictRead: true });
  assert.equal(missing.hit, false);
});

it("exposes a failed delayed revalidation without resending the accepted initial seed", async () => {
  const sent = [];
  const queue = {
    async send(body) {
      sent.push(body.trigger);
      if (body.trigger === "incomplete_revalidate") throw new Error("send failed");
    },
  };
  const result = await enqueueColdStartInitialAndRevalidate({ IMPORT_QUEUE: queue }, seed);
  assert.equal(result.enqueued, true);
  assert.equal(result.revalidationFailed, true);
  assert.equal(result.reason, "incomplete_revalidate_enqueue_failed");
  assert.deepEqual(sent, ["cold_start", "incomplete_revalidate"]);
});
