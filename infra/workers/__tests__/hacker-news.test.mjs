import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import {
  HN_MAX_COMMENTS,
  HN_MAX_DEPTH,
  canonicalizeLookupUrl,
  extractHackerNewsItemId,
  flattenAndCapHNComments,
  groundHNDigestOutput,
  handleHNDigest,
  handleHNLookup,
  handleHNTranslateComments,
  sanitizeHNCommentHtml,
  urlsMatchForHackerNews,
} from "../hacker-news.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

function makeMemoryBucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        size: entry.body.length,
        httpMetadata: entry.httpMetadata,
        async text() {
          return entry.body;
        },
        async json() {
          return JSON.parse(entry.body);
        },
      };
    },
    async put(key, value, options) {
      const body = typeof value === "string" ? value : new TextDecoder().decode(value);
      store.set(key, { body, httpMetadata: options?.httpMetadata || {} });
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function makeAlgoliaStoryTree(id = 42001234) {
  return {
    id,
    type: "story",
    title: "Why SQLite Scales Further Than You Think",
    url: "https://example.com/essays/sqlite-scale",
    author: "pg_fan",
    points: 312,
    created_at: "2026-12-18T14:20:00.000Z",
    children: [
      {
        id: 42001240,
        author: "systems_eng",
        text: "<p>We ran SQLite in WAL mode at 40k reads&#x2F;sec on a single NVMe node.</p><p>The main bottleneck wasn&#x27;t reads&mdash;it was write contention.</p>",
        created_at: "2026-12-18T14:35:00.000Z",
        children: [
          {
            id: 42001245,
            author: "db_hacker",
            text: "<p>&gt; it was write contention</p><p>Using <code>BEGIN IMMEDIATE</code> plus <a href=\"https://sqlite.org/wal.html\" rel=\"nofollow\">https:&#x2F;&#x2F;sqlite.org&#x2F;wal.h...</a> avoids busy-upgrade deadlocks.</p>",
            created_at: "2026-12-18T14:40:00.000Z",
            children: [
              {
                id: 42001250,
                author: "perf_dev",
                text: "<p>Here is the exact pragma block we ship:</p><pre><code>PRAGMA journal_mode = WAL;\nPRAGMA synchronous = NORMAL;\n// keep &lt;T&gt; &amp;&amp; busy_timeout high</code></pre>",
                created_at: "2026-12-18T14:45:00.000Z",
                children: [
                  {
                    id: 42001255,
                    author: "depth_three",
                    text: "<p>Depth 3 reply should stay included.</p>",
                    created_at: "2026-12-18T14:50:00.000Z",
                    children: [
                      {
                        id: 42001260,
                        author: "depth_four_dropped",
                        text: "<p>Depth 4 reply should be pruned cleanly.</p>",
                        created_at: "2026-12-18T14:55:00.000Z",
                        children: [],
                      },
                    ],
                  },
                ],
              },
            ],
          },
        ],
      },
      {
        id: 42001270,
        author: "postgres_advocate",
        text: "<p>Once you need multi-region HA or concurrent writers, Postgres still saves months of bespoke replication work.</p>",
        created_at: "2026-12-18T15:00:00.000Z",
        children: [],
      },
      {
        id: 42001280,
        author: null,
        text: "[deleted]",
        created_at: "2026-12-18T15:05:00.000Z",
        children: [],
      },
    ],
  };
}

function makeChatCompletionResponse(payload) {
  return Response.json({
    id: "chatcmpl-hn-test",
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model: "google-vertex-ai/google/gemini-3.8-flash",
    choices: [
      {
        index: 0,
        message: {
          role: "assistant",
          content: JSON.stringify(payload),
        },
        finish_reason: "stop",
      },
    ],
    usage: { prompt_tokens: 200, completion_tokens: 120, total_tokens: 320 },
  });
}

test("extractHackerNewsItemId and URL matching enforce strict host + path + query boundaries", () => {
  assert.equal(extractHackerNewsItemId("https://news.ycombinator.com/item?id=42001234"), 42001234);
  assert.equal(extractHackerNewsItemId("http://news.ycombinator.com/item?id=998877&p=2#top"), 998877);
  assert.equal(extractHackerNewsItemId("https://news.ycombinator.com/newest"), null);
  assert.equal(extractHackerNewsItemId("https://example.com/item?id=42001234"), null);

  assert.equal(
    urlsMatchForHackerNews(
      "https://www.paulgraham.com/superlinear.html?utm_source=twitter&fbclid=abc#section",
      "https://paulgraham.com/superlinear.html"
    ),
    true
  );
  assert.equal(
    urlsMatchForHackerNews(
      "https://example.com/essays/sqlite-scale/",
      "http://www.example.com/essays/sqlite-scale"
    ),
    true
  );

  // Unrelated paths, subdomains, and significant query params must NEVER match
  assert.equal(
    urlsMatchForHackerNews(
      "https://example.com/essays/sqlite-scale",
      "https://example.com/essays/other-post"
    ),
    false
  );
  assert.equal(
    urlsMatchForHackerNews(
      "https://blog.example.com/essays/sqlite-scale",
      "https://example.com/essays/sqlite-scale"
    ),
    false
  );
  assert.equal(
    urlsMatchForHackerNews(
      "https://www.youtube.com/watch?v=abc123&utm_medium=social",
      "https://youtube.com/watch?v=xyz999"
    ),
    false
  );
  assert.equal(
    urlsMatchForHackerNews(
      "https://www.youtube.com/watch?v=abc123&utm_medium=social",
      "https://youtube.com/watch?v=abc123"
    ),
    true
  );

  assert.equal(canonicalizeLookupUrl("file:///etc/passwd"), null);
  assert.equal(canonicalizeLookupUrl("http://localhost:8000/test"), null);
});

test("sanitizeHNCommentHtml decodes entities cleanly, preserves code/quotes, and leaks zero raw HTML", () => {
  const html =
    '<p>&gt; Quoted line from OP</p>' +
    '<p>It&#x27;s great &amp;amp; uses <code>BEGIN IMMEDIATE</code> — see ' +
    '<a href="https://sqlite.org/wal.html" rel="nofollow">https:&#x2F;&#x2F;sqlite.org&#x2F;wal...</a> ' +
    'and <a href="https://example.com/docs">the docs</a>.</p>' +
    '<pre><code>if (a &lt; b &amp;&amp; c &gt; d) {\n  return &quot;ok&quot;;\n}</code></pre>';

  const cleaned = sanitizeHNCommentHtml(html);
  assert.ok(cleaned.includes("> Quoted line from OP"));
  assert.ok(cleaned.includes("It's great &amp; uses `BEGIN IMMEDIATE`"));
  assert.ok(cleaned.includes("https://sqlite.org/wal.html"));
  assert.ok(cleaned.includes("the docs (https://example.com/docs)"));
  assert.ok(cleaned.includes('```\nif (a < b && c > d) {\n  return "ok";\n}\n```'));
  assert.equal(/<\/?(?:p|a|i|b|pre|code|br)\b/i.test(cleaned), false, "zero raw HTML tags may leak");
  assert.equal(/&#x27;|&#x2F;|&quot;/.test(cleaned), false, "HTML entities must be decoded");
});

test("flattenAndCapHNComments enforces max depth 3, strips deleted comments, and caps at 40", () => {
  const tree = makeAlgoliaStoryTree();
  const { comments, totalValidComments } = flattenAndCapHNComments(tree.id, tree.children);
  assert.equal(totalValidComments, 6);
  assert.equal(comments.length, 5); // depth 4 comment pruned, deleted stripped
  assert.ok(comments.every((c) => c.depth <= HN_MAX_DEPTH));
  assert.equal(comments.some((c) => c.id === 42001260), false);
  assert.equal(comments.some((c) => c.id === 42001280), false);
  const top = comments.find((c) => c.id === 42001240);
  assert.ok(top);
  assert.equal(top.depth, 0);
  assert.equal(top.children_count, 1);

  // Cap at HN_MAX_COMMENTS (40) even when 80 top-level comments exist
  const manyChildren = Array.from({ length: 80 }, (_, idx) => ({
    id: 500000 + idx,
    author: `user_${idx}`,
    text: `<p>Substantive technical comment number ${idx} discussing benchmarks.</p>`,
    created_at: "2026-12-18T16:00:00.000Z",
    children: [],
  }));
  const capped = flattenAndCapHNComments(999, manyChildren);
  assert.equal(capped.comments.length, HN_MAX_COMMENTS);
  assert.equal(capped.totalValidComments, 80);
});

test("GET /v1/hn/lookup supports direct hn_id, reverse URL matching, thresholds, and R2 caching", async (t) => {
  const originalFetch = globalThis.fetch;
  const bucket = makeMemoryBucket();
  let algoliaSearchCalls = 0;
  let algoliaItemCalls = 0;

  globalThis.fetch = async (input) => {
    const urlStr = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr.startsWith("https://hn.algolia.com/api/v1/search")) {
      algoliaSearchCalls += 1;
      if (urlStr.includes("low-signal")) {
        return Response.json({
          hits: [
            {
              objectID: "42009999",
              title: "Low Signal Post",
              url: "https://example.com/low-signal",
              points: 5,
              num_comments: 2,
            },
          ],
        });
      }
      return Response.json({
        hits: [
          {
            objectID: "42000001",
            title: "Unrelated Path Same Host",
            url: "https://example.com/essays/different-article",
            points: 900,
            num_comments: 400,
          },
          {
            objectID: "42001234",
            title: "Why SQLite Scales Further Than You Think",
            url: "https://www.example.com/essays/sqlite-scale/",
            points: 312,
            num_comments: 148,
          },
        ],
      });
    }
    if (urlStr === "https://hn.algolia.com/api/v1/items/42001234") {
      algoliaItemCalls += 1;
      return Response.json(makeAlgoliaStoryTree(42001234));
    }
    if (urlStr === "https://hn.algolia.com/api/v1/items/42009999") {
      algoliaItemCalls += 1;
      return Response.json({
        id: 42009999,
        title: "Low Signal Direct Lookup",
        url: "https://example.com/low-signal",
        author: "op",
        points: 3,
        created_at: "2026-12-18T12:00:00.000Z",
        children: [],
      });
    }
    return new Response("Not Found", { status: 404 });
  };
  t.after(() => {
    globalThis.fetch = originalFetch;
  });

  const env = { CONTENT_BUCKET: bucket };

  // 1. Reverse URL match skips unrelated high-point post and selects exact match
  const res1 = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?url=" + encodeURIComponent("https://example.com/essays/sqlite-scale?utm_source=hn")),
    env
  );
  assert.equal(res1.status, 200);
  const data1 = await res1.json();
  assert.equal(data1.found, true);
  assert.equal(data1.story.id, 42001234);
  assert.equal(data1.story.num_comments, 148);
  assert.equal(data1.comments.length, 5);
  assert.equal(algoliaSearchCalls, 1);
  assert.equal(algoliaItemCalls, 1);

  // 2. Second identical lookup hits R2 cache with zero Algolia calls!
  const res2 = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?url=" + encodeURIComponent("https://www.example.com/essays/sqlite-scale/")),
    env
  );
  assert.equal(res2.status, 200);
  assert.equal(res2.headers.get("X-ReaderPod-Cache"), "HIT");
  const data2 = await res2.json();
  assert.equal(data2.found, true);
  assert.equal(data2.cached, true);
  assert.equal(algoliaSearchCalls, 1);
  assert.equal(algoliaItemCalls, 1);

  // 3. Low-signal reverse match (<15 points && <8 comments) is rejected and negatively cached
  const resLow = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?url=" + encodeURIComponent("https://example.com/low-signal")),
    env
  );
  assert.equal(resLow.status, 200);
  const dataLow = await resLow.json();
  assert.equal(dataLow.found, false);
  assert.equal(dataLow.story, null);
  assert.deepEqual(dataLow.comments, []);

  const resLowCached = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?url=" + encodeURIComponent("https://example.com/low-signal")),
    env
  );
  assert.equal(resLowCached.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal(algoliaSearchCalls, 2);

  // 4. Direct HN URL (even low-point) ALWAYS resolves with no threshold!
  const resDirect = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?url=" + encodeURIComponent("https://news.ycombinator.com/item?id=42009999")),
    env
  );
  assert.equal(resDirect.status, 200);
  const dataDirect = await resDirect.json();
  assert.equal(dataDirect.found, true);
  assert.equal(dataDirect.story.id, 42009999);
  assert.equal(dataDirect.story.points, 3);

  // 5. Direct ?hn_id=42001234 hits already-cached item in R2
  const resById = await handleHNLookup(
    new Request("https://api.readerpod.app/v1/hn/lookup?hn_id=42001234"),
    env
  );
  assert.equal(resById.status, 200);
  assert.equal(resById.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal((await resById.json()).story.id, 42001234);
});

test("groundHNDigestOutput strips fabricated comment IDs and snaps insight authors to ground truth", () => {
  const comments = [
    {
      id: 101,
      parent_id: 1,
      author: "real_author",
      text: "Firsthand production report on SQLite WAL.",
      created_at: "2026-12-18T14:00:00.000Z",
      depth: 0,
      children_count: 0,
    },
    {
      id: 102,
      parent_id: 1,
      author: "skeptic",
      text: "Postgres beats SQLite once multi-writer arrives.",
      created_at: "2026-12-18T14:05:00.000Z",
      depth: 0,
      children_count: 0,
    },
  ];

  const grounded = groundHNDigestOutput(
    {
      overview: "Strong debate on single-node SQLite versus Postgres.",
      consensus: ["WAL mode unlocks high read throughput.", "Write contention is the main ceiling."],
      debates: [
        {
          topic: "SQLite vs Postgres",
          pro: "Zero ops overhead on single-node NVMe.",
          con: "Multi-region HA requires Postgres.",
          cited_comment_ids: [101, 999999, 102, 101],
        },
      ],
      notable_insights: [
        {
          text: "40k reads/sec in production with WAL mode.",
          author: "hallucinated_name",
          comment_id: 101,
        },
        {
          text: "Completely fabricated comment insight.",
          author: "ghost",
          comment_id: 888888,
        },
      ],
    },
    comments
  );

  assert.deepEqual(grounded.debates[0].cited_comment_ids, [101, 102]);
  assert.equal(grounded.notable_insights.length, 1);
  assert.equal(grounded.notable_insights[0].comment_id, 101);
  assert.equal(grounded.notable_insights[0].author, "real_author");
});

test("POST /v1/hn/digest generates grounded digest, caches 6h in R2, and skips LLM on cache hit", async (t) => {
  const originalFetch = globalThis.fetch;
  const bucket = makeMemoryBucket();
  let llmCalls = 0;

  globalThis.fetch = async (input) => {
    const urlStr = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr === "https://hn.algolia.com/api/v1/items/42001234") {
      return Response.json(makeAlgoliaStoryTree(42001234));
    }
    if (urlStr.includes("gateway.ai.cloudflare.com")) {
      llmCalls += 1;
      return makeChatCompletionResponse({
        overview: "HN 社区高度认可 SQLite WAL 模式的单机读性能，但在多节点写入扩展上存在明显分歧。",
        consensus: [
          "WAL 模式配合 NVMe 足以支撑数万 QPS 读负载。",
          "使用 BEGIN IMMEDIATE 和合理的 pragma 是生产部署关键。",
        ],
        debates: [
          {
            topic: "单机 SQLite vs 直接上 PostgreSQL",
            pro: "单机部署极简，读性能惊人。",
            con: "一旦涉及多区域高可用与并发写入，PostgreSQL 仍更省心。",
            cited_comment_ids: [42001240, 77777777, 42001270],
          },
        ],
        notable_insights: [
          {
            text: "单台 NVMe 节点在 WAL 模式下实测跑到 40k reads/sec，真正瓶颈是写锁竞争。",
            author: "wrong_author_corrected_by_server",
            comment_id: 42001240,
          },
          {
            text: "这条引用的 comment_id 不存在，必须被过滤。",
            author: "fake",
            comment_id: 99999999,
          },
        ],
      });
    }
    return new Response("Not Found", { status: 404 });
  };
  t.after(() => {
    globalThis.fetch = originalFetch;
  });

  const env = {
    CONTENT_BUCKET: bucket,
    CF_AIG_TOKEN: "test-aig-token",
  };

  const req1 = new Request("https://api.readerpod.app/v1/hn/digest", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ hn_id: 42001234, target_lang: "zh-Hans" }),
  });
  const res1 = await handleHNDigest(req1, env);
  assert.equal(res1.status, 200);
  assert.equal(res1.headers.get("X-ReaderPod-Cache"), "MISS");
  const digest1 = await res1.json();
  assert.equal(digest1.hn_id, 42001234);
  assert.equal(digest1.target_lang, "zh-Hans");
  assert.equal(digest1.cached, false);
  assert.deepEqual(digest1.debates[0].cited_comment_ids, [42001240, 42001270]);
  assert.equal(digest1.notable_insights.length, 1);
  assert.equal(digest1.notable_insights[0].author, "systems_eng");
  assert.equal(llmCalls, 1);

  // Second request hits 6h R2 cache with 0 LLM calls
  const req2 = new Request("https://api.readerpod.app/v1/hn/digest", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ hn_id: 42001234, target_lang: "zh-Hans" }),
  });
  const res2 = await handleHNDigest(req2, env);
  assert.equal(res2.status, 200);
  assert.equal(res2.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal(res2.headers.get("X-ReaderPod-Cost-MicroUSD"), "0");
  const digest2 = await res2.json();
  assert.equal(digest2.cached, true);
  assert.equal(digest2.overview, digest1.overview);
  assert.equal(llmCalls, 1);
});

test("POST /v1/hn/translate-comments handles batch miss, complete cache hit, and partial cache hit", async (t) => {
  const originalFetch = globalThis.fetch;
  const bucket = makeMemoryBucket();
  const translatedBatches = [];

  globalThis.fetch = async (input, init) => {
    const urlStr = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr === "https://hn.algolia.com/api/v1/items/42001234") {
      return Response.json(makeAlgoliaStoryTree(42001234));
    }
    if (urlStr.includes("gateway.ai.cloudflare.com")) {
      const reqBody = JSON.parse(String(init?.body || "{}"));
      const userMsg = reqBody.messages.find((m) => m.role === "user")?.content || "";
      const match = /<hn_comments>\n([\s\S]*?)\n<\/hn_comments>/.exec(userMsg);
      const parsedInput = match ? JSON.parse(match[1]) : [];
      translatedBatches.push(parsedInput.map((c) => c.comment_id));
      return makeChatCompletionResponse({
        elements: parsedInput.map((c) => ({
          comment_id: c.comment_id,
          translated_text: `中文翻译(${c.comment_id})：${c.text.slice(0, 24)}`,
        })),
      });
    }
    return new Response("Not Found", { status: 404 });
  };
  t.after(() => {
    globalThis.fetch = originalFetch;
  });

  const env = {
    CONTENT_BUCKET: bucket,
    CF_AIG_TOKEN: "test-aig-token",
  };

  // 1. Initial batch translates 2 comments
  const res1 = await handleHNTranslateComments(
    new Request("https://api.readerpod.app/v1/hn/translate-comments", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        hn_id: 42001234,
        comment_ids: [42001240, 42001245],
        target_lang: "zh-Hans",
      }),
    }),
    env
  );
  assert.equal(res1.status, 200);
  assert.equal(res1.headers.get("X-ReaderPod-Cache"), "MISS");
  const data1 = await res1.json();
  assert.equal(data1.cached_count, 0);
  assert.equal(data1.translated_count, 2);
  assert.ok(data1.translations["42001240"].startsWith("中文翻译(42001240)"));
  assert.ok(data1.translations["42001245"].startsWith("中文翻译(42001245)"));
  assert.deepEqual(translatedBatches, [[42001240, 42001245]]);

  // 2. Identical request hits R2 cache completely — zero extra LLM calls
  const res2 = await handleHNTranslateComments(
    new Request("https://api.readerpod.app/v1/hn/translate-comments", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        hn_id: 42001234,
        comment_ids: [42001240, 42001245],
        target_lang: "zh-Hans",
      }),
    }),
    env
  );
  assert.equal(res2.status, 200);
  assert.equal(res2.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal(res2.headers.get("X-ReaderPod-Cost-MicroUSD"), "0");
  const data2 = await res2.json();
  assert.equal(data2.cached_count, 2);
  assert.equal(data2.translated_count, 0);
  assert.equal(translatedBatches.length, 1);

  // 3. Partial hit (1 cached + 1 new) ONLY sends the 1 missing comment to LLM
  const res3 = await handleHNTranslateComments(
    new Request("https://api.readerpod.app/v1/hn/translate-comments", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        hn_id: 42001234,
        comment_ids: [42001240, 42001270],
        target_lang: "zh-Hans",
      }),
    }),
    env
  );
  assert.equal(res3.status, 200);
  assert.equal(res3.headers.get("X-ReaderPod-Cache"), "PARTIAL");
  const data3 = await res3.json();
  assert.equal(data3.cached_count, 1);
  assert.equal(data3.translated_count, 1);
  assert.ok(data3.translations["42001240"]);
  assert.ok(data3.translations["42001270"]);
  assert.deepEqual(translatedBatches, [[42001240, 42001245], [42001270]]);
});

test("Worker router enforces fail-closed auth on /v1/hn/* and routes authenticated requests cleanly", async (t) => {
  const originalFetch = globalThis.fetch;
  const bucket = makeMemoryBucket();
  const owner = "fixture.hn.owner";

  globalThis.fetch = async (input) => {
    const urlStr = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr === "https://hn.algolia.com/api/v1/items/42001234") {
      return Response.json(makeAlgoliaStoryTree(42001234));
    }
    return new Response("Not Found", { status: 404 });
  };

  setClerkJwtVerifierForTests(async (token) =>
    token === owner ? { ok: true, sub: owner } : { ok: false, reason: "invalid_token" }
  );
  setContainerFetchForTests(async (request) => {
    const path = new URL(request.url).pathname;
    if (path === "/v1/internal/accounts/product-session") {
      return existingOwnerReceipt(request, `Bearer ${owner}`);
    }
    return new Response("Not Found", { status: 404 });
  });
  t.after(() => {
    globalThis.fetch = originalFetch;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });

  const env = {
    CONTENT_BUCKET: bucket,
    INTERNAL_WORKER_SECRET: "synthetic-only-worker-key",
  };

  // Unauthenticated lookup / digest / translate fail closed with 401
  const unauthLookup = await worker.fetch(
    new Request("https://readerpod.invalid/v1/hn/lookup?hn_id=42001234"),
    env,
    { waitUntil() {} }
  );
  assert.equal(unauthLookup.status, 401);

  const unauthDigest = await worker.fetch(
    new Request("https://readerpod.invalid/v1/hn/digest", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ hn_id: 42001234 }),
    }),
    env,
    { waitUntil() {} }
  );
  assert.equal(unauthDigest.status, 401);

  // Authenticated lookup succeeds end-to-end through worker.fetch
  const authLookup = await worker.fetch(
    new Request("https://readerpod.invalid/v1/hn/lookup?hn_id=42001234", {
      headers: { Authorization: `Bearer ${owner}` },
    }),
    env,
    { waitUntil() {} }
  );
  assert.equal(authLookup.status, 200);
  const lookupBody = await authLookup.json();
  assert.equal(lookupBody.found, true);
  assert.equal(lookupBody.story.id, 42001234);
});
