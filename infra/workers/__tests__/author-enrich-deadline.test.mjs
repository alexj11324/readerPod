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
      // Deliver immediately while the producer still owns the lease.
      const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, GOOGLE_NEWS_RECALL_ENABLED: "false" };
      const seedFeedUrls = ["https://" + baseBody.domain + "/feed"];
      let contention;
      queue.send = async (body) => {
        queue.sent.push(body);
        contention = await handleAuthorEnrichQueue([mkMsg(body)], env);
      };
      const result = await handleAuthorEnrichQueue(
        [mkMsg({ ...baseBody, trigger: "cold_start", authorId, seedFeedUrls })],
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
      const next = continuations[0];
      assert.equal(next.domain, baseBody.domain);
      assert.equal(next.disablePaidFallback, true);
      assert.deepEqual(next.seedFeedUrls, seedFeedUrls);
      assert.equal(contention.retried, 1);
      let requests = 0;
      globalThis.fetch = async () => { requests++; return new Response(null, { status: 404 }); };
      const resumed = await handleAuthorEnrichQueue([mkMsg(next)], env);
      assert.equal(resumed.succeeded, 1);
      assert.ok(requests > 0);
      assert.equal(queue.sent.length, 1, "unchanged checkpoint cannot hot-loop");
      requests = 0;
      const stale = { ...next, continuationCheckpoint: "0".repeat(32) };
      const duplicate = await handleAuthorEnrichQueue([mkMsg(stale), mkMsg(stale)], env);
      assert.equal(duplicate.succeeded, 2);
      assert.equal(requests, 0);

      // A failed A -> B dispatch leaves intent for A. Redelivery must repair B
      // without re-running A, even after the normal enrichment attempt limit.
      const delivery = { ...mkMsg(stale, { tag: "dispatch" }), attempts: 3 };
      const key = "authors/enrich-dispatch/v1/" + delivery.id + ".json";
      await bucket.put(key, JSON.stringify({ before: stale.continuationCheckpoint }));
      const send = queue.send;
      queue.send = async () => { throw new Error("queue unavailable"); };
      const failed = await handleAuthorEnrichQueue([delivery], env);
      assert.equal(failed.retried, 1);
      assert.ok(bucket.store.has(key));
      queue.send = send;
      const recovered = await handleAuthorEnrichQueue([{ ...delivery, attempts: 4 }], env);
      assert.equal(recovered.succeeded, 1);
      assert.equal(queue.sent.length, 2);
      assert.equal(queue.sent[1].continuationCheckpoint, next.continuationCheckpoint);
      assert.equal(bucket.store.has(key), false);
      assert.equal(requests, 0);
      await handleAuthorEnrichQueue([delivery], env);
      assert.equal(queue.sent.length, 2, "the repaired delivery is stale again");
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

import { discoverHtmlIndexArticlesWithPagination } from "../authors.ts";
import { withAuthorBudget } from "../author-budget.ts";
import { runColdStartAuthorSelection } from "../author-cold-start.ts";

it("drops poison before admission and retries only valid work", async () => {
  const result = await processAuthorEnrichQueueBatch([
    mkMsg({ ...baseBody, domain: 7 }),
    mkMsg({ ...baseBody, trigger: "deadline_continuation" }),
    mkMsg({ ...baseBody, seedFeedUrls: [7] }),
    mkMsg(baseBody),
  ], {}, undefined, async () => assert.fail(), { wallClockBudgetMs: 0 });
  assert.deepEqual(result, { processed: 4, dropped: 3, succeeded: 0, retried: 1 });
});

it("resumes exactly at the same-origin WordPress checkpoint and stops before the next page", async (t) => {
  const origin = "https://writer.example";
  const pages = [];
  const options = { deadlineMs: Date.now() + 5000 };
  t.mock.method(globalThis, "fetch", async (input) => {
    pages.push(new URL(input).searchParams.get("page"));
    options.deadlineMs = 0;
    return Response.json([], { headers: { "x-wp-totalpages": "12" } });
  });
  const result = await withAuthorBudget(Date.now() + 5000, () =>
    discoverHtmlIndexArticlesWithPagination(origin, null, [], "writer.example", null, options),
    ["https://other.example/wp-json/wp/v2/posts?page=2", origin + "/wp-json/wp/v2/posts?page=7"]);
  assert.deepEqual(pages, ["7"]);
  assert.ok(result.nextArchiveUrls.some((url) => url.includes("page=8")));
});

it("does no network work or archive scheduling for an expired Substack enrichment", async (t) => {
  const transport = t.mock.method(globalThis, "fetch", async () => assert.fail());
  const result = await discoverHtmlIndexArticlesWithPagination("https://writer.substack.com",
    null, [], "writer.substack.com", null, { deadlineMs: 0 });
  assert.equal(transport.mock.callCount(), 0);
  assert.deepEqual(result, { articles: [], nextArchiveUrls: [], fetchedUrls: [] });
});

it("degrades expired harvesting into explicit source and category gaps", async () => {
  let requests = 0;
  const report = await runColdStartAuthorSelection({ CONTENT_BUCKET: createCasMemoryR2() }, {
    invocationDeadlineMs: Date.now(),
    fetchImpl: async () => { requests++; throw new Error("outside budget"); },
    includeTraditionalSitemaps: false, includeBlueskyStarterPacks: false,
    includeXWorkMind: false, includeSubstack: false, includeSubstackReads: false,
    includeHackerBlogPosts: false, includeBlogroll: false, includeLongreads: false,
    includeAlDaily: false, includeMedium: false, includeFlipboard: false,
  });
  assert.equal(requests, 0);
  assert.ok(report.input_errors.includes("kagi_small_web:harvest_deadline"));
  assert.equal(report.queued_count, 0);
  assert.deepEqual(report.quota_gaps, report.quota_targets);
});

it("resumes Ghost despite registry www and trailing slash normalization", async () => {
  const { archiveStartPage } = await import("../author-budget.ts");
  const { normalizeArchivePageUrl } = await import("../author-registry.ts");
  const origin = "https://www.writer.example";
  const path = "/ghost/api/content/posts/";
  const pending = normalizeArchivePageUrl(origin + path + "?page=11");
  await withAuthorBudget(Date.now() + 1000, async () => {
    assert.equal(archiveStartPage(origin, path), 11);
    assert.equal(archiveStartPage(origin, "/wp-json/wp/v2/posts"), 1);
    assert.equal(archiveStartPage("https://unrelated.example", path), 1);
  }, [pending]);
});

it("defers Google News links to a different work even for a matching author", async () => {
  const { googleNewsTitleConflict } = await import("../authors.ts");
  assert.equal(googleNewsTitleConflict("Two years of Public Notice",
    "page_title: Public Notice 5th anniversary special offer\nmeta_author: Aaron Rupar"), true);
  assert.equal(googleNewsTitleConflict("A writer’s essay", "page_title: A Writer's Essay — Journal"), false);
  assert.equal(googleNewsTitleConflict("Title", "meta_author: Writer"), false);
});

it("acks an already queued Substack continuation without scheduling or fetching any page", async (t) => {
  const { authorRegistryByIdKey, continuationLedgerFingerprint } = await import("../author-registry.ts");
  const bucket = createCasMemoryR2();
  const queue = captureQueue();
  const domain = "paused.substack.com";
  const authorId = await computeCompositeAuthorId(domain, baseBody.authorName, false);
  const ledger = ["https://paused.substack.com/api/v1/archive?cursor=obsolete&sort=new&limit=20"];
  await bucket.put(authorRegistryByIdKey(authorId), JSON.stringify({
    author_id: authorId, schema_version: 2, domain, display_name: baseBody.authorName,
    same_as: [], articles: [], article_count: 0, is_personal_site: false,
    next_archive_urls: ledger, fetched_page_urls: [], enrichment_status: "partial",
    cached_at: baseBody.enqueuedAt, updated_at: baseBody.enqueuedAt,
  }));
  const transport = t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 429 }));
  const result = await handleAuthorEnrichQueue([mkMsg({
    ...baseBody, domain, authorId, trigger: "deadline_continuation", continuationDepth: 1,
    continuationCheckpoint: await continuationLedgerFingerprint(ledger),
  })], { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }, createWaitUntilCtx());
  assert.equal(result.succeeded, 1);
  assert.deepEqual(queue.sent, []);
  assert.equal(transport.mock.callCount(), 0);
});

it("previously queued author and cover enrichment cannot fetch an accepted article", async t => {
  const { backfillMissingArticleCovers } = await import("../authors.ts");
  const { PUBLISHED_READING_KEY } = await import("../public-reading.ts");
  const bucket = createCasMemoryR2();
  const old = "https://" + baseBody.domain + "/articles/accepted";
  const fresh = "https://" + baseBody.domain + "/articles/pending";
  await bucket.put(PUBLISHED_READING_KEY,JSON.stringify({automated:true,items:[
    { canonical_url:old, content_kind:"article", jev_assessed:true, jev_triage_action:"pass",
      jev_content_format:"standalone_essay_or_report" },
  ]}));
  const calls = [];
  t.mock.method(globalThis,"fetch",async input => {
    calls.push(String(input));
    return new Response(null,{status:404});
  });
  const result = await handleAuthorEnrichQueue([mkMsg({...baseBody,articleUrl:old,trigger:"discover_refresh"})],
    { CONTENT_BUCKET:bucket, IMPORT_QUEUE:captureQueue() }, createWaitUntilCtx());
  assert.equal(result.succeeded,1);
  assert.ok(!calls.includes(old));
  calls.length = 0;
  const articles = [old + "/?utm_source=feed",fresh].map(url => ({url,title:"Example",cover_image_url:null}));
  await backfillMissingArticleCovers(articles,{bucket});
  assert.deepEqual(calls,[fresh]);
});

it("handleAuthorResolve enforces interactive wall-clock budget, persists R2 partial snapshot, skips stalled Firecrawl, and queues incomplete_revalidate", async (t) => {
  const { handleAuthorResolve } = await import("../authors.ts");
  const { lookupAuthorRegistry } = await import("../author-registry.ts");
  const bucket = createCasMemoryR2();
  const queue = captureQueue();
  const ctx = createWaitUntilCtx();
  let firecrawlCalls = 0;

  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.includes("custom-firecrawl") || url.includes("api.firecrawl.dev")) {
      firecrawlCalls += 1;
      return new Response(JSON.stringify({ success: true, data: [] }), { status: 200 });
    }
    if (url === "https://slow-publisher.example/news/story-1") {
      return new Response(
        `<!doctype html><html><head><meta name="author" content="Nadine Example" /></head><body><article>Story</article></body></html>`,
        { status: 200, headers: { "Content-Type": "text/html" } }
      );
    }
    if (url.startsWith("https://news.google.com/rss/search")) {
      await new Promise((resolve, reject) => {
        const timer = setTimeout(resolve, 400);
        init?.signal?.addEventListener("abort", () => {
          clearTimeout(timer);
          reject(new DOMException("Aborted", "AbortError"));
        }, { once: true });
      });
      return new Response("", { status: 504 });
    }
    return new Response("Not Found", { status: 404 });
  });

  const startedAt = Date.now();
  const resp = await handleAuthorResolve(
    new Request("https://api.readerpod.example/v1/authors/resolve?domain=slow-publisher.example&author=Nadine+Example&url=https://slow-publisher.example/news/story-1"),
    ctx,
    { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue, FIRECRAWL_API_KEY: "fc-test-key" },
    { interactiveBudgetMs: 90 }
  );
  await Promise.all(ctx.promises);
  const elapsedMs = Date.now() - startedAt;

  assert.equal(resp.status, 200);
  assert.ok(elapsedMs < 300, `Expected interactive deadline return well below 300ms, got ${elapsedMs}ms`);
  assert.equal(firecrawlCalls, 0, "Stalled interactive request must not start paid Firecrawl after budget drop");
  const body = await resp.json();
  assert.equal(body.display_name, "Nadine Example");
  assert.equal(body.enrichment_status, "partial");

  const stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId: body.author_id });
  assert.equal(stored.hit, true, "Partial author snapshot must still be persisted to R2");
  assert.equal(queue.sent.length, 1, "Deferred deep enrichment must enqueue incomplete_revalidate");
  assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
  assert.equal(queue.sent[0].authorId, body.author_id);
});

it("enrichMultiAuthorWriter executes targeted, broad, and articles Google News RSS queries concurrently", async (t) => {
  const { handleAuthorResolve } = await import("../authors.ts");
  const rssStartTimes = [];
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith("https://news.google.com/rss/search")) {
      rssStartTimes.push(Date.now());
      await new Promise((resolve) => setTimeout(resolve, 60));
      return new Response("<rss><channel></channel></rss>", { status: 200, headers: { "Content-Type": "application/rss+xml" } });
    }
    return new Response("Not Found", { status: 404 });
  });

  const resp = await handleAuthorResolve(
    new Request("https://api.readerpod.example/v1/authors/resolve?domain=concurrent-news.example&author=Jane+Reporter&url=https://concurrent-news.example/p/1"),
    createWaitUntilCtx(),
    { CONTENT_BUCKET: createCasMemoryR2() },
    { interactiveBudgetMs: 5000 }
  );
  assert.equal(resp.status, 200);
  assert.equal(rssStartTimes.length, 3, `Expected 3 Google News queries, saw ${rssStartTimes.length}`);
  const spreadMs = Math.max(...rssStartTimes) - Math.min(...rssStartTimes);
  assert.ok(spreadMs < 40, `Expected targeted/broad/articles queries to launch concurrently (<40ms spread), got ${spreadMs}ms`);
});

it("firecrawlFetchJson enforces active withAuthorBudget deadline without spending credits once expired", async (t) => {
  const { firecrawlFetchJson } = await import("../author-firecrawl.ts");
  let networkCalls = 0;
  t.mock.method(globalThis, "fetch", async (_input, init) => {
    networkCalls += 1;
    await new Promise((resolve, reject) => {
      const timer = setTimeout(resolve, 400);
      init?.signal?.addEventListener("abort", () => {
        clearTimeout(timer);
        reject(new DOMException("Aborted", "AbortError"));
      }, { once: true });
    });
    return Response.json({ ok: true });
  });

  const expiredRes = await withAuthorBudget(Date.now() - 10, () =>
    firecrawlFetchJson({ mode: "direct_cloud", baseUrl: "https://api.firecrawl.dev/v2", headers: {} }, "/search", { body: { query: "test" } })
  );
  assert.equal(expiredRes.ok, false);
  assert.equal(expiredRes.error, "author_deadline");
  assert.equal(networkCalls, 0);

  const startedAt = Date.now();
  const abortedRes = await withAuthorBudget(Date.now() + 45, () =>
    firecrawlFetchJson({ mode: "direct_cloud", baseUrl: "https://api.firecrawl.dev/v2", headers: {} }, "/map", {
      timeoutMs: 10_000,
      body: { url: "https://slow.example" },
    })
  );
  assert.equal(abortedRes.ok, false);
  assert.ok(Date.now() - startedAt < 200, "In-flight Firecrawl call must abort on invocation budget");
});

it("personal-site handleAuthorResolve respects interactive budget and avoids stalled late stages", async (t) => {
  const { handleAuthorResolve } = await import("../authors.ts");
  const queue = captureQueue();
  const ctx = createWaitUntilCtx();
  let firecrawlCalls = 0;

  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.includes("firecrawl")) {
      firecrawlCalls += 1;
      return new Response(JSON.stringify({ success: true, data: [] }), { status: 200 });
    }
    if (url === "https://personal-slow.example/" || url === "https://www.personal-slow.example/") {
      return new Response(
        `<!doctype html><html><head><title>Alex Essayist</title><meta name="description" content="Previously at Example Review."></head><body><p>Hello</p></body></html>`,
        { status: 200, headers: { "Content-Type": "text/html" } }
      );
    }
    if (url.startsWith("https://news.google.com/rss/search") || url.includes("/about") || url.includes("/bio")) {
      await new Promise((resolve, reject) => {
        const timer = setTimeout(resolve, 400);
        init?.signal?.addEventListener("abort", () => {
          clearTimeout(timer);
          reject(new DOMException("Aborted", "AbortError"));
        }, { once: true });
      });
      return new Response("", { status: 504 });
    }
    return new Response("Not Found", { status: 404 });
  });

  const startedAt = Date.now();
  const resp = await handleAuthorResolve(
    new Request("https://api.readerpod.example/v1/authors/resolve?domain=personal-slow.example&author=Alex+Essayist"),
    ctx,
    { CONTENT_BUCKET: createCasMemoryR2(), IMPORT_QUEUE: queue, FIRECRAWL_API_KEY: "fc-test-key" },
    { interactiveBudgetMs: 70 }
  );
  await Promise.all(ctx.promises);
  assert.equal(resp.status, 200);
  assert.ok(Date.now() - startedAt < 300);
  assert.equal(firecrawlCalls, 0);
  assert.equal(queue.sent.length, 1);
  assert.equal(queue.sent[0].trigger, "incomplete_revalidate");
});
