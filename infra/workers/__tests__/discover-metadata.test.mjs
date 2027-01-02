import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  CURATED_DISCOVER_SOURCES,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import {
  DISCOVER_CATALOG_R2_KEY,
  discoverMetadataNeedsEnrichment,
  enqueueDiscoverMetadataTasks,
  prepareDiscoverMetadataTasks,
  handleDiscoverMetadataEnrichQueue,
} from "../discover-metadata.ts";
import { sha256Hex } from "../r2-cache.ts";

function makeCasMemoryR2Bucket() {
  const store = new Map();
  let version = 0;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        async text() {
          return entry.raw;
        },
        async json() {
          return JSON.parse(entry.raw);
        },
      };
    },
    async put(key, value, options = {}) {
      const existing = store.get(key);
      const onlyIf = options.onlyIf;
      if (onlyIf?.etagMatches && existing?.etag !== onlyIf.etagMatches) return null;
      if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*" && existing) return null;
      version += 1;
      const etag = `test-etag-${version}`;
      store.set(key, { raw: typeof value === "string" ? value : String(value), etag });
      return { key, etag };
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
  };
}

function makeMemoryQueue() {
  const batches = [];
  return {
    batches,
    messages: () => batches.flat().map((entry) => entry.body),
    async send(message) {
      batches.push([{ body: message }]);
    },
    async sendBatch(messages) {
      batches.push(Array.from(messages));
    },
  };
}

function makePng(width, height) {
  const bytes = new Uint8Array(64);
  bytes.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
  bytes[16] = (width >>> 24) & 0xff;
  bytes[17] = (width >>> 16) & 0xff;
  bytes[18] = (width >>> 8) & 0xff;
  bytes[19] = width & 0xff;
  bytes[20] = (height >>> 24) & 0xff;
  bytes[21] = (height >>> 16) & 0xff;
  bytes[22] = (height >>> 8) & 0xff;
  bytes[23] = height & 0xff;
  return bytes;
}

function catalogItem(canonicalUrl, overrides = {}) {
  return {
    id: `id-${canonicalUrl}`,
    canonical_url: canonicalUrl,
    title: "Feed supplied title",
    summary: "A substantive essay summary supplied by the source feed.",
    author_name: "Example Publisher",
    author_slug: "example-publisher",
    source_slug: "example-source",
    source_name: "Example Publisher",
    source_domain: new URL(canonicalUrl).hostname.replace(/^www\./, ""),
    cover_image_url: null,
    detected_language: "en",
    topics: ["tech"],
    reading_time_minutes: 8,
    word_count: 1800,
    published_at: null,
    quality_weight: 0.9,
    content_kind: "article",
    rights_state: "metadata_only",
    ...overrides,
  };
}

describe("Discover persistent metadata enrichment queue", () => {
  it("refresh does not inline-probe covers and enqueues deterministic domain-grouped persistent tasks", async () => {
    resetDiscoverCacheForTests();
    const bucket = makeCasMemoryR2Bucket();
    const queue = makeMemoryQueue();
    const originalFetch = globalThis.fetch;
    const imageFetches = [];
    const source = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "quanta-magazine");
    const feedFor = (n) => `<?xml version="1.0"?><rss version="2.0"><channel><title>Example ${n}</title>
      <item><title>Essay ${n}</title><link>https://publisher${n}.example/story-${n}?utm_source=x</link><pubDate>Tue, 08 Dec 2026 09:00:00 GMT</pubDate><description>Substantive essay description ${n}.</description></item>
      </channel></rss>`;
    const sources = [1, 2, 3, 4].map((n) => ({
      ...source,
      slug: `example-${n}`,
      name: `Example ${n}`,
      domain: `publisher${n}.example`,
      feedUrl: `https://publisher${n}.example/feed.xml`,
    }));
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (/\.jpg|\.png/.test(target)) imageFetches.push(target);
      const feedNo = /publisher(\d)\.example\/feed\.xml/.exec(target)?.[1];
      if (feedNo) {
        return new Response(feedFor(feedNo), { status: 200, headers: { "content-type": "application/rss+xml" } });
      }
      return new Response("Not found", { status: 404 });
    };
    try {
      const snapshot = await refreshDiscoverCatalog(
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
        undefined,
        sources,
        { dailyRunDate: "2026-12-09" }
      );
      assert.equal(imageFetches.length, 0, "daily refresh must not synchronously probe/rescue images");
      assert.ok(queue.batches.length > 0, "metadata tasks must be queued");
      const metadataMessages = queue.messages().filter((message) => message.kind === "discover_metadata_enrich");
      const queuedItems = metadataMessages.flatMap((message) => message.items || []);
      assert.equal(queuedItems.length, snapshot.item_count);
      assert.ok(queuedItems.every((item) => /^[a-f0-9]{64}$/.test(item.task_key)));
      for (const message of metadataMessages) {
        const hosts = new Set(message.items.map((item) => new URL(item.canonical_url).hostname));
        assert.equal(hosts.size, 1, "each queue batch must be domain-grouped for origin rate limiting");
      }
      const persisted = JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw);
      assert.ok(persisted.items.every((item) => item.metadata_enrichment_state === "queued"));
    } finally {
      globalThis.fetch = originalFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("RSS-only applies before metadata dispatch, to old deliveries, and across redirect hops",async t=>{
    const bucket=makeCasMemoryR2Bucket(),queue=makeMemoryQueue();
    const env={CONTENT_BUCKET:bucket,IMPORT_QUEUE:queue};
    const entries=["https://letters.substack.com/p/item","https://www.lennysnewsletter.com/p/item",
      "https://example.org/p/item","https://ordinary.example/post"].map(u=>catalogItem(u));
    await bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({items:entries}));
    await enqueueDiscoverMetadataTasks(env,entries,"2026-12-13");
    const pending=queue.messages().filter(m=>m.kind==="discover_metadata_enrich");
    assert.deepEqual(pending.flatMap(m=>m.items.map(i=>i.canonical_url)).sort(),entries.slice(2).map(i=>i.canonical_url));
    await bucket.put("discover/rss-only/v1.json",JSON.stringify(["example.org"]));
    const requests=[];
    t.mock.method(globalThis,"fetch",async input=>{
      requests.push(String(input));
      return new Response(null,{status:302,headers:{location:entries[2].canonical_url}});
    });
    const ack=[];
    await handleDiscoverMetadataEnrichQueue(pending.map(body=>({body,attempts:1,ack(){ack.push(body);},
      retry(){assert.fail("RSS-only is terminal");}})),env);
    assert.deepEqual(requests,[entries[3].canonical_url]);
    assert.equal(ack.length,pending.length);
    assert.equal((await (await bucket.get(DISCOVER_CATALOG_R2_KEY)).json()).items[2].metadata_completed_at,undefined);
  });

  for (const summary of ["", "Scored summary for an investigative article with verified sources."]) {
    it("late metadata preserves Jev inputs in the latest catalog even during a CAS conflict "+summary.length, async t => {
      const bucket = makeCasMemoryR2Bucket(), queue = makeMemoryQueue();
      const url = "https://publisher.example/story";
      const item = catalogItem(url,{summary:""});
      const env = {CONTENT_BUCKET:bucket,IMPORT_QUEUE:queue};
      await bucket.put(DISCOVER_CATALOG_R2_KEY, JSON.stringify({items:[item]}));
      await enqueueDiscoverMetadataTasks(env,[item],"2026-12-13");
      const body = queue.messages()[0];
      const put = bucket.put.bind(bucket);
      let raced = false;
      bucket.put = async (key,value,options) => {
        if (!raced && key===DISCOVER_CATALOG_R2_KEY) {
          raced=true;
          await put(key,JSON.stringify({items:[{...item,jev_assessed:true,jev_evidence_hash:"a".repeat(64),
            title:"Title approved while the cover task was running",summary}]}));
        }
        return put(key,value,options);
      };
      t.mock.method(globalThis,"fetch",async () => new Response(`<html><head>
        <title>Byline misidentified as page title</title>
        <meta property="og:description" content="Do not add this description to a title-only decision.">
        <meta name="author" content="Jane Reporter"></head><body><article>${"report ".repeat(150)}</article></body></html>`,
        {headers:{"Content-Type":"text/html"}}));
      let acked=false;
      await handleDiscoverMetadataEnrichQueue([{body,attempts:1,ack(){acked=true;},retry(){assert.fail("unexpected retry");}}],env);
      const [stored]=(await (await bucket.get(DISCOVER_CATALOG_R2_KEY)).json()).items;
      assert.ok(acked&&raced);
      assert.equal(stored.title,"Title approved while the cover task was running");
      assert.equal(stored.summary,summary);
      assert.equal(stored.author_name,"Jane Reporter");
      assert.equal(stored.jev_evidence_hash,"a".repeat(64));
      assert.ok(stored.metadata_completed_at);
    });
  }

  it("consumer uses shared origin metadata extraction, CAS-patches the catalog, and duplicate delivery is idempotent", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const queue = makeMemoryQueue();
    const canonicalUrl = "https://publisher.example/articles/deep-dive";
    const item = catalogItem(canonicalUrl);
    const snapshot = {
      version: 1,
      generated_at: "2026-12-09T05:00:00.000Z",
      daily_run_date: "2026-12-09",
      items: [item],
      item_count: 1,
    };
    await bucket.put(DISCOVER_CATALOG_R2_KEY, JSON.stringify(snapshot));

    const articleHtml = `<!doctype html><html lang="en"><head>
      <title>Origin Deep Dive Title</title>
      <link rel="canonical" href="${canonicalUrl}" />
      <meta property="og:title" content="Origin Deep Dive Title" />
      <meta name="author" content="Jane Reporter" />
      <meta property="og:description" content="Origin supplied description." />
      <meta property="article:published_time" content="2026-12-08T10:00:00Z" />
      <meta property="og:image" content="https://images.example/cover.png" />
      </head><body></body></html>`;
    const originalFetch = globalThis.fetch;
    let articleFetches = 0;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === canonicalUrl) {
        articleFetches += 1;
        return new Response(articleHtml, { status: 200, headers: { "content-type": "text/html" } });
      }
      if (target === "https://images.example/cover.png") {
        return new Response(makePng(640, 360), { status: 200, headers: { "content-type": "image/png" } });
      }
      return new Response("Not found", { status: 404 });
    };

    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const makeMessage = () => ({
      id: "msg-1",
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-1",
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() {
        this.acked = true;
      },
      retry() {
        this.retried = true;
      },
    });

    try {
      const first = makeMessage();
      await handleDiscoverMetadataEnrichQueue(
        [first],
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://backend.example" },
        undefined
      );
      assert.equal(first.acked, true);
      assert.equal(first.retried, false);
      const patched = JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items[0];
      assert.equal(patched.title, "Origin Deep Dive Title");
      assert.equal(patched.author_name, "Jane Reporter");
      assert.equal(patched.published_at, "2026-12-08T10:00:00.000Z");
      assert.equal(patched.cover_image_url, "https://images.example/cover.png");
      assert.equal(patched.cover_image_width, 640);
      assert.equal(patched.cover_image_height, 360);
      assert.equal(patched.cover_image_probed, true);
      assert.equal(patched.metadata_enrichment_state, "succeeded");
      assert.equal(typeof patched.metadata_completed_at, "string");
      assert.equal(articleFetches, 1);

      const second = makeMessage();
      second.attempts = 2;
      await handleDiscoverMetadataEnrichQueue(
        [second],
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://backend.example" },
        undefined
      );
      assert.equal(second.acked, true);
      assert.equal(second.retried, false);
      assert.equal(articleFetches, 1, "at-least-once duplicate must hit the terminal task ledger, not refetch");
      const syncKeys = queue
        .messages()
        .filter((message) => message.kind === "discover_catalog_pg_sync")
        .map((message) => message.sync_key);
      assert.deepEqual(syncKeys, ["metadata:batch-1:attempt:1", "metadata:batch-1:attempt:2"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("bot-challenge metadata remains access-restricted while preserving evidenced title and reachable cover", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const canonicalUrl = "https://www.bloomberg.com/news/articles/2026-12-09/example-story";
    await bucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-09T05:00:00.000Z", items: [catalogItem(canonicalUrl)], item_count: 1 })
    );
    const articleHtml = `<!doctype html><html lang="en"><head>
      <title>Bloomberg - Are you a robot?</title>
      <link rel="canonical" href="${canonicalUrl}" />
      <meta property="og:title" content="Real Bloomberg Story Title" />
      <meta name="author" content="Jane Bloomberg" />
      <meta property="og:description" content="Publisher supplied story description." />
      <meta property="article:published_time" content="2026-12-09T10:00:00Z" />
      <meta property="og:image" content="https://images.example/bloomberg-cover.png" />
      </head><body><main>
      <h1>Are you a robot?</h1>
      <p>We've detected unusual activity from your computer network.</p>
      <p>To continue, please click the box below to let us know you're not a robot.</p>
      <p>Please make sure your browser supports JavaScript and cookies.</p>
      </main></body></html>`;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === canonicalUrl) return new Response(articleHtml, { status: 200, headers: { "content-type": "text/html" } });
      if (target === "https://images.example/bloomberg-cover.png") {
        return new Response(makePng(1200, 800), { status: 200, headers: { "content-type": "image/png" } });
      }
      return new Response("Not found", { status: 404 });
    };
    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const message = {
      id: "msg-botwall",
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-botwall",
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };

    try {
      await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
      assert.equal(message.acked, true);
      assert.equal(message.retried, false);
      const patched = JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items[0];
      assert.equal(patched.metadata_enrichment_state, "access_restricted");
      assert.equal(patched.metadata_failure_reason, "bot_challenge_shell");
      assert.equal(patched.title, "Real Bloomberg Story Title");
      assert.equal(patched.author_name, "Jane Bloomberg");
      assert.equal(patched.cover_image_url, "https://images.example/bloomberg-cover.png");
      assert.equal(patched.cover_image_probed, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("transient origin failure is retryable with backoff instead of being marked terminal-empty", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const canonicalUrl = "https://publisher.example/articles/transient";
    await bucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-09T05:00:00.000Z", items: [catalogItem(canonicalUrl)], item_count: 1 })
    );
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("server error", { status: 500 });
    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const message = {
      id: "msg-retry",
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-retry",
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retryOptions: null,
      ack() {
        this.acked = true;
      },
      retry(options) {
        this.retryOptions = options || {};
      },
    };
    try {
      await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
      assert.equal(message.acked, false);
      assert.equal(message.retryOptions.delaySeconds, 60);
      const patched = JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items[0];
      assert.equal(patched.metadata_enrichment_state, "retryable_failed");
      assert.equal(patched.cover_image_url, null);
      assert.equal(patched.cover_image_probed, undefined);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("terminal/retry metadata states suppress duplicate work until their backoff expires", () => {
    const item = catalogItem("https://publisher.example/articles/state");
    assert.equal(discoverMetadataNeedsEnrichment(item), true);
    item.metadata_enrichment_state = "succeeded";
    item.metadata_next_retry_at = new Date(Date.now() + 60_000).toISOString();
    assert.equal(discoverMetadataNeedsEnrichment(item), false);
    item.metadata_enrichment_state = "retryable_failed";
    assert.equal(discoverMetadataNeedsEnrichment(item), false);
    item.metadata_next_retry_at = new Date(Date.now() - 60_000).toISOString();
    assert.equal(discoverMetadataNeedsEnrichment(item), true);
  });

  it("enqueue helper chunks large domain groups without fixed 18/150 backlog slices", async () => {
    const queue = makeMemoryQueue();
    const items = Array.from({ length: 20 }, (_, index) =>
      catalogItem(`https://same-host.example/articles/${index}`)
    );
    const count = await enqueueDiscoverMetadataTasks({ IMPORT_QUEUE: queue }, items, "2026-12-09", undefined);
    assert.equal(count, 20);
    assert.equal(queue.messages().length, 4);
    assert.deepEqual(queue.messages().map((message) => message.items.length), [6, 6, 6, 2]);
    assert.ok(queue.messages().every((message) => message.kind === "discover_metadata_enrich"));
  });


  it("scales fixed 420 and 700 raw-candidate fixtures without fixed backlog slicing", async () => {
    for (const count of [420, 700]) {
      const queue = makeMemoryQueue();
      const items = Array.from({ length: count }, (_, index) =>
        catalogItem(`https://publisher-${index}.example/articles/daily-${index}`)
      );
      const prepared = await prepareDiscoverMetadataTasks({ IMPORT_QUEUE: queue }, items, "2026-12-10", undefined);
      assert.equal(prepared.candidateCount, count);
      await prepared.send();
      const messages = queue.messages().filter((message) => message.kind === "discover_metadata_enrich");
      assert.equal(messages.flatMap((message) => message.items).length, count);
      assert.ok(messages.every((message) => message.items.length <= 6));
      assert.ok(messages.every((message) => ![18, 150].includes(message.items.length) || count === message.items.length));
      const queuedItems = messages.flatMap((message) => message.items);
      assert.equal(new Set(queuedItems.map((item) => item.task_key)).size, count);
      assert.equal(items.every((item) => item.metadata_enrichment_state === "queued"), true);
    }
  });

  it("scales the current 343-item metadata backlog in domain-grouped bounded batches", async () => {
    const queue = makeMemoryQueue();
    const items = Array.from({ length: 343 }, (_, index) => {
      const hostIndex = Math.floor(index / 7);
      return catalogItem(`https://backlog-${hostIndex}.example/articles/${index % 7}`);
    });
    const prepared = await prepareDiscoverMetadataTasks({ IMPORT_QUEUE: queue }, items, "2026-12-10", undefined);
    assert.equal(prepared.candidateCount, 343);
    await prepared.send();
    const messages = queue.messages().filter((message) => message.kind === "discover_metadata_enrich");
    assert.equal(messages.length, 98, "49 domains x seven items must become two six-max groups per domain");
    assert.equal(messages.flatMap((message) => message.items).length, 343);
    assert.deepEqual(
      messages.slice(0, 4).map((message) => message.items.length),
      [6, 1, 6, 1]
    );
    assert.ok(messages.every((message) => message.items.length <= 6));
    assert.ok(messages.every((message) => message.items.length !== 18 && message.items.length !== 150));
  });


  it("conditional leases make simultaneous multi-instance delivery fetch each origin once", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const canonicalUrl = "https://publisher.example/articles/multi-instance";
    await bucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-09T05:00:00.000Z", items: [catalogItem(canonicalUrl)], item_count: 1 })
    );
    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const html = `<html><head><title>Multi Instance Origin</title><meta name="author" content="Jane Reporter"></head><body><article>${"longform ".repeat(120)}</article></body></html>`;
    const originalFetch = globalThis.fetch;
    let articleFetches = 0;
    globalThis.fetch = async () => {
      articleFetches += 1;
      return new Response(html, { status: 200, headers: { "content-type": "text/html" } });
    };
    const makeMessage = (id) => ({
      id,
      timestamp: new Date(),
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: `batch-${id}`,
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    });
    const first = makeMessage("one");
    const second = makeMessage("two");
    try {
      await Promise.all([
        handleDiscoverMetadataEnrichQueue([first], { CONTENT_BUCKET: bucket }, undefined),
        handleDiscoverMetadataEnrichQueue([second], { CONTENT_BUCKET: bucket }, undefined),
      ]);
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.equal(articleFetches, 1, "simultaneous workers must not duplicate the same deterministic metadata fetch");
    assert.equal(first.acked, true);
    assert.equal(second.acked, true);
  });

  it("expired leases are recovered after a worker crash instead of permanently stuck", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const canonicalUrl = "https://publisher.example/articles/crash-recovery";
    await bucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-09T05:00:00.000Z", items: [catalogItem(canonicalUrl)], item_count: 1 })
    );
    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const nowIso = new Date().toISOString();
    await bucket.put(`discover/metadata-tasks/v1/${taskKey}.json`, JSON.stringify({
      schema_version: 1,
      task_key: taskKey,
      canonical_url: canonicalUrl,
      source_slug: "example-source",
      operation: "origin_metadata_cover",
      status: "leased",
      attempts: 1,
      lease_token: "crashed-worker",
      lease_expires_at_ms: 0,
      next_retry_at_ms: 0,
      failure_reason: null,
      last_run_date: "2026-12-09",
      created_at: nowIso,
      updated_at: nowIso,
    }));
    const originalFetch = globalThis.fetch;
    let articleFetches = 0;
    globalThis.fetch = async () => {
      articleFetches += 1;
      return new Response(`<html><head><title>Recovered Origin</title></head><body><article>${"longform ".repeat(120)}</article></body></html>`, { status: 200, headers: { "content-type": "text/html" } });
    };
    const message = {
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-crash-recovery",
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    try {
      await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.equal(articleFetches, 1);
    assert.equal(message.acked, true);
    const record = JSON.parse(bucket.store.get(`discover/metadata-tasks/v1/${taskKey}.json`).raw);
    assert.equal(record.lease_token, null);
    assert.notEqual(record.status, "leased");
  });

  it("classifies 429/timeout as retryable and 403 as access-restricted terminal state", async () => {
    const cases = [
      { name: "rate-limited", outcome: "retry", expectedState: "retryable_failed", fetchImpl: async () => new Response("rate limited", { status: 429 }) },
      { name: "timeout", outcome: "retry", expectedState: "retryable_failed", fetchImpl: async () => { throw Object.assign(new Error("aborted"), { name: "AbortError" }); } },
      { name: "forbidden", outcome: "ack", expectedState: "access_restricted", fetchImpl: async () => new Response("forbidden", { status: 403 }) },
    ];
    for (const testCase of cases) {
      const bucket = makeCasMemoryR2Bucket();
      const canonicalUrl = `https://publisher.example/articles/${testCase.name}`;
      await bucket.put(
        DISCOVER_CATALOG_R2_KEY,
        JSON.stringify({ version: 1, generated_at: "2026-12-09T05:00:00.000Z", items: [catalogItem(canonicalUrl)], item_count: 1 })
      );
      const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
      const originalFetch = globalThis.fetch;
      globalThis.fetch = testCase.fetchImpl;
      const message = {
        attempts: 1,
        body: {
          kind: "discover_metadata_enrich",
          batch_key: `batch-${testCase.name}`,
          run_date: "2026-12-09",
          queued_at: "2026-12-09T05:00:00.000Z",
          items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
        },
        acked: false,
        retried: false,
        ack() { this.acked = true; },
        retry() { this.retried = true; },
      };
      try {
        await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
      } finally {
        globalThis.fetch = originalFetch;
      }
      assert.equal(message.acked, testCase.outcome === "ack", testCase.name);
      assert.equal(message.retried, testCase.outcome === "retry", testCase.name);
      const patched = JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items[0];
      assert.equal(patched.metadata_enrichment_state, testCase.expectedState, testCase.name);
    }
  });

  it("exhausted transient failures remain queued for transport dead-lettering instead of being acknowledged", async () => {
    const bucket = makeCasMemoryR2Bucket();
    const canonicalUrl = "https://publisher.example/articles/always-failing";
    const taskKey = await sha256Hex(`discover-metadata-v1:${canonicalUrl}`);
    const priorRecord = {
      schema_version: 1,
      task_key: taskKey,
      canonical_url: canonicalUrl,
      source_slug: "example-source",
      operation: "origin_metadata_cover",
      status: "retryable_failed",
      attempts: 4,
      lease_token: null,
      lease_expires_at_ms: 0,
      next_retry_at_ms: 0,
      failure_reason: "origin_timeout",
      last_run_date: "2026-12-09",
      created_at: "2026-12-09T00:00:00.000Z",
      updated_at: "2026-12-09T00:00:00.000Z",
    };
    await bucket.put(`discover/metadata-tasks/v1/${taskKey}.json`, JSON.stringify(priorRecord));
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("upstream failure", { status: 503 });
    const message = {
      attempts: 5,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-exhausted",
        run_date: "2026-12-09",
        queued_at: "2026-12-09T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: canonicalUrl, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    try {
      await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.equal(message.acked, false, "exhausted jobs must not be silently acknowledged");
    assert.equal(message.retried, true, "the queue transport must be allowed to dead-letter the exhausted job");
    const record = JSON.parse(bucket.store.get(`discover/metadata-tasks/v1/${taskKey}.json`).raw);
    assert.equal(record.status, "failed");
  });

  it("coalesces a 10-message (60-item) batch into 1 catalog RMW + 0 extra PG-outbox catalog reads while keeping host access serial", async () => {
    const rawBucket = makeCasMemoryR2Bucket();
    let catalogReads = 0;
    let catalogWrites = 0;
    const bucket = {
      ...rawBucket,
      async get(key) {
        if (key === DISCOVER_CATALOG_R2_KEY) catalogReads += 1;
        return rawBucket.get(key);
      },
      async put(key, value, options) {
        if (key === DISCOVER_CATALOG_R2_KEY) catalogWrites += 1;
        return rawBucket.put(key, value, options);
      },
    };
    const queue = makeMemoryQueue();
    const hosts = ["alpha.example", "beta.example", "gamma.example", "delta.example", "epsilon.example"];
    const items = [];
    const messages = [];
    for (let m = 0; m < 10; m += 1) {
      // Intentionally place the same host in multiple separate queue messages too
      const host = hosts[m % hosts.length];
      const taskItems = [];
      for (let k = 0; k < 6; k += 1) {
        const url = `https://${host}/stories/m${m}-i${k}`;
        items.push(catalogItem(url));
        taskItems.push({
          task_key: await sha256Hex(`discover-metadata-v1:${url}`),
          canonical_url: url,
          source_slug: "example-source",
        });
      }
      messages.push({
        id: `batch-msg-${m}`,
        timestamp: new Date(),
        attempts: 1,
        body: {
          kind: "discover_metadata_enrich",
          batch_key: `batch-${m}`,
          run_date: "2026-12-23",
          queued_at: "2026-12-23T05:00:00.000Z",
          items: taskItems,
        },
        acked: false,
        retried: false,
        ack() { this.acked = true; },
        retry() { this.retried = true; },
      });
    }

    await rawBucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-23T05:00:00.000Z", items, item_count: items.length })
    );

    const activeByHost = new Map();
    const maxInFlightByHost = new Map();
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      const u = new URL(target);
      const cur = (activeByHost.get(u.host) || 0) + 1;
      activeByHost.set(u.host, cur);
      maxInFlightByHost.set(u.host, Math.max(maxInFlightByHost.get(u.host) || 0, cur));
      await new Promise((r) => setTimeout(r, 1));
      activeByHost.set(u.host, cur - 1);
      return new Response(
        `<!doctype html><html lang="en"><head><title>Updated ${u.pathname}</title><meta name="author" content="Staff Writer"></head><body></body></html>`,
        { status: 200, headers: { "content-type": "text/html" } }
      );
    };

    try {
      await handleDiscoverMetadataEnrichQueue(
        messages,
        { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://backend.example" },
        undefined
      );
    } finally {
      globalThis.fetch = originalFetch;
    }

    assert.equal(catalogReads, 1, "entire 60-item batch + 10 PG outboxes must read discover/catalog_v1.json exactly once");
    assert.equal(catalogWrites, 1, "entire 60-item batch must write discover/catalog_v1.json exactly once");
    for (const host of hosts) {
      assert.equal(maxInFlightByHost.get(host), 1, `host ${host} must stay strictly serial across messages`);
    }
    assert.ok(messages.every((m) => m.acked && !m.retried));
    const storedSnapshot = JSON.parse(rawBucket.store.get(DISCOVER_CATALOG_R2_KEY).raw);
    assert.equal(storedSnapshot.items.length, 60);
    assert.ok(storedSnapshot.items.every((it) => it.metadata_enrichment_state === "no_cover" && it.author_name === "Staff Writer"));
    const syncMsgs = queue.messages().filter((m) => m.kind === "discover_catalog_pg_sync");
    assert.equal(syncMsgs.length, 10);
    const outbox0 = JSON.parse(rawBucket.store.get(`discover/pg_sync_outbox/${encodeURIComponent(syncMsgs[0].sync_key)}.json`).raw);
    assert.equal(outbox0.captured_items.length, 6);
    assert.ok(outbox0.captured_items.every((it) => it.author_name === "Staff Writer"));
  });

  it("retries staged tasks as catalog_patch_failed when batched catalog CAS exhausts", async () => {
    const rawBucket = makeCasMemoryR2Bucket();
    const url = "https://cas-fail.example/story-1";
    const taskKey = await sha256Hex(`discover-metadata-v1:${url}`);
    await rawBucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-23T05:00:00.000Z", items: [catalogItem(url)], item_count: 1 })
    );
    const bucket = {
      ...rawBucket,
      async get(key) { return rawBucket.get(key); },
      async put(key, value, options) {
        if (key === DISCOVER_CATALOG_R2_KEY) return null; // force persistent CAS mismatch
        return rawBucket.put(key, value, options);
      },
    };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response(`<html><head><title>Story Title Long</title></head><body></body></html>`, {
        status: 200,
        headers: { "content-type": "text/html" },
      });
    const message = {
      attempts: 1,
      body: {
        kind: "discover_metadata_enrich",
        batch_key: "batch-cas-fail",
        run_date: "2026-12-23",
        queued_at: "2026-12-23T05:00:00.000Z",
        items: [{ task_key: taskKey, canonical_url: url, source_slug: "example-source" }],
      },
      acked: false,
      retried: false,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    try {
      await handleDiscoverMetadataEnrichQueue([message], { CONTENT_BUCKET: bucket }, undefined);
    } finally {
      globalThis.fetch = originalFetch;
    }
    assert.equal(message.acked, false);
    assert.equal(message.retried, true);
    const record = JSON.parse(rawBucket.store.get(`discover/metadata-tasks/v1/${taskKey}.json`).raw);
    assert.equal(record.status, "retryable_failed");
    assert.equal(record.failure_reason, "catalog_patch_failed");
  });

  it("all-terminal duplicate batch with PG sync reads catalog_v1.json at most once across all messages", async () => {
    const rawBucket = makeCasMemoryR2Bucket();
    let catalogReads = 0;
    const bucket = {
      ...rawBucket,
      async get(key) {
        if (key === DISCOVER_CATALOG_R2_KEY) catalogReads += 1;
        return rawBucket.get(key);
      },
      async put(key, value, options) { return rawBucket.put(key, value, options); },
    };
    const queue = makeMemoryQueue();
    const urls = ["https://dup-a.example/s1", "https://dup-b.example/s2"];
    await rawBucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({ version: 1, generated_at: "2026-12-23T05:00:00.000Z", items: urls.map((u) => catalogItem(u)), item_count: 2 })
    );
    const futureRetry = Date.now() + 86_400_000;
    const messages = [];
    for (let i = 0; i < urls.length; i += 1) {
      const taskKey = await sha256Hex(`discover-metadata-v1:${urls[i]}`);
      await rawBucket.put(
        `discover/metadata-tasks/v1/${taskKey}.json`,
        JSON.stringify({
          schema_version: 1,
          task_key: taskKey,
          canonical_url: urls[i],
          source_slug: "example-source",
          operation: "origin_metadata_cover",
          status: "succeeded",
          attempts: 1,
          lease_token: null,
          lease_expires_at_ms: 0,
          next_retry_at_ms: futureRetry,
          failure_reason: null,
          last_run_date: "2026-12-23",
          created_at: "2026-12-23T05:00:00.000Z",
          updated_at: "2026-12-23T05:00:00.000Z",
        })
      );
      messages.push({
        attempts: 2,
        body: {
          kind: "discover_metadata_enrich",
          batch_key: `dup-batch-${i}`,
          run_date: "2026-12-23",
          queued_at: "2026-12-23T05:00:00.000Z",
          items: [{ task_key: taskKey, canonical_url: urls[i], source_slug: "example-source" }],
        },
        acked: false,
        retried: false,
        ack() { this.acked = true; },
        retry() { this.retried = true; },
      });
    }
    await handleDiscoverMetadataEnrichQueue(
      messages,
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, BACKEND_ORIGIN: "https://backend.example" },
      undefined
    );
    assert.ok(messages.every((m) => m.acked && !m.retried));
    assert.equal(catalogReads, 1, "all-skipped multi-message batch must read catalog_v1.json once total");
    assert.equal(queue.messages().filter((m) => m.kind === "discover_catalog_pg_sync").length, 2);
  });

});

for (const path of ["2026/12/news", "stories/67", "essay-title"]) {
  for (const slash of [true, false]) {
    it("metadata uses the feed permalink without changing the deduplication key for " + path + " slash=" + slash,async t=>{
      const bucket=makeCasMemoryR2Bucket(), queue=makeMemoryQueue();
      const url="https://journal.example.org/" + path;
      const item=catalogItem(url,{feed_trailing_slash:slash});
      const env={CONTENT_BUCKET:bucket,IMPORT_QUEUE:queue};
      const run=new Date().toISOString().slice(0,10);
      const result=await prepareDiscoverMetadataTasks(env,[item],run);
      await bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({version:1,daily_run_date:run,items:[item]}));
      await result.send();
      const task=queue.messages()[0].items[0];
      assert.equal(task.task_key,await sha256Hex("discover-metadata-v1:"+url));
      assert.equal(task.canonical_url,url);
      assert.equal(Boolean(task.feed_trailing_slash), slash);
      const seen=[];
      t.mock.method(globalThis,"fetch",async input=>{
        seen.push(typeof input==="string"?input:input.url||String(input));
        return new Response('<html><head><title>Updated title from the same page</title></head><body><p>Open article</p></body></html>',{headers:{"Content-Type":"text/html"}});
      });
      const message={body:queue.messages()[0],attempts:1,ack(){this.done=true;},retry(){this.retryIssued=true;}};
      await handleDiscoverMetadataEnrichQueue([message],env);
      assert.equal(message.done,true);
      assert.deepEqual(seen,[slash ? url + "/" : url]);
      const stored=JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items;
      assert.equal(stored[0].canonical_url,url);
    });
  }
}

it("metadata will not follow a publisher address from HTTPS to HTTP",async t=>{
  const bucket=makeCasMemoryR2Bucket(),queue=makeMemoryQueue();
  const url="https://journal.example.org/feature";
  const item=catalogItem(url);
  const env={CONTENT_BUCKET:bucket,IMPORT_QUEUE:queue};
  const run=new Date().toISOString().slice(0,10);
  const work=await prepareDiscoverMetadataTasks(env,[item],run);
  await bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({version:1,daily_run_date:run,items:[item]}));
  await work.send();
  const requested=[];
  t.mock.method(globalThis,"fetch",async target=>{
    requested.push(String(target.url??target));
    return new Response(null,{status:301,headers:{Location:"http://journal.example.org/feature/"}});
  });
  const job={body:queue.messages()[0],attempts:1,ack(){this.done=true;},retry(){this.retryIssued=true;}};
  await handleDiscoverMetadataEnrichQueue([job],env);
  assert.deepEqual(requested,[url]);
  assert.equal(job.done,true);
  assert.equal(JSON.parse(bucket.store.get(DISCOVER_CATALOG_R2_KEY).raw).items[0].metadata_enrichment_state,"access_restricted");
});

it("metadata batches are invariant under item order and never omit a domain or tail", async () => {
  for (const size of [1, 6, 7, 19, 151, 343, 701]) {
    for (const sources of [1, 7]) {
      const urls = Array.from({ length: size }, (_, index) =>
        "https://publisher-" + index % sources + ".example/articles/" + index);
      let reference;
      for (const input of [urls, [...urls].reverse()]) {
        const queue = makeMemoryQueue();
        const items = input.map(url => catalogItem(url));
        const work = await prepareDiscoverMetadataTasks({ IMPORT_QUEUE: queue }, items, "2026-12-10", undefined);
        await work.send();
        const messages = queue.messages();
        assert.equal(work.candidateCount, size);
        for (const { items } of messages) {
          assert.ok(items.length >= 1 && items.length <= 6);
          assert.equal(new Set(items.map(item => new URL(item.canonical_url).host)).size, 1);
        }
        const flattened = messages.flatMap(message => message.items);
        assert.deepEqual(flattened.map(item => item.canonical_url).sort(), [...urls].sort());
        assert.equal(new Set(flattened.map(item => item.task_key)).size, size);
        const keys = messages.map(message => message.batch_key);
        reference ??= keys;
        assert.deepEqual(keys, reference);
      }
    }
  }
});

it("metadata retries wait until the recorded instant independent of the feed's usual age", () => {
  const now = Date.parse("2026-12-10T01:00:00Z");
  for (const state of ["succeeded", "no_cover", "access_restricted", "failed", "retryable_failed"]) {
    for (const delta of [-86_400_000, -1, 0, 1, 86_400_000]) {
      const item = catalogItem("https://publisher.example/articles/state", {
        metadata_enrichment_state: state, metadata_next_retry_at: new Date(now + delta).toISOString(),
      });
      assert.equal(discoverMetadataNeedsEnrichment(item, now), delta <= 0);
    }
  }
});

it("streams discover/catalog_v1.json without full-object json() parse when read-only PG outbox capture runs", async () => {
  const targetUrl = "https://streamed.example.org/post-1";
  const otherUrl = "https://streamed.example.org/other-2";
  const runDate = "2027-01-02";
  const catalogJson = JSON.stringify({
    version: 1,
    daily_run_date: runDate,
    items: [catalogItem(otherUrl), catalogItem(targetUrl)],
  });
  const baseBucket = makeCasMemoryR2Bucket();
  await baseBucket.put(DISCOVER_CATALOG_R2_KEY, catalogJson);

  // Pre-mark the task as already settled terminal so no updates are staged (`updatesByUrl.size === 0`)
  const taskKey = await sha256Hex(`discover-metadata-v1:${targetUrl}`);
  await baseBucket.put(
    `discover/metadata-tasks/v1/${taskKey}.json`,
    JSON.stringify({
      schema_version: 1,
      task_key: taskKey,
      canonical_url: targetUrl,
      source_slug: "test-source",
      operation: "origin_metadata_cover",
      status: "succeeded",
      attempts: 1,
      lease_token: null,
      lease_expires_at_ms: 0,
      next_retry_at_ms: Date.now() + 86_400_000,
      failure_reason: null,
      last_run_date: runDate,
      created_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    })
  );

  let fullJsonCalled = 0;
  let streamUsed = 0;
  const streamingBucket = {
    store: baseBucket.store,
    put: baseBucket.put.bind(baseBucket),
    async get(key) {
      const entry = baseBucket.store.get(key);
      if (!entry) return null;
      if (key === DISCOVER_CATALOG_R2_KEY) {
        const bytes = new TextEncoder().encode(entry.raw);
        return {
          key,
          etag: entry.etag,
          size: bytes.byteLength,
          body: new ReadableStream({
            start(controller) {
              streamUsed += 1;
              controller.enqueue(bytes.slice(0, Math.floor(bytes.byteLength / 2)));
              controller.enqueue(bytes.slice(Math.floor(bytes.byteLength / 2)));
              controller.close();
            },
          }),
          async json() {
            fullJsonCalled += 1;
            throw new Error("unexpected full object.json() on read-only catalog capture");
          },
          async text() {
            return entry.raw;
          },
        };
      }
      return baseBucket.get(key);
    },
  };

  const sentOutbox = [];
  const env = {
    CONTENT_BUCKET: streamingBucket,
    WORKER_SHARED_SECRET: "stream-secret",
    BACKEND_ORIGIN: "https://backend.example.test",
    IMPORT_QUEUE: {
      async send(msg) {
        sentOutbox.push(msg);
      },
    },
  };

  const job = {
    body: {
      kind: "discover_metadata_enrich",
      batch_key: "stream-batch-1",
      run_date: runDate,
      queued_at: new Date().toISOString(),
      items: [{ task_key: taskKey, canonical_url: targetUrl, source_slug: "test-source" }],
    },
    attempts: 1,
    ack() { this.acked = true; },
    retry() { this.retried = true; },
  };

  await handleDiscoverMetadataEnrichQueue([job], env);
  assert.equal(job.acked, true);
  assert.equal(streamUsed, 1, "Expected streaming reader for discover/catalog_v1.json");
  assert.equal(fullJsonCalled, 0, "Expected zero full object.json() calls during read-only PG capture");
  assert.equal(sentOutbox.length, 1);
  assert.equal(sentOutbox[0].kind, "discover_catalog_pg_sync");
});
