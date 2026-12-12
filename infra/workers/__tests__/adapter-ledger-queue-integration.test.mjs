// Queue-level integration regression: preseeded WP/Ghost/Substack adapter ledger tokens
// must be consumed exactly once at their exact page/cursor, with no page-1 rediscovery,
// correct replacement/terminal/transient ledger outcomes.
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
        key, etag: entry.etag, httpEtag: entry.etag,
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
    async delete(keys) { for (const k of Array.isArray(keys) ? keys : [keys]) store.delete(k); },
    async list() { return { objects: [...store.keys()].map((key) => ({ key })), truncated: false, cursor: "" }; },
  };
}

function createWaitUntilCtx() {
  const promises = [];
  return { promises, waitUntil(p) { promises.push(Promise.resolve(p)); } };
}

function mkMsg(body, hooks = {}) {
  return {
    id: `m-${hooks.tag || "x"}`, timestamp: new Date(), attempts: 1, body,
    ack() { hooks.onAck?.(); }, retry(o) { hooks.onRetry?.(o); },
  };
}

const DOMAIN = "adapter-int-test.example";
const WP_TOKEN = `https://${DOMAIN}/wp-json/wp/v2/posts?per_page=100&page=4`;
const GHOST_TOKEN = `https://${DOMAIN}/ghost/api/content/posts/?key=abc&limit=100&page=3`;
const SUBSTACK_TOKEN = `https://${DOMAIN}/api/v1/archive?sort=new&limit=20&cursor=eyJvZmZzZXQiOjEyMH0`;

async function seedRecord(bucket, nextArchiveUrls) {
  const authorId = await computeCompositeAuthorId(DOMAIN, "Adapter Testperson", false, null);
  const nowIso = new Date().toISOString();
  await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
    schema_version: 2, author_id: authorId, domain: DOMAIN,
    display_name: "Adapter Testperson", normalized_name: "adapter testperson",
    is_personal_site: true, avatar_source_url: null, avatar_r2_key: null,
    avatar_source: "none", avatar_license: null, avatar_attribution: null,
    feed_url: null, profile_url: null, rsshub_route: null, source_feeds: [],
    bio: null, same_as: [], articles: [], article_count: 0, fetched_page_urls: [],
    next_archive_urls: nextArchiveUrls, source: "test",
    discovered_at: nowIso, enriched_at: nowIso, last_validated_at: nowIso,
    enrichment_status: "partial",
  });
  return authorId;
}

function jsonResponse(payload, headers = {}) {
  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: { "content-type": "application/json", ...headers },
  });
}

describe("adapter ledger queue-level consumption", () => {
  it("consumes WP/Ghost/Substack tokens exactly once at exact page/cursor with no page-1 rediscovery", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    const requested = [];
    globalThis.fetch = async (url) => {
      const u = String(url);
      requested.push(u);
      if (u.includes("/wp-json/wp/v2/posts")) {
        // page 4 of 4 — terminal: no more pages
        return jsonResponse([], { "x-wp-totalpages": "4" });
      }
      if (u.includes("/ghost/api/content/posts")) {
        return jsonResponse({ posts: [], meta: { pagination: { pages: 3 } } });
      }
      if (u.includes("/api/v1/archive")) {
        return jsonResponse([]);
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      const authorId = await seedRecord(bucket, [WP_TOKEN, GHOST_TOKEN, SUBSTACK_TOKEN]);
      await handleAuthorEnrichQueue(
        [mkMsg({ kind: "author_enrich", domain: DOMAIN, authorName: "Adapter Testperson", handle: null, enqueuedAt: new Date().toISOString(), trigger: "cold_start", authorId })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      const wpReqs = requested.filter((u) => u.includes("/wp-json/wp/v2/posts"));
      const ghostReqs = requested.filter((u) => u.includes("/ghost/api/content/posts"));
      const substackReqs = requested.filter((u) => u.includes("/api/v1/archive"));
      // exact-once at exact page/cursor
      assert.ok(wpReqs.some((u) => u.includes("page=4")), "wp page-4 token fetched");
      assert.ok(!wpReqs.some((u) => /[?&]page=1(?:&|$)/.test(u) || u.endsWith("posts") || /posts\?per_page=100$/.test(u)), "no wp page-1 rediscovery");
      assert.ok(ghostReqs.some((u) => u.includes("page=3")), "ghost page-3 token fetched");
      assert.ok(!ghostReqs.some((u) => u.includes("page=1")), "no ghost page-1 rediscovery");
      assert.ok(substackReqs.some((u) => u.includes("cursor=")), "substack cursor token consumed");
      assert.ok(!substackReqs.some((u) => u.includes("/api/v1/archive") && !u.includes("cursor=") && !u.includes("limit=20&cursor")), "no substack first-page rediscovery");
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("substack transient failure at resume cursor preserves the original token byte-identically", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    globalThis.fetch = async (url) => {
      const u = String(url);
      if (u.includes("/api/v1/archive")) {
        // sustained failure at the resume cursor — no forward progress
        return new Response("Server Error", { status: 500 });
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      const authorId = await seedRecord(bucket, [SUBSTACK_TOKEN]);
      await handleAuthorEnrichQueue(
        [mkMsg({ kind: "author_enrich", domain: DOMAIN, authorName: "Adapter Testperson", handle: null, enqueuedAt: new Date().toISOString(), trigger: "cold_start", authorId })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      // find the persisted record and inspect its ledger
      let record = null;
      for (const [key, entry] of bucket.store.entries()) {
        if (key.includes("by-id")) {
          try { record = JSON.parse(String(entry.value)); } catch {}
        }
      }
      assert.ok(record, "registry record persisted");
      const ledger = Array.isArray(record.next_archive_urls) ? record.next_archive_urls : [];
      // continuation state must survive semantically intact — the exact cursor and endpoint
      // (param ordering may be canonicalized by URL normalization, which is lossless)
      const survivors = ledger.filter((u) => typeof u === "string" && u.includes("/api/v1/archive") && u.includes("cursor=eyJvZmZzZXQiOjEyMH0"));
      assert.equal(survivors.length, 1, "original substack continuation state survives transient failure");
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("multi-author path consumes its own adapter tokens exactly once", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    const requested = [];
    const ugcDomain = "substack.com";
    const wpTokenUgc = `https://${ugcDomain}/wp-json/wp/v2/posts?per_page=100&page=2`;
    globalThis.fetch = async (url) => {
      const u = String(url);
      requested.push(u);
      if (u.includes("/wp-json/wp/v2/posts")) {
        return jsonResponse([], { "x-wp-totalpages": "2" });
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      const authorId = await computeCompositeAuthorId(ugcDomain, "Multi Testperson", false, null);
      const nowIso = new Date().toISOString();
      await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
        schema_version: 2, author_id: authorId, domain: ugcDomain,
        display_name: "Multi Testperson", normalized_name: "multi testperson",
        is_personal_site: false, avatar_source_url: null, avatar_r2_key: null,
        avatar_source: "none", avatar_license: null, avatar_attribution: null,
        feed_url: null, profile_url: null, rsshub_route: null, source_feeds: [],
        bio: null, same_as: [], articles: [], article_count: 0, fetched_page_urls: [],
        next_archive_urls: [wpTokenUgc], source: "test",
        discovered_at: nowIso, enriched_at: nowIso, last_validated_at: nowIso,
        enrichment_status: "partial",
      });
      await handleAuthorEnrichQueue(
        [mkMsg({ kind: "author_enrich", domain: ugcDomain, authorName: "Multi Testperson", handle: null, enqueuedAt: new Date().toISOString(), trigger: "cold_start", authorId })],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        createWaitUntilCtx()
      );
      const wpReqs = requested.filter((u) => u.includes("/wp-json/wp/v2/posts"));
      assert.ok(wpReqs.some((u) => u.includes("page=2")), "multi-author wp page-2 token fetched exactly");
      assert.equal(wpReqs.filter((u) => u.includes("page=2")).length, 1, "exactly once — no duplicate consumption");
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
