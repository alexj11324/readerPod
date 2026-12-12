// Durable regression tests for same-author enrichment lease semantics.
// A future refactor must fail CI if same-author concurrent enrichment re-enters.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { handleAuthorEnrichQueue } from "../authors.ts";
import { computeCompositeAuthorId, saveAuthorRegistryRecord } from "../author-registry.ts";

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
        if (!existing || existing.etag !== onlyIf.etagMatches) return null; // CAS lost
      } else if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*") {
        if (existing) return null; // create-if-absent lost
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

function createWaitUntilCtx() {
  const promises = [];
  return {
    promises,
    waitUntil(p) { promises.push(Promise.resolve(p)); },
  };
}

function mkMsg(body, hooks = {}) {
  return {
    id: `msg-${Math.random ? "t" : "t"}-${hooks.tag || Math.floor(Date.now() % 100000)}`,
    timestamp: new Date(),
    attempts: 1,
    body,
    ack() { hooks.onAck?.(); },
    retry(opts) { hooks.onRetry?.(opts); },
  };
}

function slowUpstreamFetch(delayMs = 400) {
  return async () => {
    await new Promise((r) => setTimeout(r, delayMs));
    return new Response("Not Found", { status: 404 });
  };
}

const baseBody = {
  kind: "author_enrich",
  domain: "lease-test-invalid-zzz.example",
  authorName: "Lease Testperson",
  handle: null,
  enqueuedAt: new Date().toISOString(),
};

describe("same-author enrichment lease", () => {
  it("concurrent incomplete_revalidate reschedules instead of entering enrichment while first pass in flight", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    globalThis.fetch = slowUpstreamFetch();
    let secondRetried = null;
    let secondAcked = false;
    try {
      const first = handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "cold_start" })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      await new Promise((r) => setTimeout(r, 100)); // first enrichment now in flight, lease held
      const second = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "incomplete_revalidate" }, {
          onRetry: (o) => { secondRetried = o || true; },
          onAck: () => { secondAcked = true; },
        })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      await first;
      assert.equal(second.succeeded, 0, "second invocation must not complete enrichment");
      assert.equal(second.retried, 1, "second invocation must be requeued via batch retry path");
      assert.ok(secondRetried, "message.retry() must be invoked for the overlapping delivery");
      assert.equal(secondAcked, false);
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("crashed-worker fresh lease suppresses revalidation; stale lease beyond TTL permits it", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    globalThis.fetch = slowUpstreamFetch(10);
    try {
      const authorId = await computeCompositeAuthorId(baseBody.domain, baseBody.authorName, false, null);
      const leaseKey = `authors/enrich-leases/v1/${authorId}.json`;
      // fresh crash residue
      await bucket.put(leaseKey, JSON.stringify({ token: "dead-worker", started_ms: Date.now(), trigger: "cold_start" }));
      const fresh = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "incomplete_revalidate" })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      assert.equal(fresh.retried, 1, "fresh crash lease must suppress overlap");
      assert.equal(fresh.succeeded, 0);
      // stale crash residue (31min old)
      await bucket.delete(leaseKey);
      await bucket.put(leaseKey, JSON.stringify({ token: "dead-worker", started_ms: Date.now() - 31 * 60 * 1000, trigger: "cold_start" }));
      const stale = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "incomplete_revalidate" })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      assert.equal(stale.retried, 0, "stale lease must not permanently suppress revalidation");
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("incomplete_revalidate skips exhausted terminal record without entering enrichment", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    let upstreamCalls = 0;
    globalThis.fetch = async () => { upstreamCalls += 1; return new Response("Not Found", { status: 404 }); };
    try {
      const authorId = await computeCompositeAuthorId(baseBody.domain, baseBody.authorName, false, null);
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: bucket },
        {
          schema_version: 2,
          author_id: authorId,
          domain: baseBody.domain,
          display_name: baseBody.authorName,
          normalized_name: "lease testperson",
          is_personal_site: false,
          avatar_source_url: null,
          avatar_r2_key: null,
          bio: null,
          profile_url: null,
          feed_url: null,
          same_as: [],
          article_count: 0,
          fetched_page_urls: [],
          next_archive_urls: [],
          source: "test",
          enrichment_layer: "complete",
          enrichment_status: "completed",
          identity_conflict: false,
          bibliography_exhausted: true,
          bibliography_discovery_version: 6,
          bibliography_precision_version: 5,
          avatar_source_url: "https://cdn.example/avatar.jpg",
          articles: [{ title: "t", url: "https://lease-test-invalid-zzz.example/a1", content_kind: "article" }],
          cross_platform_evidence: [],
          cached_at: nowIso,
          updated_at: nowIso,
        },
        {}
      );
      const before = upstreamCalls;
      const result = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, authorId, trigger: "incomplete_revalidate" })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      assert.equal(result.retried, 0, "exhausted terminal record must not requeue");
      // Strict zero-upstream proof: the terminal freshness gate short-circuits BEFORE any
      // enrichment network activity — a full enrichment execution would issue fetches.
      assert.equal(upstreamCalls, before, "exhausted terminal skip must make zero upstream fetch calls");
      assert.equal(upstreamCalls, 0, "no upstream fetch at all in the exhausted-skip path");
      const leaseKeys = [...bucket.store.keys()].filter((k) => k.startsWith("authors/enrich-leases/"));
      assert.equal(leaseKeys.length, 0, "no lease acquisition needed for terminal skip");
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
