// Durable regression tests for the Cloudflare Queue 15-minute wall-clock execution model:
// batch-level admission control, deadline-continuation chaining, and terminal suppression.
// A future refactor must fail CI if chunked continuation stops resuming or over-enqueues.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { handleAuthorEnrichQueue } from "../authors.ts";
import { computeCompositeAuthorId, saveAuthorRegistryRecord, processAuthorEnrichQueueBatch } from "../author-registry.ts";

function createCasMemoryR2() {
  const store = new Map();
  let etagCounter = 1;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        httpEtag: entry.etag,
        async json() { return JSON.parse(String(entry.value)); },
        async text() { return String(entry.value); },
        async arrayBuffer() { return new TextEncoder().encode(String(entry.value)).buffer; },
      };
    },
    async put(key, value, options) {
      const existing = store.get(key);
      const onlyIf = options?.onlyIf;
      if (onlyIf?.etagMatches) {
        if (!existing || existing.etag !== onlyIf.etagMatches) return null;
      } else if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*") {
        if (existing) return null;
      }
      const etag = `etag${etagCounter++}`;
      store.set(key, { value, options, etag });
      return { etag };
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) store.delete(k);
    },
    async list() {
      return { objects: [...store.keys()].map((key) => ({ key })), truncated: false, cursor: "" };
    },
  };
}

function mkMsg(body, hooks = {}) {
  return {
    id: `msg-${hooks.tag || "t"}`,
    timestamp: new Date(),
    attempts: 1,
    body,
    ack() { hooks.onAck?.(); },
    retry(opts) { hooks.onRetry?.(opts); },
  };
}

function createWaitUntilCtx() {
  const promises = [];
  return {
    promises,
    waitUntil(p) { promises.push(Promise.resolve(p)); },
  };
}

function captureQueue() {
  const sent = [];
  return {
    sent,
    async send(body) { sent.push(body); },
    async sendBatch(batch) { for (const entry of batch) sent.push(entry.body); },
  };
}

const baseBody = {
  kind: "author_enrich",
  domain: "deadline-test-invalid-zzz.example",
  authorName: "Deadline Testperson",
  handle: null,
  enqueuedAt: new Date().toISOString(),
};

describe("batch wall-clock admission control", () => {
  it("unstarted messages near invocation deadline are requeued unstarted, never dropped", async () => {
    const started = [];
    const retriedMessages = [];
    // Tiny budget: after the first (fast) enricher runs, the remaining time is inside
    // the start reserve, so later messages must be requeued WITHOUT entering enrichment.
    const result = await processAuthorEnrichQueueBatch(
      [
        mkMsg({ ...baseBody, authorName: "First" }, { onRetry: () => retriedMessages.push("first") }),
        mkMsg({ ...baseBody, authorName: "Second" }, { onRetry: () => retriedMessages.push("second") }),
        mkMsg({ ...baseBody, authorName: "Third" }, { onRetry: () => retriedMessages.push("third") }),
      ],
      { CONTENT_BUCKET: createCasMemoryR2() },
      createWaitUntilCtx(),
      async (msg) => { started.push(msg.authorName); },
      { wallClockBudgetMs: 1, startReserveMs: 50, chunkStopReserveMs: 20 } // deadline in the past
    );
    assert.equal(started.length, 0, "no message may start when the budget cannot fit even one chunk");
    assert.equal(result.retried, 3, "all messages requeued unstarted");
    assert.equal(result.dropped, 0, "nothing is ever dropped by admission control");
    assert.equal(retriedMessages.length, 3);
  });

  it("fits messages while budget remains and stops admitting once exhausted", async () => {
    const started = [];
    const result = await processAuthorEnrichQueueBatch(
      [
        mkMsg({ ...baseBody, authorName: "A" }),
        mkMsg({ ...baseBody, authorName: "B" }),
      ],
      { CONTENT_BUCKET: createCasMemoryR2() },
      createWaitUntilCtx(),
      async (msg) => {
        started.push(msg.authorName);
        // First message consumes the budget; second must hit admission control.
        await new Promise((r) => setTimeout(r, 160));
      },
      { wallClockBudgetMs: 200, startReserveMs: 50, chunkStopReserveMs: 20 }
    );
    assert.equal(started.length, 1, "only the first message fits inside the budget");
    assert.equal(result.succeeded, 1);
    assert.equal(result.retried, 1, "second message requeued unstarted");
  });
});

describe("deadline-continuation chaining", () => {
  it("chunk exiting at deadline with open continuation ledger enqueues deadline_continuation keyed by checkpoint", async () => {
    const bucket = createCasMemoryR2();
    const queue = captureQueue();
    const origFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("Not Found", { status: 404 });
    try {
      const authorId = await computeCompositeAuthorId(baseBody.domain, baseBody.authorName, false, null);
      const nowIso = new Date().toISOString();
      // Pre-seed a record whose continuation ledger is OPEN (non-empty next_archive_urls).
      await saveAuthorRegistryRecord(bucket ? { CONTENT_BUCKET: bucket } : {}, {
        schema_version: 2,
        author_id: authorId,
        domain: baseBody.domain,
        display_name: baseBody.authorName,
        normalized_name: "deadline testperson",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: null,
        rsshub_route: null,
        source_feeds: [],
        bio: null,
        same_as: [],
        articles: [],
        article_count: 0,
        fetched_page_urls: [],
        next_archive_urls: ["deepwalk://deadline-test-invalid-zzz.example/deadline-test-invalid-zzz.example?cursor=page%3A7"],
        source: "test",
        discovered_at: nowIso,
        enriched_at: nowIso,
        last_validated_at: nowIso,
        enrichment_status: "partial",
      });
      // Negative wall-clock budget: chunk deadline is already in the past, so the
      // post-enrichment deadline check fires exactly as it would at a real 15-minute exit.
      const result = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "cold_start", authorId })],
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx(),
        { wallClockBudgetMs: 500, startReserveMs: 50, chunkStopReserveMs: 100 }
      );
      assert.equal(result.dropped, 0);
      const continuations = queue.sent.filter((m) => m.trigger === "deadline_continuation");
      // Whether enrichment rewrites or preserves the ledger, if continuation state is open
      // at deadline the chain must fire; if the ledger drained, it must not. The invalid
      // domain cannot drain the deepwalk token, so exactly one keyed continuation is required.
      assert.equal(continuations.length, 1, "exactly one continuation enqueued for the open ledger");
      assert.equal(typeof continuations[0].continuationCheckpoint, "string");
      assert.ok(continuations[0].continuationCheckpoint.length >= 16, "checkpoint fingerprint present");
      assert.equal(continuations[0].domain, baseBody.domain);
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("terminal exhaustion (empty ledger) chains no continuation", async () => {
    const bucket = createCasMemoryR2();
    const queue = captureQueue();
    const origFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("Not Found", { status: 404 });
    try {
      const authorId = await computeCompositeAuthorId(baseBody.domain, baseBody.authorName, false, null);
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
        schema_version: 2,
        author_id: authorId,
        domain: baseBody.domain,
        display_name: baseBody.authorName,
        normalized_name: "deadline testperson",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: null,
        rsshub_route: null,
        source_feeds: [],
        bio: null,
        same_as: [],
        articles: [],
        article_count: 0,
        fetched_page_urls: [],
        next_archive_urls: [],
        source: "test",
        discovered_at: nowIso,
        enriched_at: nowIso,
        last_validated_at: nowIso,
        enrichment_status: "completed",
        bibliography_exhausted: true,
        bibliography_discovery_version: 6,
        bibliography_precision_version: 5,
      });
      await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "cold_start", authorId, forceRefresh: true })],
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx(),
        { wallClockBudgetMs: 500, startReserveMs: 50, chunkStopReserveMs: 100 }
      );
      const continuations = queue.sent.filter((m) => m.trigger === "deadline_continuation");
      assert.equal(continuations.length, 0, "no continuation when the ledger is empty");
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
