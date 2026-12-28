import { catalogReceipt } from "./fixtures/catalog-receipt.mjs";
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  DJANGO_CATALOG_SYNC_TIMEOUT_MS,
  MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES,
  catalogItemIdentityFingerprint,
  catalogItemsFingerprint,
  catalogRunFingerprint,
  compactCatalogSyncQueueMessage,
  discoverCatalogRunPayload,
  drainDiscoverCatalogPgSyncOutbox,
  enqueueDiscoverCatalogPgSync,
  handleDiscoverCatalogPgSyncQueue,
  itemPayload,
  prepareDiscoverCatalogPgSyncOutbox,
  reconcileDiscoverCatalogPgSync,
} from "../discover-catalog-sync.ts";

it("never projects a duration or a default as an observed word count", () => {
  assert.equal(itemPayload({ reading_time_minutes: 5 }).word_count, 0);
  assert.equal(itemPayload({ word_count: 0, reading_time_minutes: 14 }).word_count, 0);
  assert.equal(itemPayload({ word_count: 1125 }).word_count, 1125);
  assert.equal(itemPayload({}).reading_time_minutes, 0);
});

function makeMemoryR2Bucket() {
  const store = new Map();
  const etags = new Map();
  const nextEtag = (key) => {
    const version = (etags.get(key) || 0) + 1;
    etags.set(key, version);
    return `etag-${key}-${version}`;
  };
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const text = store.get(key);
      return {
        key,
        etag: `etag-${key}-${etags.get(key) || 1}`,
        async json() { return JSON.parse(text); },
        async text() { return text; },
      };
    },
    async put(key, value, options = {}) {
      const exists = store.has(key);
      const currentEtag = `etag-${key}-${etags.get(key) || 1}`;
      const onlyIf = options.onlyIf;
      if (onlyIf?.etagMatches && (!exists || onlyIf.etagMatches !== currentEtag)) return null;
      if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*" && exists) return null;
      store.set(key, typeof value === "string" ? value : String(value));
      const etag = nextEtag(key);
      return { key, etag };
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
    async list(options = {}) {
      const objects = Array.from(store.keys())
        .filter((key) => key.startsWith(options.prefix || ""))
        .sort()
        .slice(0, options.limit || 1000)
        .map((key) => ({ key }));
      return { objects, truncated: false };
    },
  };
}

function makeQueue() {
  return {
    messages: [],
    async send(body) { this.messages.push({ body }); },
    async sendBatch(batch) { for (const entry of batch) this.messages.push({ body: entry.body }); },
  };
}

const source = {
  slug: "bbc-news-top",
  name: "BBC News",
  domain: "bbc.com",
  feedUrl: "https://feeds.bbci.co.uk/news/rss.xml",
  topics: ["news"],
  kind: "publisher",
  qualityWeight: 0.93,
  typicalReadMinutes: 6,
  adapter: "rss",
  sourceCategory: "traditional_media",
  isActive: true,
  dailyCandidateBudget: 20,
};

const catalogItem = {
  id: "item-1",
  canonical_url: "https://www.bbc.com/news/articles/sync-test",
  title: "Verified article",
  summary: "Summary",
  author_name: "BBC Reporter",
  source_slug: "bbc-news-top",
  source_name: "bbc.com",
  source_domain: "bbc.com",
  cover_image_url: "https://images.example.com/cover.jpg",
  detected_language: "en",
  topics: ["news"],
  reading_time_minutes: 6,
  word_count: 1350,
  published_at: "2026-12-10T01:00:00.000Z",
  discovered_at: "2026-12-10T01:05:00.000Z",
  quality_weight: 0.93,
  external_bookmarks: 321,
  jev_assessed: true,
  jev_intel_version: "article_intel_v2",
  jev_content_format: "standalone_essay_or_report",
  jev_standalone_prob: 0.94,
  jev_timeliness_type: "evergreen_deep",
  jev_assessed_at: "2026-12-10T01:06:00.000Z",
  jev_composite_score: 0.86,
  jev_triage_action: "pass",
  jev_evidence_level: "metadata_only",
  jev_evidence_hash: "a".repeat(64),
  jev_answers: {
    is_standalone_reading: { type: "noul", noul: 0.94 },
    content_format: {
      type: "choice",
      choice: "standalone_essay_or_report",
      confidence: 0.91,
      probabilities: { standalone_essay_or_report: 0.91 },
    },
  },
  jev_primary_topic: "science",
  jev_secondary_topics: ["technology"],
  jev_input_tokens: 1512,
  jev_output_tokens: 0,
  jev_estimated_cost_usd: 0.0000635,
  jev_request_correlation_id: "edge-batch-correlation-1",
  jev_model_id: "jev-1.14.0",
  content_kind: "article",
  rights_state: "metadata_only",
  metadata_enrichment_state: "succeeded",
  metadata_enriched_at: "2026-12-10T01:10:00.000Z",
};

describe("Discover Edge -> PostgreSQL catalog sync queue", () => {
  it("enqueues deterministic sync messages only when Django sync is configured", async () => {
    const queue = makeQueue();
    const unsent = await enqueueDiscoverCatalogPgSync(
      { IMPORT_QUEUE: queue },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" }
    );
    assert.equal(unsent, false);
    assert.equal(queue.messages.length, 0);

    const withoutBucket = await enqueueDiscoverCatalogPgSync(
      { IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" }
    );
    assert.equal(withoutBucket, false);
    assert.equal(queue.messages.length, 0);

    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const sent = await enqueueDiscoverCatalogPgSync(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" }
    );
    assert.equal(sent, true);
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.kind, "discover_catalog_pg_sync");
    assert.equal(queue.messages[0].body.sync_key, "full:2026-12-10");
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    assert.equal(bucket.store.has(outboxKey), true, "successful queue sends must retain the outbox until PostgreSQL acknowledges it");
    const outbox = JSON.parse(bucket.store.get(outboxKey));
    assert.equal(outbox.captured_items.length, 1);
  });



  it("prepares a point-in-time outbox from memory before catalog publication", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const prepared = await prepareDiscoverCatalogPgSyncOutbox(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      [catalogItem]
    );
    assert.ok(prepared);
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    const outbox = JSON.parse(bucket.store.get(outboxKey));
    assert.equal(outbox.captured_items.length, 1);
    assert.equal(outbox.captured_items[0].canonical_url, catalogItem.canonical_url);
    assert.equal(queue.messages.length, 0, "preparation must not send the queue message before the serving snapshot is published");

    const sent = await enqueueDiscoverCatalogPgSync(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      { preparedPayload: prepared }
    );
    assert.equal(sent, true);
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.queued_at, prepared.queued_at);
  });

  it("replicates point-in-time daily run metrics even after the serving snapshot rotates", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const snapshot = {
      version: 1,
      generated_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      source_count: 7,
      synced_sources: 6,
      skipped_inactive_sources: ["inactive-source"],
      failed_sources: ["failed-source"],
      item_count: 1,
      daily_candidate_count: 42,
      xworkmind_item_count: 2,
      podcast_item_count: 3,
      jev_route_mode: "cloudflare_ai_binding",
      jev_enriched_count: 1,
      jev_total_assessed_count: 1,
      jev_batch_request_count: 2,
      jev_input_tokens: 1200,
      jev_output_tokens: 180,
      jev_estimated_cost_usd: 0.000012,
      jev_last_error: null,
      items: [catalogItem],
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
    const sent = await enqueueDiscoverCatalogPgSync(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      {
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        run: discoverCatalogRunPayload(snapshot),
      }
    );
    assert.equal(sent, true);

    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      ...snapshot,
      generated_at: "2026-12-11T05:00:00.000Z",
      daily_run_date: "2026-12-11",
      source_count: 99,
      jev_input_tokens: 9999,
    }));
    const drained = await drainDiscoverCatalogPgSyncOutbox({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    });
    assert.equal(drained, 0, "the original queue message is already published and not due for republication");

    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    const message = {
      body: queue.messages[0].body,
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        {
          CONTENT_BUCKET: bucket,
          BACKEND_ORIGIN: "https://django.example.internal",
          WORKER_SHARED_SECRET: "test-secret",
        },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].run.generated_at, "2026-12-10T05:00:00.000Z");
    assert.equal(calls[0].run.source_count, 7);
    assert.equal(calls[0].run.jev_input_tokens, 1200);
    assert.equal(calls[0].run.jev_estimated_cost_usd, 0.000012);
    assert.equal(calls[0].run.zero_background_ai.translation_calls, 0);
  });


  it("replicates a newer same-day audit run even when article fingerprints are unchanged", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const snapshot = {
      version: 1,
      generated_at: "2026-12-10T05:00:00.000Z",
      run_completed_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      source_count: 7,
      synced_sources: 7,
      failed_sources: [],
      item_count: 1,
      items: [catalogItem],
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify(snapshot));
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
      WORKER_SHARED_SECRET: "test-secret",
    };
    const firstRun = discoverCatalogRunPayload(snapshot);
    assert.equal(await enqueueDiscoverCatalogPgSync(env, {
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      run: firstRun,
    }), true);
    const firstBody = queue.messages[0].body;

    const originalFetch = globalThis.fetch;
    const calls = [];
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const consume = async (body) => {
      const events = [];
      await handleDiscoverCatalogPgSyncQueue([{
        body,
        ack() { events.push("ack"); },
        retry() { events.push("retry"); },
      }], env, [source]);
      return events;
    };
    try {
      assert.deepEqual(await consume(firstBody), ["ack"]);
      assert.equal(calls.length, 1);
      const firstSuccessKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
      assert.equal(
        JSON.parse(bucket.store.get(firstSuccessKey)).run_completion_time_source,
        "run_completed_at",
        "successful syncs must retain completion timestamp provenance for later redelivery decisions"
      );

      const refreshedSnapshot = {
        ...snapshot,
        generated_at: "2026-12-10T06:00:00.000Z",
        run_completed_at: "2026-12-10T06:00:00.000Z",
        jev_enriched_count: 0,
      };
      await bucket.put("discover/catalog_v1.json", JSON.stringify(refreshedSnapshot));
      const secondRun = discoverCatalogRunPayload(refreshedSnapshot);
      assert.equal(await enqueueDiscoverCatalogPgSync(env, {
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        run: secondRun,
      }), true);
      const secondBody = queue.messages[1].body;
      assert.equal(secondBody.items_fingerprint, firstBody.items_fingerprint, "regression requires unchanged article payloads");

      assert.deepEqual(await consume(secondBody), ["ack"]);
      assert.equal(calls.length, 2, "unchanged articles must not hide a newer same-day audit run");
      assert.equal(calls[1].run.generated_at, "2026-12-10T06:00:00.000Z");
      assert.equal(calls[1].run.jev_enriched_count, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not treat metadata-only syncs as daily run audit revisions", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      version: 1,
      generated_at: "2026-12-10T06:30:00.000Z",
      run_completed_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      source_count: 7,
      synced_sources: 7,
      failed_sources: [],
      item_count: 1,
      items: [catalogItem],
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    try {
      await handleDiscoverCatalogPgSyncQueue([{
        body: {
          kind: "discover_catalog_pg_sync",
          sync_key: "metadata:batch-no-run",
          run_date: "2026-12-10",
          canonical_urls: [catalogItem.canonical_url],
        },
        ack() { events.push("ack"); },
        retry() { events.push("retry"); },
      }], {
        CONTENT_BUCKET: bucket,
        BACKEND_ORIGIN: "https://django.example.internal",
        WORKER_SHARED_SECRET: "test-secret",
      }, [source]);
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].run, undefined, "metadata patches must not overwrite daily run completion/audit timestamps");
  });

  it("uses the stable collection completion timestamp rather than later serving metadata patch time", async () => {
    const run = discoverCatalogRunPayload({
      version: 1,
      generated_at: "2026-12-10T06:30:00.000Z",
      run_completed_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      source_count: 2,
      synced_sources: 2,
      failed_sources: [],
      item_count: 0,
      items: [],
    });
    assert.equal(run.generated_at, "2026-12-10T05:00:00.000Z");
  });

  it("does not send a replication message when the durable outbox write fails", async () => {
    const bucket = makeMemoryR2Bucket();
    const originalPut = bucket.put;
    bucket.put = async (key, value) => {
      if (key.startsWith("discover/pg_sync_outbox/")) throw new Error("temporary R2 write failure");
      return originalPut(key, value);
    };
    const queue = makeQueue();
    const sent = await enqueueDiscoverCatalogPgSync(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://django.example.internal" },
      { sync_key: "full:write-failure", run_date: "2026-12-10" },
      [catalogItem]
    );
    assert.equal(sent, false);
    assert.equal(queue.messages.length, 0);
    assert.equal(bucket.store.has("discover/pg_sync_outbox/full%3Awrite-failure.json"), false);
  });

  it("durably outboxes failed queue sends and drains them idempotently after transport recovery", async () => {
    const bucket = makeMemoryR2Bucket();
    const failingQueue = {
      async send() {
        throw new Error("queue unavailable");
      },
    };
    const sent = await enqueueDiscoverCatalogPgSync(
      {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: failingQueue,
        BACKEND_ORIGIN: "https://django.example.internal",
      },
      { sync_key: "metadata:batch-outbox", run_date: "2026-12-10", canonical_urls: [catalogItem.canonical_url] }
    );
    assert.equal(sent, false);
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("metadata:batch-outbox") + ".json";
    assert.ok(bucket.store.has(outboxKey), "failed queue send must remain in the durable R2 outbox");

    const queue = makeQueue();
    const drained = await drainDiscoverCatalogPgSyncOutbox({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    });
    assert.equal(drained, 1);
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.sync_key, "metadata:batch-outbox");
    assert.deepEqual(queue.messages[0].body.canonical_urls, [catalogItem.canonical_url]);
    assert.equal(bucket.store.has(outboxKey), true, "the outbox remains until PostgreSQL acknowledges the sync");
  });

  it("replays the durable point-in-time outbox projection after the serving snapshot rotates", async () => {
    const bucket = makeMemoryR2Bucket();
    const rotatedItem = {
      ...catalogItem,
      id: "item-rotated",
      canonical_url: "https://www.bbc.com/news/articles/rotated-sync-test",
      title: "Rotated article",
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem, rotatedItem] }));
    const failingQueue = {
      async send() {
        throw new Error("queue unavailable");
      },
    };
    const sent = await enqueueDiscoverCatalogPgSync(
      {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: failingQueue,
        BACKEND_ORIGIN: "https://django.example.internal",
      },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10" }
    );
    assert.equal(sent, false);

    const fresherSharedItem = { ...catalogItem, title: "Fresher title", summary: "Fresher summary" };
    const replacementItem = {
      ...catalogItem,
      id: "item-2",
      canonical_url: "https://www.bbc.com/news/articles/replacement-sync-test",
      title: "Replacement article",
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [fresherSharedItem, replacementItem] }));

    const queue = makeQueue();
    const drained = await drainDiscoverCatalogPgSyncOutbox({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    });
    assert.equal(drained, 1);

    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    const message = {
      body: queue.messages[0].body,
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        {
          CONTENT_BUCKET: bucket,
          BACKEND_ORIGIN: "https://django.example.internal",
          WORKER_SHARED_SECRET: "test-secret",
        },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    const syncedByUrl = new Map(calls[0].items.map((item) => [item.canonical_url, item]));
    assert.equal(syncedByUrl.get(catalogItem.canonical_url)?.title, catalogItem.title);
    assert.ok(!syncedByUrl.has(replacementItem.canonical_url), "replacement snapshot items belong to a newer projection");
    assert.ok(syncedByUrl.has(rotatedItem.canonical_url), "rotated article must be recovered from the durable outbox");
    assert.equal(syncedByUrl.size, 2);
  });


  it("preserves the original audit projection identity when the serving catalog rotates", async () => {
    const bucket = makeMemoryR2Bucket();
    const rotatedItem = {
      ...catalogItem,
      id: "item-rotated-audit",
      canonical_url: "https://www.bbc.com/news/articles/rotated-audit-item",
      title: "Rotated audit article",
    };
    const originalItems = [catalogItem, rotatedItem];
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:00:00.000Z",
      run_completed_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      items: originalItems,
    }));
    const failingQueue = {
      async send() {
        throw new Error("queue unavailable");
      },
    };
    const originalRun = discoverCatalogRunPayload({
      generated_at: "2026-12-10T05:00:00.000Z",
      run_completed_at: "2026-12-10T05:00:00.000Z",
      daily_run_date: "2026-12-10",
      items: originalItems,
    });
    assert.equal(await enqueueDiscoverCatalogPgSync(
      {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: failingQueue,
        BACKEND_ORIGIN: "https://django.example.internal",
      },
      { sync_key: "full:2026-12-10", run_date: "2026-12-10", run: originalRun }
    ), false);

    const replacementItem = {
      ...catalogItem,
      id: "item-replacement-audit",
      canonical_url: "https://www.bbc.com/news/articles/replacement-audit-item",
      title: "Replacement audit article",
    };
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T06:00:00.000Z",
      run_completed_at: "2026-12-10T06:00:00.000Z",
      daily_run_date: "2026-12-10",
      items: [replacementItem],
    }));
    const queue = makeQueue();
    assert.equal(await drainDiscoverCatalogPgSyncOutbox({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), 1);

    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    try {
      await handleDiscoverCatalogPgSyncQueue([{
        body: queue.messages[0].body,
        ack() { events.push("ack"); },
        retry() { events.push("retry"); },
      }], {
        CONTENT_BUCKET: bucket,
        BACKEND_ORIGIN: "https://django.example.internal",
        WORKER_SHARED_SECRET: "test-secret",
      }, [source]);
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(
      calls[0].run.item_identity_fingerprint,
      await catalogItemIdentityFingerprint(originalItems),
      "rotating the serving catalog must not reattribute the original run's metrics to replacement items"
    );
  });

  it("retries without deleting the outbox when the captured-item record cannot be read", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [] }));
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      captured_items: [catalogItem],
    }));
    const originalGet = bucket.get;
    bucket.get = async (key) => {
      if (key === outboxKey) throw new Error("temporary R2 read failure");
      return originalGet(key);
    };

    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    await handleDiscoverCatalogPgSyncQueue(
      [message],
      { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
      [source]
    );

    assert.deepEqual(events, ["retry:60"]);
    assert.equal(bucket.store.has(outboxKey), true, "unreadable captured items must not be deleted as missing");
  });


  it("uses captured outbox items when the serving snapshot is unavailable", async () => {
    const bucket = makeMemoryR2Bucket();
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      captured_items: [catalogItem],
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        {
          CONTENT_BUCKET: bucket,
          BACKEND_ORIGIN: "https://django.example.internal",
          WORKER_SHARED_SECRET: "test-secret",
        },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].items.length, 1);
    assert.equal(calls[0].items[0].canonical_url, catalogItem.canonical_url);
    assert.equal(bucket.store.has(outboxKey), false, "successful PostgreSQL sync consumes the durable outbox");
    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    const success = JSON.parse(bucket.store.get(successKey));
    assert.equal(success.kind, "discover_catalog_pg_sync_success");
    assert.equal(success.sync_key, "full:2026-12-10");
    assert.equal(success.item_count, 1);
  });

  it("acknowledges already-synced retries without rewriting PostgreSQL rows", async () => {
    const bucket = makeMemoryR2Bucket();
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async (_url, init) => {
      fetchCalls += 1;
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const makeMessage = (events) => ({
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    });
    const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" };
    try {
      await bucket.put(outboxKey, JSON.stringify({
        kind: "discover_catalog_pg_sync",
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        captured_items: [catalogItem],
      }));
      const firstEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(firstEvents)], env, [source]);
      assert.deepEqual(firstEvents, ["ack"]);
      assert.equal(fetchCalls, 1);

      // Simulate the original R2 delete failing after PostgreSQL succeeded: the retry must use the
      // success fingerprint only for the exact same replicated payload, not as a blanket key tombstone.
      await bucket.put(outboxKey, JSON.stringify({
        kind: "discover_catalog_pg_sync",
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        captured_items: [catalogItem],
      }));
      const retryEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(retryEvents)], env, [source]);
      assert.deepEqual(retryEvents, ["ack"]);
      assert.equal(fetchCalls, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.equal(bucket.store.has(outboxKey), false);
  });

  it("syncs changed catalog payloads that reuse the same deterministic key", async () => {
    const bucket = makeMemoryR2Bucket();
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async (_url, init) => {
      fetchCalls += 1;
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const makeMessage = (events) => ({
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    });
    const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" };
    try {
      await bucket.put(outboxKey, JSON.stringify({
        kind: "discover_catalog_pg_sync",
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        captured_items: [catalogItem],
      }));
      const firstEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(firstEvents)], env, [source]);
      assert.equal(fetchCalls, 1);

      const enrichedItem = { ...catalogItem, title: "Enriched verified article" };
      await bucket.put(outboxKey, JSON.stringify({
        kind: "discover_catalog_pg_sync",
        sync_key: "full:2026-12-10",
        run_date: "2026-12-10",
        captured_items: [enrichedItem],
      }));
      const refreshEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(refreshEvents)], env, [source]);
      assert.deepEqual(refreshEvents, ["ack"]);
      assert.equal(fetchCalls, 2, "a same-day refresh or enriched retry must not be discarded as an exact duplicate");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("acknowledges completed full-sync redeliveries without replaying rotated replacement data", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
      WORKER_SHARED_SECRET: "test-secret",
    };
    assert.equal(await enqueueDiscoverCatalogPgSync(env, {
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
    }), true);
    const originalBody = queue.messages[0].body;
    assert.ok(originalBody.items_fingerprint);

    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async (_url, init) => {
      fetchCalls += 1;
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const makeMessage = (events) => ({
      body: originalBody,
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    });
    try {
      const firstEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(firstEvents)], env, [source]);
      assert.deepEqual(firstEvents, ["ack"]);
      assert.equal(fetchCalls, 1);

      const replacementItem = {
        ...catalogItem,
        canonical_url: "https://www.bbc.com/news/articles/replacement-after-success",
        title: "Replacement after success",
      };
      await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [replacementItem] }));
      const redeliveryEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(redeliveryEvents)], env, [source]);
      assert.deepEqual(redeliveryEvents, ["ack"]);
      assert.equal(fetchCalls, 1, "an at-least-once redelivery of completed work must not sync the replacement snapshot under the old run date");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("acknowledges completed metadata redeliveries even after every target URL rotates out", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
      WORKER_SHARED_SECRET: "test-secret",
    };
    assert.equal(await enqueueDiscoverCatalogPgSync(env, {
      sync_key: "metadata:batch-rotate",
      run_date: "2026-12-10",
      canonical_urls: [catalogItem.canonical_url],
    }), true);
    const originalBody = queue.messages[0].body;

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => Response.json(catalogReceipt(JSON.parse(init.body)));
    const makeMessage = (events) => ({
      body: originalBody,
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    });
    try {
      const firstEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(firstEvents)], env, [source]);
      assert.deepEqual(firstEvents, ["ack"]);

      await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [] }));
      const redeliveryEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(redeliveryEvents)], env, [source]);
      assert.deepEqual(redeliveryEvents, ["ack"], "completed metadata redeliveries must not dead-letter after rotation");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("backs off repeated catalog sync retries instead of hammering a cold backend", async () => {
    const bucket = makeMemoryR2Bucket();
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:backoff", run_date: "2026-12-10" },
      attempts: 3,
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    await handleDiscoverCatalogPgSyncQueue(
      [message],
      { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
      [source]
    );

    assert.deepEqual(events, ["retry:240"]);
  });

  it("acks overlapping duplicate redeliveries while one catalog sync lease holder is active", async () => {
    const bucket = makeMemoryR2Bucket();
    const syncKey = "full:singleflight";
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-10",
      captured_items: [catalogItem],
    }));
    const leaseKey = "discover/pg_sync_lease/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(leaseKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_lease",
      sync_key: syncKey,
      owner: "active-worker",
      acquired_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 60_000).toISOString(),
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [{
          body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-10" },
          ack() { events.push("ack"); },
          retry(options) { events.push(`retry:${options.delaySeconds}`); },
        }],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 0, "the overlapping duplicate must not start a competing Django sync");
  });

  it("retries instead of acking when neither snapshot nor outbox contains sync items", async () => {
    const bucket = makeMemoryR2Bucket();
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:missing", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    await handleDiscoverCatalogPgSyncQueue(
      [message],
      { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
      [source]
    );

    assert.deepEqual(events, ["retry:60"]);
  });


  it("keeps catalog batches aligned with PostgreSQL write latency and container cold starts", () => {
    assert.equal(DJANGO_CATALOG_SYNC_TIMEOUT_MS, 300_000);
  });

  it("uses bounded chunks and only the sources needed by each chunk", async () => {
    const secondSource = {
      ...source,
      slug: "bbc-news-world",
      feedUrl: "https://feeds.bbci.co.uk/news/world/rss.xml",
    };
    const items = Array.from({ length: 126 }, (_, index) => ({
      ...catalogItem,
      canonical_url: `https://www.bbc.com/news/articles/chunked-${index}`,
      source_slug: index >= 100 ? secondSource.slug : source.slug,
    }));
    const bucket = makeMemoryR2Bucket();
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:chunked") + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: "full:chunked",
      run_date: "2026-12-10",
      queued_at: "2026-12-10T05:00:47.000Z",
      captured_items: items,
      run: { generated_at: "2026-12-10T05:00:00.000Z", completion_time_source: "run_completed_at" },
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [{
          body: { kind: "discover_catalog_pg_sync", sync_key: "full:chunked", run_date: "2026-12-10" },
          ack() { events.push("ack"); },
          retry() { events.push("retry"); },
        }],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" },
        [source, secondSource]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.deepEqual(calls.map((call) => call.items.length), [50, 50, 26]);
    assert.deepEqual(calls.map((call) => call.projection_version), [
      "2026-12-10T05:00:47.000Z",
      "2026-12-10T05:00:47.000Z",
      "2026-12-10T05:00:47.000Z",
    ]);
    assert.deepEqual(calls.map((call) => call.sources.map((entry) => entry.slug)), [[source.slug], [source.slug], [secondSource.slug]]);
    assert.ok(calls[0].run, "the first posted chunk replicates the daily audit run");
    assert.equal(calls[1].run, undefined);
    assert.equal(calls[2].run, undefined);
    assert.equal(bucket.store.has("discover/pg_sync_progress/full%3Achunked.json"), false);
  });

  it("resumes from the durable chunk checkpoint without re-posting completed items or the run", async () => {
    const items = Array.from({ length: 126 }, (_, index) => ({
      ...catalogItem,
      canonical_url: `https://www.bbc.com/news/articles/resume-${index}`,
    }));
    const bucket = makeMemoryR2Bucket();
    const syncKey = "full:resume";
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-10",
      captured_items: items,
      run: { generated_at: "2026-12-10T05:00:00.000Z", completion_time_source: "run_completed_at" },
    }));
    const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" };
    const makeMessage = (events) => ({
      body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    });
    const calls = [];
    const originalFetch = globalThis.fetch;
    let failThirdChunk = true;
    globalThis.fetch = async (_url, init) => {
      const payload = JSON.parse(init.body);
      calls.push(payload);
      if (failThirdChunk && payload.items.length === 26) throw new Error("simulated worker timeout");
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    try {
      const firstEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(firstEvents)], env, [source]);
      assert.deepEqual(firstEvents, ["retry"]);
      const progressKey = "discover/pg_sync_progress/" + encodeURIComponent(syncKey) + ".json";
      const progress = JSON.parse(bucket.store.get(progressKey));
      assert.equal(progress.completed_offset, 100);
      assert.deepEqual(progress.completed_canonical_urls, []);
      assert.equal(progress.run_replicated, true);
      assert.equal(typeof progress.run_fingerprint, "string");
      assert.equal(progress.run_fingerprint.length, 64);

      failThirdChunk = false;
      const retryEvents = [];
      await handleDiscoverCatalogPgSyncQueue([makeMessage(retryEvents)], env, [source]);
      assert.deepEqual(retryEvents, ["ack"]);
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.equal(calls.length, 4);
    assert.deepEqual(calls.map((call) => call.items.length), [50, 50, 26, 26]);
    assert.equal(calls[3].items[0].canonical_url, items[100].canonical_url);
    assert.equal(calls[3].run, undefined, "checkpointed run replication must not be duplicated after a retry");
    assert.equal(bucket.store.has(outboxKey), false);
  });

  it("replicates a revised audit run even when all item chunks are already checkpointed", async () => {
    const items = [catalogItem];
    const oldRun = { generated_at: "2026-12-10T05:00:00.000Z", completion_time_source: "run_completed_at" };
    const newRun = { generated_at: "2026-12-10T06:00:00.000Z", completion_time_source: "run_completed_at" };
    const bucket = makeMemoryR2Bucket();
    const syncKey = "full:run-revision";
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-10",
      captured_items: items,
      run: newRun,
    }));
    const progressKey = "discover/pg_sync_progress/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(progressKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_progress",
      sync_key: syncKey,
      items_fingerprint: await catalogItemsFingerprint(items),
      completed_canonical_urls: [catalogItem.canonical_url],
      run_replicated: true,
      run_fingerprint: await catalogRunFingerprint(oldRun),
      updated_at: "2026-12-10T05:10:00.000Z",
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (_url, init) => {
      calls.push(JSON.parse(init.body));
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [{
          body: { kind: "discover_catalog_pg_sync", sync_key: syncKey, run_date: "2026-12-10" },
          ack() { events.push("ack"); },
          retry() { events.push("retry"); },
        }],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].items.length, 0);
    assert.equal(calls[0].run.generated_at, newRun.generated_at);
    assert.equal(bucket.store.has(outboxKey), false);
  });

  it("fails closed without calling Django when the catalog replication secret is missing", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async (_url, init) => {
      fetchCalls += 1;
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.deepEqual(events, ["retry:60"]);
    assert.equal(fetchCalls, 0, "unauthenticated catalog replication attempts must never reach Django");
  });

  it("posts bounded idempotent batches with source provenance and worker auth", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T02:00:00.000Z",
      items: [catalogItem],
    }));
    const calls = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      calls.push({ url, init, body: JSON.parse(init.body) });
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    };
    const events = [];
    const message = {
      body: {
        kind: "discover_catalog_pg_sync",
        sync_key: "metadata:batch-1",
        run_date: "2026-12-10",
        canonical_urls: [catalogItem.canonical_url],
      },
      ack() { events.push("ack"); },
      retry() { events.push("retry"); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        {
          CONTENT_BUCKET: bucket,
          BACKEND_ORIGIN: "https://django.example.internal",
          WORKER_SHARED_SECRET: "test-secret",
        },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.deepEqual(events, ["ack"]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, "https://django.example.internal/v1/discover/catalog/upsert-batch");
    assert.equal(calls[0].init.headers["X-Worker-Secret"], "test-secret");
    assert.equal(calls[0].body.sources[0].slug, "bbc-news-top");
    assert.equal(calls[0].body.sources[0].feed_url, source.feedUrl);
    assert.equal(calls[0].body.items.length, 1);
    assert.equal(calls[0].body.items[0].canonical_url, catalogItem.canonical_url);
    assert.equal(calls[0].body.items[0].metadata_enrichment_state, "succeeded");
    assert.equal(calls[0].body.items[0].metadata_enriched_at, "2026-12-10T01:10:00.000Z");
    assert.equal(calls[0].body.items[0].quality_weight, 0.93);
    assert.equal(calls[0].body.items[0].external_bookmarks, 321);
    assert.equal(calls[0].body.items[0].jev_intel_version, "article_intel_v2");
    assert.equal(calls[0].body.items[0].jev_timeliness_type, "evergreen_deep");
    assert.equal(calls[0].body.items[0].jev_assessed_at, "2026-12-10T01:06:00.000Z");
    assert.equal(calls[0].body.items[0].jev_composite_score, 0.86);
    assert.equal(calls[0].body.items[0].jev_triage_action, "pass");
    assert.equal(calls[0].body.items[0].jev_evidence_hash, "a".repeat(64));
    assert.equal(calls[0].body.items[0].jev_answers.is_standalone_reading.noul, 0.94);
    assert.equal(calls[0].body.items[0].jev_primary_topic, "science");
    assert.deepEqual(calls[0].body.items[0].jev_secondary_topics, ["technology"]);
    assert.equal(calls[0].body.items[0].jev_input_tokens, 1512);
    assert.equal(calls[0].body.items[0].jev_estimated_cost_usd, 0.0000635);
    assert.equal(calls[0].body.items[0].jev_request_correlation_id, "edge-batch-correlation-1");
    assert.equal(calls[0].body.items[0].jev_model_id, "jev-1.14.0");
  });

  it("retries the queue message when Django sync fails instead of acknowledging data loss", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("upstream unavailable", { status: 503 });
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.deepEqual(events, ["retry:60"]);
  });

  it("retries instead of acknowledging an unreadable Django success body", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("not-json", { status: 200 });
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test-secret" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.deepEqual(events, ["retry:60"]);
  });

  it("retries instead of acknowledging partial Django batches with skipped items", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({ items: [catalogItem] }));
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response(JSON.stringify({ ok: true, skipped_items: 1 }), { status: 200 });
    const events = [];
    const message = {
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10" },
      ack() { events.push("ack"); },
      retry(options) { events.push(`retry:${options.delaySeconds}`); },
    };
    try {
      await handleDiscoverCatalogPgSyncQueue(
        [message],
        { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal" },
        [source]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.deepEqual(events, ["retry:60"]);
  });

  it("reconciles an already-published snapshot into PostgreSQL once without crawling upstream", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:00:46.104Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    };

    assert.equal(await reconcileDiscoverCatalogPgSync(env), "queued");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.kind, "discover_catalog_pg_sync");
    assert.equal(queue.messages[0].body.sync_key, "full:2026-12-10");
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    const outbox = JSON.parse(bucket.store.get(outboxKey));
    assert.equal(outbox.queue_publish_state, "sent");
    assert.equal(outbox.captured_items.length, 1);

    assert.equal(await reconcileDiscoverCatalogPgSync(env), "outbox_pending");
    assert.equal(queue.messages.length, 1, "a recently published outbox must not be duplicated every cron tick");

    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(successKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_success",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      item_count: 1,
      run_generated_at: "2026-12-10T05:00:46.104Z",
      synced_at: "2026-12-10T05:10:00.000Z",
    }));
    assert.equal(await reconcileDiscoverCatalogPgSync(env), "already_synced");
    assert.equal(queue.messages.length, 1);
  });



  it("uses the durable daily run marker for legacy snapshots whose catalog timestamp was metadata-patch time", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/daily-run/v1/2026-12-10.json", JSON.stringify({
      run_date: "2026-12-10",
      completed_at: "2026-12-10T05:00:00.000Z",
    }));
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T06:30:00.000Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "queued");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.run.generated_at, "2026-12-10T05:00:00.000Z");
  });


  it("requeues a trusted legacy completion correction after mutable patch time was marked synced", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/daily-run/v1/2026-12-10.json", JSON.stringify({
      run_date: "2026-12-10",
      completed_at: "2026-12-10T05:00:00.000Z",
    }));
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T06:30:00.000Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(successKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_success",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      item_count: 1,
      run_item_identity_fingerprint: await catalogItemIdentityFingerprint([catalogItem]),
      run_generated_at: "2026-12-10T06:30:00.000Z",
      synced_at: "2026-12-10T06:35:00.000Z",
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "queued");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.run.generated_at, "2026-12-10T05:00:00.000Z");
    assert.equal(queue.messages[0].body.run.completion_time_source, "daily_run_marker");
  });


  it("does not requeue an older trusted snapshot over a newer different projection", async () => {
    const bucket = makeMemoryR2Bucket();
    await bucket.put("discover/daily-run/v1/2026-12-10.json", JSON.stringify({
      run_date: "2026-12-10",
      completed_at: "2026-12-10T05:00:00.000Z",
    }));
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:30:00.000Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(successKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_success",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      item_count: 1,
      run_item_identity_fingerprint: "newer-unpublished-projection",
      run_generated_at: "2026-12-10T06:30:00.000Z",
      synced_at: "2026-12-10T06:35:00.000Z",
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "already_synced");
    assert.equal(queue.messages.length, 0);
  });

  it("heals a legacy successful catalog sync whose daily run audit was never replicated", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:00:46.104Z",
      run_completed_at: "2026-12-10T05:00:46.104Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(successKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_success",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      item_count: 1,
      synced_at: "2026-12-10T05:10:00.000Z",
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "queued");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.run.generated_at, "2026-12-10T05:00:46.104Z");
  });

  it("captures the exact snapshot version being reconciled even if the serving snapshot rotates", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const replacementItem = {
      ...catalogItem,
      canonical_url: "https://www.bbc.com/news/articles/next-day-item",
      title: "Next day article",
    };
    const originalGet = bucket.get;
    let catalogReads = 0;
    bucket.get = async (key) => {
      if (key !== "discover/catalog_v1.json") return originalGet(key);
      catalogReads += 1;
      const items = catalogReads === 1 ? [catalogItem] : [replacementItem];
      const text = JSON.stringify({
        generated_at: "2026-12-10T05:00:46.104Z",
        daily_run_date: "2026-12-10",
        items,
      });
      return { key, async json() { return JSON.parse(text); }, async text() { return text; } };
    };

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "queued");
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    const outbox = JSON.parse(bucket.store.get(outboxKey));
    assert.deepEqual(outbox.captured_items.map((item) => item.canonical_url), [catalogItem.canonical_url]);
  });

  it("drains independent metadata outboxes even when the full daily sync already succeeded", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:00:46.104Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const successKey = "discover/pg_sync_success/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(successKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_success",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      item_count: 1,
      run_generated_at: "2026-12-10T05:00:46.104Z",
      synced_at: "2026-12-10T05:10:00.000Z",
    }));
    const metadataOutboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("metadata:batch-1") + ".json";
    await bucket.put(metadataOutboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: "metadata:batch-1",
      run_date: "2026-12-10",
      canonical_urls: [catalogItem.canonical_url],
      captured_items: [catalogItem],
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "already_synced");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.sync_key, "metadata:batch-1");
  });

  it("republishes a stale unreconciled outbox without depending on user traffic", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    await bucket.put("discover/catalog_v1.json", JSON.stringify({
      generated_at: "2026-12-10T05:00:46.104Z",
      daily_run_date: "2026-12-10",
      items: [catalogItem],
    }));
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent("full:2026-12-10") + ".json";
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: "full:2026-12-10",
      run_date: "2026-12-10",
      queued_at: "2026-12-10T05:00:47.000Z",
      captured_items: [catalogItem],
      queue_publish_state: "sent",
      last_enqueued_at: "2026-12-10T05:00:47.000Z",
    }));

    assert.equal(await reconcileDiscoverCatalogPgSync({
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    }), "outbox_pending");
    assert.equal(queue.messages.length, 1);
    assert.equal(queue.messages[0].body.sync_key, "full:2026-12-10");
    assert.equal(queue.messages[0].body.captured_items, undefined);
  });

});

it("unconfirmed catalog receipts retain the saved batch and retry it once before acknowledging duplicates", async t => {
  let fault, requests;
  t.mock.method(globalThis, "fetch", async (_, init) => {
    const payload = JSON.parse(init.body);
    requests.push(payload);
    return Response.json({ ...catalogReceipt(payload), ...fault });
  });
  for (const invalid of [{ ok: false }, { skipped_items: -1 }, { items_upserted: 0 }, { sync_key: "other" }]) {
    const bucket = makeMemoryR2Bucket();
    const env = { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "test-only", BACKEND_ORIGIN: "https://backend.example.test" };
    const body = { kind: "discover_catalog_pg_sync", sync_key: "full:2026-12-10", run_date: "2026-12-10",
      queued_at: new Date(Date.now() - 1000).toISOString(), items_fingerprint: await catalogItemsFingerprint([catalogItem]) };
    const key = "discover/pg_sync_outbox/" + encodeURIComponent(body.sync_key) + ".json";
    await bucket.put(key, JSON.stringify({ ...body, captured_items: [catalogItem] }));
    const events = [];
    const send = () => handleDiscoverCatalogPgSyncQueue([{
      body, ack() { events.push("ack"); }, retry() { events.push("retry"); },
    }], env, [source]);
    requests = [];
    fault = invalid;
    await send();
    assert.deepEqual(events, ["retry"], JSON.stringify(invalid));
    assert.ok(bucket.store.has(key));
    fault = {};
    await send();
    await send();
    assert.deepEqual(events, ["retry", "ack", "ack"]);
    assert.equal(bucket.store.has(key), false);
    assert.equal(requests.length, 2);
    assert.deepEqual(requests[0], requests[1]);
  }
});

it("gives directory and lifecycle reads time for a cold start without widening other reads", async t => {
  const { fetchDiscoverCatalogSourceDirectory, fetchDiscoverCatalogSourceStates, fetchDiscoverCatalogGetJson } =
    await import("../discover-catalog-sync.ts");
  const env = { BACKEND_ORIGIN: "https://backend.example", WORKER_SHARED_SECRET: "test" };
  const deadlines = [];
  const schedule = globalThis.setTimeout;
  t.mock.method(globalThis, "setTimeout", (fn, delay) => {
    deadlines.push(delay);
    return schedule(fn, delay);
  });
  t.mock.method(globalThis, "fetch", async () => Response.json({ sources: [] }));
  await fetchDiscoverCatalogSourceDirectory(env);
  await fetchDiscoverCatalogSourceStates(env);
  await fetchDiscoverCatalogGetJson(env, "/catalog/author-pending");
  assert.deepEqual(deadlines, [45000, 45000, 6000]);
});

it("any rejected chunk resumes at the first unconfirmed URL and acknowledges the audit exactly once", async t => {
  const failures = [
    () => { throw new Error("simulated cold start"); },
    () => new Response(null, { status: 503 }),
    () => new Response("truncated"),
    () => Response.json({ ok: true }),
    () => Response.json({ skipped_items: 1 }),
  ];
  for (const size of [1, 50, 51, 100, 101, 137]) {
    for (let position = 0; position < size; position += 50) {
      for (const [scenario, fail] of failures.entries()) {
        const bucket = makeMemoryR2Bucket();
        const body = {
          kind: "discover_catalog_pg_sync", run_date: "2026-12-10",
          sync_key: "full:history-" + [size, position, scenario].join("-"),
          queued_at: new Date(Date.now() - 1000).toISOString(),
        };
        const key = "discover/pg_sync_outbox/" + encodeURIComponent(body.sync_key) + ".json";
        const items = Array.from({ length: size }, (_, i) => ({
          ...catalogItem, id: "row-" + i, canonical_url: catalogItem.canonical_url + "-" + i,
        }));
        await bucket.put(key, JSON.stringify({
          ...body, captured_items: items,
          run: { generated_at: "2026-12-10T05:00:00.000Z", completion_time_source: "run_completed_at" },
        }));
        const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal",
          WORKER_SHARED_SECRET: "test-secret" };
        const accepted = [];
        const events = [];
        let runs = 0;
        let failed = false;
        const mock = t.mock.method(globalThis, "fetch", async (_url, init) => {
          const payload = JSON.parse(init.body);
          assert.ok(payload.items.length > 0 && payload.items.length <= 50);
          if (!failed && accepted.length === position) {
            failed = true;
            return fail();
          }
          if (payload.run) runs++;
          accepted.push(...payload.items.map(item => item.canonical_url));
          return Response.json(catalogReceipt(payload));
        });
        const deliver = () => handleDiscoverCatalogPgSyncQueue([{
          body, ack() { events.push("ack"); }, retry() { events.push("retry"); },
        }], env, [source]);
        try {
          await deliver();
          assert.deepEqual(events, ["retry"], body.sync_key);
          assert.equal(bucket.store.has(key), true);
          assert.deepEqual(accepted, items.slice(0, position).map(item => item.canonical_url));
          await deliver();
          await deliver();
          assert.deepEqual(events, ["retry", "ack", "ack"], body.sync_key);
          assert.deepEqual(accepted, items.map(item => item.canonical_url), body.sync_key);
          assert.equal(runs, 1);
          assert.equal(bucket.store.has(key), false);
        } finally {
          mock.mock.restore();
        }
      }
    }
  }
});

it("live leases absorb duplicate deliveries and expired leases allow one successful recovery", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    calls.push(JSON.parse(init.body));
    return Response.json(catalogReceipt(JSON.parse(init.body)));
  });
  for (const overlapping of [1, 2, 7, 15]) {
    calls.length = 0;
    const bucket = makeMemoryR2Bucket();
    const body = { kind: "discover_catalog_pg_sync", sync_key: "full:lease-" + overlapping,
      run_date: "2026-12-10", queued_at: new Date(Date.now() - 1000).toISOString() };
    const suffix = encodeURIComponent(body.sync_key) + ".json";
    const putLease = delta => bucket.put("discover/pg_sync_lease/" + suffix, JSON.stringify({
      kind: "discover_catalog_pg_sync_lease", sync_key: body.sync_key, owner: "another-isolate",
      acquired_at: new Date(Date.now() - 120_000).toISOString(),
      expires_at: new Date(Date.now() + delta).toISOString(),
    }));
    await bucket.put("discover/pg_sync_outbox/" + suffix, JSON.stringify({ ...body, captured_items: [catalogItem] }));
    const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django.example.internal", WORKER_SHARED_SECRET: "test" };
    let acknowledged = 0;
    const deliver = () => handleDiscoverCatalogPgSyncQueue([{
      body, ack() { acknowledged++; }, retry() { assert.fail("unexpected retry"); },
    }], env, [source]);
    await putLease(60_000);
    await Promise.all(Array.from({ length: overlapping }, deliver));
    assert.equal(calls.length, 0);
    assert.equal(acknowledged, overlapping);
    await putLease(-60_000);
    await deliver();
    await deliver();
    assert.equal(calls.length, 1);
    assert.equal(acknowledged, overlapping + 2);
  }
});

it("a cold backend backs off monotonically without losing an unreplicated job", async () => {
  const delays = [];
  for (let attempts = 1; attempts <= 12; attempts++) {
    await handleDiscoverCatalogPgSyncQueue([{
      body: { kind: "discover_catalog_pg_sync", sync_key: "full:retry", run_date: "2026-12-10" },
      attempts, ack() { assert.fail("unavailable snapshot must retry"); },
      retry({ delaySeconds }) { delays.push(delaySeconds); },
    }], { CONTENT_BUCKET: makeMemoryR2Bucket(), BACKEND_ORIGIN: "https://django.example.internal" }, [source]);
  }
  assert.deepEqual(delays.slice(0, 3), [60, 120, 240]);
  assert.equal(delays.length, 12);
  assert.ok(delays.slice(3).every(delay => delay === 300));
});

describe("Streaming / OOM-safe outbox & isolate batch bounds", () => {
  it("skips re-reading large outbox payloads during drain when fresh outbox_meta exists, and backfills missing meta", async () => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const syncKey = "full:2026-12-25";
    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json";
    const metaKey = "discover/pg_sync_outbox_meta/" + encodeURIComponent(syncKey) + ".json";
    const nowIso = new Date().toISOString();
    await bucket.put(outboxKey, JSON.stringify({
      kind: "discover_catalog_pg_sync",
      sync_key: syncKey,
      run_date: "2026-12-25",
      queued_at: nowIso,
      queue_publish_state: "sent",
      last_enqueued_at: nowIso,
      captured_items: [catalogItem],
    }));

    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
    };

    // First drain backfills outbox_meta without re-writing outboxKey.
    assert.equal(await drainDiscoverCatalogPgSyncOutbox(env), 0);
    assert.equal(queue.messages.length, 0);
    const meta = JSON.parse(bucket.store.get(metaKey));
    assert.equal(meta.queue_publish_state, "sent");

    // Second drain must skip bucket.get(outboxKey) completely while meta is fresh.
    const originalGet = bucket.get.bind(bucket);
    let outboxReads = 0;
    bucket.get = async (key, options) => {
      if (key === outboxKey) outboxReads += 1;
      return originalGet(key, options);
    };
    assert.equal(await drainDiscoverCatalogPgSyncOutbox(env), 0);
    assert.equal(outboxReads, 0, "drainDiscoverCatalogPgSyncOutbox should rely on outbox_meta without reading large outbox");
  });

  it("matches baseline canonical JSON hash for catalogItemsFingerprint", async () => {
    const sample = [
      { ...catalogItem, canonical_url: "https://b.example/2", title: "中文标题 B" },
      { ...catalogItem, canonical_url: "https://a.example/1", title: "Essay A 🚀", word_count: 1500 },
    ];
    const sortedPayloads = [...sample]
      .sort((a, b) => a.canonical_url.localeCompare(b.canonical_url))
      .map(itemPayload);
    const expectedDigest = Array.from(
      new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(sortedPayloads)))),
    )
      .map((b) => b.toString(16).padStart(2, "0"))
      .join("");
    assert.equal(await catalogItemsFingerprint(sample), expectedDigest);
  });

  it("skips discover/catalog_v1.json when outbox has captured_items+run, avoids >512KB outbox rewrite on yield, cleans up meta, and isolates heavy full-syncs", async t => {
    const bucket = makeMemoryR2Bucket();
    const queue = makeQueue();
    const baseBucket = bucket;
    // Provide head() returning accurate byte sizes on stored payloads so MAX_INLINE_OUTBOX_REWRITE_BYTES triggers.
    baseBucket.head = async (key) => {
      const value = baseBucket.store.get(key);
      if (value === undefined) return null;
      return { key, size: Buffer.byteLength(value, "utf8") };
    };

    const bigPadding = "x".repeat(2600);
    const heavyItems = Array.from({ length: 220 }, (_, i) => ({
      ...catalogItem,
      id: `heavy-${i}`,
      canonical_url: `https://heavy.example/articles/${i}`,
      summary: bigPadding,
    }));
    const run = { generated_at: "2026-12-25T05:00:00.000Z", completion_time_source: "run_completed_at" };
    const syncKey1 = "full:2026-12-25";
    const syncKey2 = "full:2026-12-24";
    const outboxKey1 = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey1) + ".json";
    const metaKey1 = "discover/pg_sync_outbox_meta/" + encodeURIComponent(syncKey1) + ".json";
    const outboxKey2 = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey2) + ".json";

    const msg1 = { kind: "discover_catalog_pg_sync", sync_key: syncKey1, run_date: "2026-12-25", queued_at: "2026-12-25T05:01:00.000Z", run };
    const msg2 = { kind: "discover_catalog_pg_sync", sync_key: syncKey2, run_date: "2026-12-24", queued_at: "2026-12-24T05:01:00.000Z", run };
    await baseBucket.put(outboxKey1, JSON.stringify({ ...msg1, captured_items: heavyItems }));
    await baseBucket.put(outboxKey2, JSON.stringify({ ...msg2, captured_items: [catalogItem] }));
    assert.ok(Buffer.byteLength(baseBucket.store.get(outboxKey1), "utf8") > 512 * 1024);

    let catalogGets = 0;
    let outbox1PutsAfterSetup = 0;
    const origGet = baseBucket.get.bind(baseBucket);
    const origPut = baseBucket.put.bind(baseBucket);
    baseBucket.get = async (key, options) => {
      if (key === "discover/catalog_v1.json") catalogGets += 1;
      return origGet(key, options);
    };
    baseBucket.put = async (key, val, options) => {
      if (key === outboxKey1) outbox1PutsAfterSetup += 1;
      return origPut(key, val, options);
    };

    const mock = t.mock.method(globalThis, "fetch", async (_url, init) => {
      return Response.json(catalogReceipt(JSON.parse(init.body)));
    });
    try {
      const env = {
        CONTENT_BUCKET: baseBucket,
        IMPORT_QUEUE: queue,
        BACKEND_ORIGIN: "https://django.example.internal",
        WORKER_SHARED_SECRET: "test-secret",
      };
      const events1 = [];
      const events2 = [];
      await handleDiscoverCatalogPgSyncQueue(
        [
          { body: msg1, ack() { events1.push("ack"); }, retry(opts) { events1.push(`retry:${opts?.delaySeconds ?? 0}`); } },
          { body: msg2, ack() { events2.push("ack"); }, retry(opts) { events2.push(`retry:${opts?.delaySeconds ?? 0}`); } },
        ],
        env,
        [source],
        { maxChunksPerInvocation: 1 },
      );

      // Message 1 yielded after 1 chunk (and wrote metaKey1 without rewriting >512KB outboxKey1); message 2 deferred to clean isolate!
      assert.equal(catalogGets, 0, "must not read discover/catalog_v1.json when outbox already has captured_items+run");
      assert.equal(outbox1PutsAfterSetup, 0, "must not rewrite >512KB outbox payload on yield");
      assert.deepEqual(events1, ["ack"]);
      assert.deepEqual(events2, ["retry:10"]);
      assert.ok(baseBucket.store.has(metaKey1));

      // Drain remaining chunks with default maxChunksPerInvocation -> deletes outbox, meta, and progress.
      const completionEvents = [];
      await handleDiscoverCatalogPgSyncQueue(
        [{ body: msg1, ack() { completionEvents.push("ack"); }, retry() { completionEvents.push("retry"); } }],
        env,
        [source],
      );
      assert.deepEqual(completionEvents, ["ack"]);
      assert.equal(baseBucket.store.has(outboxKey1), false);
      assert.equal(baseBucket.store.has(metaKey1), false);
    } finally {
      mock.mock.restore();
    }
  });

  it("clears stale outbox_meta on overwrite and streams selective canonical_urls outbox capture", async () => {
    const bucket = makeMemoryR2Bucket();
    const syncKey = "metadata:overwrite-test";
    const metaKey = "discover/pg_sync_outbox_meta/" + encodeURIComponent(syncKey) + ".json";
    const staleIso = new Date().toISOString();
    await bucket.put(metaKey, JSON.stringify({
      kind: "discover_catalog_pg_sync_outbox_meta",
      sync_key: syncKey,
      queue_publish_state: "sent",
      last_enqueued_at: staleIso,
    }));

    const targetItem = { ...catalogItem, canonical_url: "https://wanted.example/1" };
    const ignoredItem = { ...catalogItem, canonical_url: "https://ignored.example/2" };
    const catalogBytes = new TextEncoder().encode(JSON.stringify({
      version: 1,
      daily_run_date: "2026-12-25",
      items: [ignoredItem, targetItem],
    }));
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key, opts) => {
      if (key === "discover/catalog_v1.json") {
        return {
          key,
          size: catalogBytes.byteLength,
          body: new ReadableStream({
            start(c) {
              c.enqueue(catalogBytes);
              c.close();
            },
          }),
          async json() {
            throw new Error("selective outbox capture should stream when body.getReader is present");
          },
        };
      }
      return origGet(key, opts);
    };

    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: {
        async send() { throw new Error("queue send simulated failure"); },
      },
      BACKEND_ORIGIN: "https://django.example.internal",
    };

    const sent = await enqueueDiscoverCatalogPgSync(env, {
      sync_key: syncKey,
      run_date: "2026-12-25",
      canonical_urls: ["https://wanted.example/1"],
    });
    assert.equal(sent, false);
    assert.equal(bucket.store.has(metaKey), false, "writeCatalogSyncOutbox must delete stale outbox_meta");
    const outbox = JSON.parse(bucket.store.get("discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json"));
    assert.deepEqual(outbox.captured_items.map((x) => x.canonical_url), ["https://wanted.example/1"]);
  });

  it("compacts oversized >210KB source_capture queue messages beneath 128KB across enqueue, drain, yield, and consumer recovery", async t => {
    const bucket = makeMemoryR2Bucket();
    const sentMessages = [];
    const queue = {
      async send(msg) {
        const bytes = Buffer.byteLength(JSON.stringify(msg), "utf8");
        if (bytes > 128 * 1024) throw new Error(`Queue message too large: ${bytes} bytes`);
        sentMessages.push(msg);
      },
    };
    const bigPublishers = Array.from({ length: 1200 }, (_, i) => ({
      domain: `pub-${i}.example.com`,
      feed_url: `https://pub-${i}.example.com/rss.xml?token=long-query-string-${i}`,
      slug: `pub-${i}`,
      status: "ok",
    }));
    const syncKey = "full:2026-12-25";
    const itemsFp = await catalogItemsFingerprint([catalogItem]);
    const idFp = await catalogItemIdentityFingerprint([catalogItem]);
    const sourceCapture = {
      completion: "ok",
      outbox_fingerprint: itemsFp,
      publishers: bigPublishers,
    };
    const digestBytes = await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode(JSON.stringify(["2026-12-25", sourceCapture])),
    );
    const sourceCaptureDigest = Array.from(new Uint8Array(digestBytes))
      .map((b) => b.toString(16).padStart(2, "0"))
      .join("");
    const oversizedRun = {
      generated_at: "2026-12-25T05:01:52.094Z",
      completion_time_source: "run_completed_at",
      skipped_inactive_source_slugs: Array.from({ length: 500 }, (_, i) => `inactive-source-slug-${i}`),
      failed_source_slugs: ["failed-1"],
      source_capture: sourceCapture,
      item_identity_fingerprint: idFp,
      source_capture_digest: sourceCaptureDigest,
    };

    const rawOutbox = {
      kind: "discover_catalog_pg_sync",
      queued_at: "2026-12-25T05:01:52.094Z",
      sync_key: syncKey,
      run_date: "2026-12-25",
      items_fingerprint: itemsFp,
      run: oversizedRun,
      captured_items: [catalogItem],
    };
    assert.ok(
      Buffer.byteLength(JSON.stringify({ ...rawOutbox, captured_items: undefined }), "utf8") > 128 * 1024,
      "Test fixture without compaction must exceed Cloudflare Queues 128 KB limit",
    );

    const compacted = compactCatalogSyncQueueMessage(rawOutbox);
    assert.ok(Buffer.byteLength(JSON.stringify(compacted), "utf8") <= MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES);
    assert.equal(compacted.run.source_capture.outbox_fingerprint, itemsFp);
    assert.equal(compacted.run.source_capture_digest, sourceCaptureDigest);

    const outboxKey = "discover/pg_sync_outbox/" + encodeURIComponent(syncKey) + ".json";
    await bucket.put(outboxKey, JSON.stringify(rawOutbox));
    await bucket.put("discover/daily-run/v1/2026-12-25.json", JSON.stringify({
      run_date: "2026-12-25",
      completed_at: "2026-12-25T05:01:52.094Z",
      captureIntake: {
        runDate: "2026-12-25",
        syncKey,
        outboxFingerprint: itemsFp,
        settlementDigest: sourceCaptureDigest,
      },
    }));

    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      BACKEND_ORIGIN: "https://django.example.internal",
      WORKER_SHARED_SECRET: "test-secret",
    };

    // Drain succeeds without throwing 128 KB limit and writes outbox_meta.
    assert.equal(await drainDiscoverCatalogPgSyncOutbox(env), 1);
    assert.equal(sentMessages.length, 1);
    const drainedMsg = sentMessages[0];
    assert.ok(Buffer.byteLength(JSON.stringify(drainedMsg), "utf8") <= MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES);
    assert.ok(bucket.store.has("discover/pg_sync_outbox_meta/" + encodeURIComponent(syncKey) + ".json"));

    // Enqueue also compacts without mutating the durable outbox payload (separate sync key).
    assert.equal(
      await enqueueDiscoverCatalogPgSync(env, { sync_key: "full:2026-12-24", run_date: "2026-12-24", run: oversizedRun }, { capturedItems: [catalogItem] }),
      true,
    );
    assert.equal(sentMessages.length, 2);

    // Consumer reconstructs authoritative outboxRecord.run, completes settlement, and compacted yield/redelivery still works!
    const posted = [];
    const mock = t.mock.method(globalThis, "fetch", async (_url, init) => {
      const p = JSON.parse(init.body);
      posted.push(p);
      const headers = p.run?.source_capture
        ? {
            "Cache-Control": "private, no-store",
            "X-ReaderPod-Source-Capture-Final": `${itemsFp}:${sourceCaptureDigest}`,
          }
        : undefined;
      return Response.json(catalogReceipt(p), headers ? { headers } : undefined);
    });
    try {
      const events1 = [];
      await handleDiscoverCatalogPgSyncQueue(
        [{ body: drainedMsg, ack() { events1.push("ack"); }, retry() { events1.push("retry"); } }],
        env,
        [source],
        { maxChunksPerInvocation: 1 },
      );
      assert.deepEqual(events1, ["ack"]);
      assert.equal(sentMessages.length, 3, "yielded continuation must stay under 128 KB and enqueue cleanly");

      // Replay compacted continuation to finish run settlement against authoritative outboxRecord.run.
      const events2 = [];
      await handleDiscoverCatalogPgSyncQueue(
        [{ body: sentMessages[2], ack() { events2.push("ack"); }, retry() { events2.push("retry"); } }],
        env,
        [source],
      );
      assert.deepEqual(events2, ["ack"]);
      assert.equal(bucket.store.has(outboxKey), false);
      const runPost = posted.find((p) => p.run?.source_capture_digest === sourceCaptureDigest);
      assert.ok(runPost, "Django must receive full authoritative run metadata reconstructed from R2 outbox");
      assert.equal(runPost.run.source_capture.publishers.length, 1200);
    } finally {
      mock.mock.restore();
    }
  });

  it("retries transient HTTP 5xx once on directory and operating-policy GETs while failing closed on 4xx or 304", async t => {
    const { fetchDiscoverCatalogSourceDirectory, fetchDiscoverOperatingPolicy } =
      await import("../discover-catalog-sync.ts");
    const { DEFAULT_DISCOVER_OPERATING_POLICY } =
      await import("../discover-operating-policy.ts");
    const env = { BACKEND_ORIGIN: "https://backend.example", WORKER_SHARED_SECRET: "test" };

    // 1. Transient 500 recovers when allowTransientServerRetry=true (background acquisition path),
    //    while interactive callers using the default (false) fail fast on a single attempt.
    let interactiveAttempts = 0;
    let mock = t.mock.method(globalThis, "fetch", async () => {
      interactiveAttempts++;
      return new Response("transient", { status: 500 });
    });
    try {
      const rows = await fetchDiscoverCatalogSourceDirectory(env, "current", "acquisition");
      assert.equal(interactiveAttempts, 1);
      assert.deepEqual(rows, []);
    } finally {
      mock.mock.restore();
    }

    let dirAttempts = 0;
    mock = t.mock.method(globalThis, "fetch", async () => {
      dirAttempts++;
      if (dirAttempts === 1) return new Response("transient", { status: 500 });
      return Response.json({
        purpose: "acquisition",
        sources: [{
          slug: source.slug,
          name: source.name,
          domain: source.domain,
          feed_url: source.feedUrl,
          is_active: true,
          is_withdrawn: false,
        }],
      });
    });
    try {
      const rows = await fetchDiscoverCatalogSourceDirectory(env, "current", "acquisition", true);
      assert.equal(dirAttempts, 2);
      assert.equal(rows.length, 1);
      assert.equal(rows[0].feed_url, source.feedUrl);
    } finally {
      mock.mock.restore();
    }

    // 2. Client/cache statuses (304 / 403) do NOT retry even with retry enabled.
    for (const status of [304, 403]) {
      let blockedAttempts = 0;
      mock = t.mock.method(globalThis, "fetch", async () => {
        blockedAttempts++;
        return new Response(null, { status });
      });
      try {
        const rows = await fetchDiscoverCatalogSourceDirectory(env, "current", "acquisition", true);
        assert.equal(blockedAttempts, 1);
        assert.deepEqual(rows, []);
      } finally {
        mock.mock.restore();
      }
    }

    // 3. Transient 500 on operating-policy recovers cleanly on the bounded retry.
    let policyAttempts = 0;
    mock = t.mock.method(globalThis, "fetch", async () => {
      policyAttempts++;
      if (policyAttempts === 1) return new Response("transient", { status: 500 });
      return Response.json(DEFAULT_DISCOVER_OPERATING_POLICY, {
        headers: { "Cache-Control": "private, no-store" },
      });
    });
    try {
      const policy = await fetchDiscoverOperatingPolicy(env, "current");
      assert.equal(policyAttempts, 2);
      assert.equal(policy.revision, DEFAULT_DISCOVER_OPERATING_POLICY.revision);
    } finally {
      mock.mock.restore();
    }
  });
});
