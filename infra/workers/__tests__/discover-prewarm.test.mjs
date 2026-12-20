import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import worker, {
  resetEdgeRateLimitStoreForTests,
  setContainerFetchForTests,
} from "../index.ts";
import {
  DISCOVER_PREWARM_DISABLED_REASON,
  drainLegacyPrewarmMessages,
} from "../discover-prewarm.ts";
import { setClerkJwtVerifierForTests } from "../integrations.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

function createMemoryR2() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        uploaded: entry.uploaded,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(entry.bytes);
            controller.close();
          },
        }),
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        async text() {
          return new TextDecoder().decode(entry.bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder().decode(entry.bytes));
        },
        async arrayBuffer() {
          return entry.bytes.buffer.slice(
            entry.bytes.byteOffset,
            entry.bytes.byteOffset + entry.bytes.byteLength
          );
        },
      };
    },
    async head(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return { key, uploaded: entry.uploaded, size: entry.bytes.byteLength };
    },
    async put(key, value, options) {
      let bytes;
      if (typeof value === "string") {
        bytes = new TextEncoder().encode(value);
      } else if (value instanceof ArrayBuffer) {
        bytes = new Uint8Array(value);
      } else if (ArrayBuffer.isView(value)) {
        bytes = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
      } else {
        bytes = new TextEncoder().encode(String(value));
      }
      store.set(key, {
        bytes,
        uploaded: new Date(),
        httpMetadata: options?.httpMetadata || {},
        customMetadata: options?.customMetadata || {},
      });
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) {
        store.delete(k);
      }
    },
    async list({ prefix = "" } = {}) {
      const objects = [];
      for (const [key, entry] of store.entries()) {
        if (key.startsWith(prefix)) {
          objects.push({ key, uploaded: entry.uploaded, size: entry.bytes.byteLength });
        }
      }
      return { objects, truncated: false };
    },
  };
}

function makeOpenAICompatJson(payload) {
  return Response.json({
    id: "chatcmpl-issue14",
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model: "google-vertex-ai/google/gemini-3.8-flash",
    choices: [
      {
        index: 0,
        message: { role: "assistant", content: JSON.stringify(payload) },
        finish_reason: "stop",
      },
    ],
    usage: { prompt_tokens: 42, completion_tokens: 28, total_tokens: 70 },
  });
}

function isProhibitedGenerativeAiUrl(rawUrl) {
  const url = String(rawUrl || "").toLowerCase();
  return (
    url.includes("/google-vertex-ai/") ||
    url.includes("/compat/chat/completions") ||
    url.includes("/custom-fish-audio/") ||
    url.includes("/custom-xiaomi-mimo/") ||
    url.includes("/custom-vercel-ai-gateway/") ||
    url.includes("/v1/translations/") ||
    url.includes("/v1/co-reader/") ||
    url.includes("/v1/ai/coreader/") ||
    url.includes("/v1/tts") ||
    url.includes("/v1/stt/") ||
    url.includes("/audio/synthesize") ||
    url.includes("/audio/transcribe") ||
    url.includes("api.exa.ai") ||
    url.includes("api.apify.com")
  );
}

test("Static boundary: Discover collection/recommendation/cron/queue/workflow modules never import AI generation, translation, summary, TTS, STT, or dead prewarm stubs", () => {
  const workersDir = path.join(REPO_ROOT, "infra/workers");
  const workflowsDir = path.join(REPO_ROOT, "infra/workflows");

  const discoverPipelineFiles = [
    ...fs
      .readdirSync(workersDir)
      .filter(
        (name) =>
          name.endsWith(".ts") &&
          (name.startsWith("discover") ||
            name.startsWith("daily-") ||
            name.startsWith("reading-") ||
            name.startsWith("manual-discover") ||
            name === "free-refresh.ts" ||
            name === "public-reading.ts" ||
            name === "editorial-backfill.ts" ||
            name === "author-jev.ts" ||
            name === "canary.ts")
      )
      .map((name) => path.join(workersDir, name)),
    path.join(workflowsDir, "rss-ingestion.ts"),
  ];

  assert.ok(discoverPipelineFiles.length >= 15, "Expected Discover pipeline modules to be audited");

  const forbiddenImportPatterns = [
    /from\s+["']\.\/ai\/(?:translation|summary|folio-chat|provider|entity)["']/,
    /from\s+["']\.\/stt-proxy["']/,
    /from\s+["']\.\/voices["']/,
    /\b(?:handleLiveBlockTranslation|handleLiveBlockTranslationStream|handleLiveCoReaderAsk|handleCachedTtsSynthesize|handleCachedSttTranscribe)\b/,
    /\b(?:prewarmDiscoverArticle|enqueueDiscoverPrewarmUrls|DISCOVER_AI_PREWARM_ENABLED)\b/,
  ];

  const violations = [];
  for (const filePath of discoverPipelineFiles) {
    const source = fs.readFileSync(filePath, "utf8");
    for (const pattern of forbiddenImportPatterns) {
      if (pattern.test(source)) {
        violations.push(`${path.relative(REPO_ROOT, filePath)} matched ${pattern}`);
      }
    }
  }
  assert.deepEqual(
    violations,
    [],
    `Discover/workflow modules must never couple to generative AI/TTS/STT/dead prewarm stubs: ${violations.join("; ")}`
  );

  // Confirm dead prewarm stubs are gone from index.ts too
  const indexSource = fs.readFileSync(path.join(workersDir, "index.ts"), "utf8");
  assert.equal(indexSource.includes("prewarmDiscoverArticle"), false);
  assert.equal(indexSource.includes("enqueueDiscoverPrewarmUrls"), false);
});

test("Runtime outbound spy: Discover cron, queues, feed/sections/related/signals, search, and save/import trigger ZERO translation/summary/TTS/STT/paid-search calls", async () => {
  resetEdgeRateLimitStoreForTests();
  const bucket = createMemoryR2();
  const nowIso = new Date().toISOString();

  // Seed Discover Zone A public catalog snapshot with both an article and an official podcast RSS enclosure
  await bucket.put(
    "discover/catalog_v1.json",
    JSON.stringify({
      generated_at: nowIso,
      run_completed_at: nowIso,
      item_count: 2,
      podcast_item_count: 1,
      items: [
        {
          canonical_url: "https://aeon.co/essays/calm-reading-systems",
          title: "Calm Reading Systems",
          summary: "Original publisher excerpt describing durable reading software.",
          author_name: "Jane Essayist",
          source_slug: "aeon",
          source_name: "Aeon",
          source_domain: "aeon.co",
          cover_image_url: "https://aeon.co/images/cover.jpg",
          detected_language: "en",
          topics: ["technology"],
          reading_time_minutes: 9,
          word_count: 2025,
          published_at: nowIso,
          discovered_at: nowIso,
          content_kind: "article",
          jev_assessed: true,
          jev_triage_action: "pass",
          jev_content_format: "standalone_essay_or_report",
          jev_composite_score: 0.91,
        },
        {
          canonical_url: "https://podcasts.example.org/episodes/ep-42",
          title: "Episode 42: Distributed Systems",
          summary: "Official RSS episode description.",
          author_name: "Systems Podcast",
          source_slug: "systems-pod",
          source_name: "Systems Podcast",
          source_domain: "podcasts.example.org",
          audio_enclosure_url: "https://cdn.podcasts.example.org/ep-42.mp3",
          detected_language: "en",
          topics: ["technology"],
          reading_time_minutes: 30,
          word_count: 100,
          published_at: nowIso,
          discovered_at: nowIso,
          content_kind: "podcast_episode",
          jev_assessed: true,
          jev_triage_action: "pass",
          jev_composite_score: 0.85,
        },
      ],
    })
  );

  // Seed historical legitimate R2 cache assets that MUST NOT be deleted by Discover runs or legacy drain
  await bucket.put("cache/translations/v1/zh-Hans/historical.json", JSON.stringify({ translated_text: "历史译文" }));
  await bucket.put("cache/summaries/v1/en/historical.json", JSON.stringify({ answer_markdown: "- Historical summary" }));
  await bucket.put("cache/tts/v1/historical.bin", new Uint8Array([1, 2, 3, 4]));

  const signedHeaders = { Authorization: "Bearer prewarm-owner-fixture" };
  const discoverPolicy = {
    "X-ReaderPod-Discover-Policy": "completed-v3",
    "X-ReaderPod-Discover-Completed-V3": "-",
  };
  const prohibitedHits = [];
  const rssQueueSent = [];
  const importQueueSent = [];
  const originalFetch = globalThis.fetch;

  globalThis.fetch = async (input) => {
    const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (isProhibitedGenerativeAiUrl(target)) {
      prohibitedHits.push(target);
      return new Response("forbidden background generative AI call", { status: 500 });
    }
    if (target.includes("cdn.podcasts.example.org")) {
      prohibitedHits.push(`third_party_audio_mirror:${target}`);
      return new Response("forbidden audio mirror", { status: 500 });
    }
    if (target.includes("/v1/internal/imports/process")) {
      return Response.json({ job_id: "job-user-1", status: "completed", deduplicated: false }, { status: 200 });
    }
    if (target.includes("aeon.co/essays/calm-reading-systems")) {
      return new Response(
        "<html><head><title>Calm Reading Systems</title></head><body><article><h1>Calm Reading Systems</h1><p>" +
          "Durable reading software protects reader attention across devices without speculative background AI. ".repeat(15) +
          "</p></article></body></html>",
        { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
      );
    }
    return new Response("<html><head><title>Stub</title></head><body><p>OK</p></body></html>", {
      status: 200,
      headers: { "Content-Type": "text/html" },
    });
  };

  setClerkJwtVerifierForTests(async token =>
    token === "prewarm-owner-fixture"
      ? { ok: true, sub: "user_fixture" }
      : { ok: false, reason: "invalid_signature" }
  );

  setContainerFetchForTests(async (req) => {
    const admission = existingOwnerReceipt(req, signedHeaders.Authorization);
    if (admission) return admission;
    const pathname = new URL(req.url).pathname;
    const projection = req.headers.get("X-ReaderPod-Discover-Projection");
    if (pathname === "/v1/discover/feed" && projection === "personalized") {
      return Response.json({ sections: [] }, { headers: discoverPolicy });
    }
    if (pathname === "/v1/discover/sections/top_picks" && projection === "completed") {
      return new Response(null, { status: 204, headers: discoverPolicy });
    }
    if (pathname === "/v1/discover/related" && req.method === "GET") {
      assert.equal(req.headers.get("Authorization"), signedHeaders.Authorization);
      return Response.json({ cards: [] }, { headers: discoverPolicy });
    }
    if (isProhibitedGenerativeAiUrl(req.url)) {
      prohibitedHits.push(`container:${pathname}`);
      return new Response("forbidden", { status: 500 });
    }
    if (pathname === "/v1/library/imports/existing-readable") {
      // Fresh imports have no existing readable row for this owner.
      return new Response(null, { status: 404 });
    }
    if (pathname === "/v1/library/imports" || pathname === "/v1/library/imports/") {
      return Response.json({ id: "lib-1", status: "ready" }, { status: 201 });
    }
    if (pathname === "/v1/internal/imports/process") {
      return Response.json({ job_id: "job-user-1", status: "completed", deduplicated: false }, { status: 200 });
    }
    return Response.json({ ok: true }, { status: 200 });
  });

  const env = {
    CONTENT_BUCKET: bucket,
    BACKEND_ORIGIN: "https://django.readerpod.internal",
    CF_AIG_TOKEN: "test-aig-token",
    EXA_API_KEY: "test-exa-key",
    APIFY_API_TOKEN: "test-apify-token",
    WORKER_SHARED_SECRET: "worker-secret-test",
    RSS_QUEUE: {
      async send(msg) {
        rssQueueSent.push(msg);
      },
    },
    IMPORT_QUEUE: {
      async send(msg) {
        importQueueSent.push(msg);
      },
      async sendBatch(batch) {
        for (const item of batch) importQueueSent.push(item.body);
      },
    },
    INGESTION_DLQ: {
      async send() {
        assert.fail("No message should be dead-lettered during normal Discover + legacy drain flow");
      },
    },
    AI: {
      async run(model) {
        if (model !== "typesafe/jev-1.14.0") {
          prohibitedHits.push(`workers_ai:${model}`);
        }
        return {};
      },
    },
  };

  try {
    // 1. Scheduled cron tick (:15) — Inbox RSS poll only, zero generative AI, zero discover_prewarm enqueued
    await worker.scheduled(
      { cron: "*/15 * * * *", scheduledTime: Date.parse("2026-12-16T05:15:00Z"), noRetry() {} },
      env,
      { waitUntil() {} }
    );
    assert.equal(rssQueueSent.length, 1);
    assert.equal(rssQueueSent[0].kind, "poll_due_feeds");
    assert.equal(
      importQueueSent.some((m) => m?.kind === "discover_prewarm"),
      false,
      "scheduled() must never enqueue discover_prewarm"
    );

    // 2. Mixed shared IMPORT_QUEUE batch: legacy discover_prewarm safely drained & acked while user import_job succeeds
    let prewarmAcked = 0;
    let userImportAcked = 0;
    await worker.queue(
      {
        queue: "readerpod-import-jobs",
        messages: [
          {
            id: "legacy-prewarm-1",
            attempts: 1,
            body: {
              kind: "discover_prewarm",
              url: "https://aeon.co/essays/calm-reading-systems",
              idempotencyKey: "legacy-k1",
              enqueuedAt: "2026-12-08T12:00:00Z",
            },
            ack() {
              prewarmAcked += 1;
            },
            retry() {
              assert.fail("Legacy discover_prewarm messages must be acked, never retried");
            },
          },
          {
            id: "user-import-1",
            attempts: 1,
            body: {
              kind: "import_job",
              jobId: "job-user-1",
              url: "https://aeon.co/essays/calm-reading-systems",
              idempotencyKey: "user-import-k1",
              enqueuedAt: nowIso,
            },
            ack() {
              userImportAcked += 1;
            },
            retry() {
              assert.fail("Legitimate user import_job should succeed and ack");
            },
          },
        ],
        ackAll() {},
        retryAll() {},
      },
      env,
      { waitUntil() {} }
    );
    assert.equal(prewarmAcked, 1);
    assert.equal(userImportAcked, 1);

    // 3. A guest cannot open Discover; the same product routes still work for a signed-in owner.
    const guestFeed = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/feed"),
      env,
      { waitUntil() {} }
    );
    assert.equal(guestFeed.status, 401);

    const feedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/feed", { headers: signedHeaders }),
      env,
      { waitUntil() {} }
    );
    assert.equal(feedResp.status, 200);
    const feedBody = await feedResp.json();
    const allCards = (feedBody.sections || []).flatMap((s) => s.cards || []);
    assert.ok(allCards.length >= 1, "Discover feed should serve public cards from Zone A catalog");
    const podcastCard = allCards.find((c) => c.content_kind === "podcast_episode");
    if (podcastCard) {
      assert.equal(
        podcastCard.audio_enclosure_url,
        "https://cdn.podcasts.example.org/ep-42.mp3",
        "Official podcast enclosure URL must pass through unchanged"
      );
    }

    const sectionResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/sections/top_picks", { headers: signedHeaders }),
      env,
      { waitUntil() {} }
    );
    assert.equal(sectionResp.status, 200);

    const relatedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/related?url=https%3A%2F%2Faeon.co%2Fessays%2Fcalm-reading-systems", { headers: signedHeaders }),
      env,
      { waitUntil() {} }
    );
    assert.equal(relatedResp.status, 200);

    const signalResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/signals", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...signedHeaders },
        body: JSON.stringify({
          item_url: "https://aeon.co/essays/calm-reading-systems",
          signal: "open",
        }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(signalResp.status, 202);

    const searchResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discovery/search", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...signedHeaders },
        body: JSON.stringify({ query: "distributed systems" }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(searchResp.status, 200);
    const searchJson = await searchResp.json();
    assert.equal(searchJson.disabled_by_policy, true);
    assert.deepEqual(searchJson.results, []);

    const saveResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/library/imports", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...signedHeaders },
        body: JSON.stringify({ url: "https://aeon.co/essays/calm-reading-systems" }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(saveResp.status, 201);

    // 4. Legacy prewarm endpoint returns 410 Gone
    const prewarmEndpointResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/ops/discover/prewarm", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "https://aeon.co/essays/calm-reading-systems" }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(prewarmEndpointResp.status, 410);
    assert.equal((await prewarmEndpointResp.json()).code, "DISCOVER_PREWARM_DISABLED");

    // Verify ZERO prohibited AI/TTS/STT/translation/paid-search/audio-mirror calls across the entire run
    assert.deepEqual(prohibitedHits, [], `Prohibited background AI/media calls detected: ${prohibitedHits.join(", ")}`);

    // Verify historical legitimate R2 cache assets were NOT deleted
    assert.ok(await bucket.get("cache/translations/v1/zh-Hans/historical.json"));
    assert.ok(await bucket.get("cache/summaries/v1/en/historical.json"));
    assert.ok(await bucket.get("cache/tts/v1/historical.bin"));
  } finally {
    globalThis.fetch = originalFetch;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});

test("User-initiated on-demand Translation, Folio Summary, TTS, and STT work cleanly with Zone A R2 cache hits, auth revocation (401), and Zone B/C private cache bypass", async () => {
  resetEdgeRateLimitStoreForTests();
  const bucket = createMemoryR2();
  const originalFetch = globalThis.fetch;
  const counts = { translation: 0, summary: 0, tts: 0, stt: 0 };

  setClerkJwtVerifierForTests(async (token) => {
    if (token === "valid-user-jwt") return { ok: true, sub: "user_valid_1" };
    if (token === "expired-user-jwt") return { ok: false, reason: "token_expired" };
    return { ok: false, reason: "invalid_signature" };
  });

  setContainerFetchForTests(async (req) => {
    const admission = existingOwnerReceipt(req, "Bearer valid-user-jwt");
    if (admission) return admission;
    const pathname = new URL(req.url).pathname;
    if (pathname === "/v1/reader-audio/audio/synthesize") {
      counts.tts += 1;
      return new Response(new Uint8Array([0x49, 0x44, 0x33, 0x04, counts.tts]), {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    }
    if (pathname === "/v1/reader-audio/audio/transcribe") {
      counts.stt += 1;
      return Response.json(
        {
          provider: "vercel_ai_gateway",
          model: "fish-audio/transcribe-2-pro",
          text: `Transcript run #${counts.stt}`,
          language: "en",
          duration_seconds: 12.5,
          segments: [{ start_ms: 0, end_ms: 2500, text: `Transcript run #${counts.stt}` }],
        },
        { status: 200 }
      );
    }
    return new Response("not found", { status: 404 });
  });

  globalThis.fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const bodyText = typeof init?.body === "string" ? init.body : "";
    if (url.includes("/compat/chat/completions")) {
      if (bodyText.includes("structured article brief")) {
        counts.summary += 1;
        return makeOpenAICompatJson({
          bullets: [
            `Summary #${counts.summary}: durable reading tools cache public articles in Zone A.`,
            "Background AI pre-warming is disabled across Discover pipelines.",
            "On-demand user requests reuse authorized R2 caches cleanly.",
            "Private Zone C content always bypasses shared Zone A R2 caches.",
          ],
        });
      }
      counts.translation += 1;
      return makeOpenAICompatJson({
        elements: [
          {
            locator_id: "b1",
            translated_text: `按需翻译结果 #${counts.translation}：用户主动请求翻译完全不受影响。`,
          },
        ],
      });
    }
    if (url.includes("private-extract.example.org/memo")) {
      return new Response(
        "<html><head><title>Private Memo</title></head><body><article><h1>Private Memo</h1><p>" +
          "Private Zone C extracted content must bypass shared Zone A R2 cache completely. ".repeat(12) +
          "</p></article></body></html>",
        { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
      );
    }
    return new Response("unexpected fetch", { status: 500 });
  };

  const strictEnv = {
    CONTENT_BUCKET: bucket,
    CF_AIG_TOKEN: "test-aig-token",
    CLERK_ISSUER: "https://clerk.example.test",
    CLERK_JWKS_URL: "https://clerk.example.test/.well-known/jwks.json",
    EDGE_REQUIRE_AUTH: "true",
    WORKER_SHARED_SECRET: "worker-secret-test",
  };
  const validAuthHeaders = {
    "Content-Type": "application/json",
    Authorization: "Bearer valid-user-jwt",
  };
  const revokedAuthHeaders = {
    "Content-Type": "application/json",
    Authorization: "Bearer expired-user-jwt",
  };

  try {
    // --- 1. Translation: MISS -> Zone A R2 HIT -> 401 on revoked token -> BYPASS on Zone C private ---
    const trBody = {
      target_lang: "zh-Hans",
      article_title: "Calm Systems",
      blocks: [{ locator_id: "b1", text: "On-demand user translation works cleanly with shared Zone A cache." }],
    };
    const trMiss = await worker.fetch(
      new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(trBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(trMiss.status, 200);
    assert.equal(trMiss.headers.get("X-ReaderPod-Cache"), "MISS");
    assert.equal(counts.translation, 1);

    const trHit = await worker.fetch(
      new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(trBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(trHit.status, 200);
    assert.equal(trHit.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(counts.translation, 1, "Zone A cache HIT must not invoke translation upstream");

    const trRevoked = await worker.fetch(
      new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: revokedAuthHeaders,
        body: JSON.stringify(trBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(trRevoked.status, 401, "Revoked token must be blocked before reading Zone A translation cache");

    const r2CountBeforePrivateTr = bucket.store.size;
    const trPrivate = await worker.fetch(
      new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify({ ...trBody, visibility_zone: "private" }),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(trPrivate.status, 200);
    assert.equal(trPrivate.headers.get("X-ReaderPod-Cache"), "BYPASS");
    assert.equal(trPrivate.headers.get("Cache-Control"), "private, no-store");
    assert.equal(counts.translation, 2, "Private translation must bypass Zone A cache read");
    assert.equal(bucket.store.size, r2CountBeforePrivateTr, "Private translation must never write to Zone A R2 cache");

    // --- 2. Folio Summary: MISS -> Zone A R2 HIT -> 401 on revoked token -> BYPASS on Zone C private ---
    const sumBody = {
      article_title: "Calm Systems",
      response_language: "en",
      blocks: [{ locator_id: "b1", plain_text: "Durable reading tools cache public summaries in Zone A." }],
    };
    const sumMiss = await worker.fetch(
      new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(sumBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sumMiss.status, 200);
    assert.equal(sumMiss.headers.get("X-ReaderPod-Cache"), "MISS");
    assert.equal(counts.summary, 1);

    const sumHit = await worker.fetch(
      new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(sumBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sumHit.status, 200);
    assert.equal(sumHit.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(counts.summary, 1);

    const sumRevoked = await worker.fetch(
      new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
        method: "POST",
        headers: revokedAuthHeaders,
        body: JSON.stringify(sumBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sumRevoked.status, 401);

    const r2CountBeforePrivateSum = bucket.store.size;
    const sumPrivate = await worker.fetch(
      new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify({ ...sumBody, visibility_zone: "private" }),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sumPrivate.status, 200);
    assert.equal(sumPrivate.headers.get("X-ReaderPod-Cache"), "BYPASS");
    assert.equal(sumPrivate.headers.get("Cache-Control"), "private, no-store");
    assert.equal(counts.summary, 2);
    assert.equal(bucket.store.size, r2CountBeforePrivateSum);

    // --- 3. TTS: MISS -> Zone A R2 HIT -> 401 on revoked token -> BYPASS on Zone C private ---
    const ttsBody = {
      text: "Listen on demand with authorized Zone A audio caching.",
      provider: "edge_tts",
      voice_id: "en-US-AriaNeural",
      language: "en",
    };
    const ttsMiss = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(ttsBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(ttsMiss.status, 200);
    assert.equal(ttsMiss.headers.get("X-ReaderPod-Cache"), "MISS");
    await ttsMiss.arrayBuffer();
    assert.equal(counts.tts, 1);

    // Allow background tee stream cache write to settle
    await new Promise((r) => setTimeout(r, 15));

    const ttsHit = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(ttsBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(ttsHit.status, 200);
    assert.equal(ttsHit.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(counts.tts, 1, "Zone A TTS cache HIT must not invoke synthesis upstream");

    const ttsRevoked = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: revokedAuthHeaders,
        body: JSON.stringify(ttsBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(ttsRevoked.status, 401, "Revoked token must be blocked before reading Zone A TTS cache");

    const r2CountBeforePrivateTts = bucket.store.size;
    const ttsPrivate = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify({ ...ttsBody, visibility_zone: "private" }),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(ttsPrivate.status, 200);
    assert.equal(ttsPrivate.headers.get("X-ReaderPod-Cache"), "BYPASS");
    assert.equal(ttsPrivate.headers.get("Cache-Control"), "private, no-store");
    await ttsPrivate.arrayBuffer();
    assert.equal(counts.tts, 2);
    assert.equal(bucket.store.size, r2CountBeforePrivateTts);

    // --- 4. STT: MISS -> Zone A R2 HIT -> 401 on unauthenticated/revoked token (no cache-hit bypass!) -> BYPASS on private ---
    const sttBody = {
      audio_url: "https://cdn.podcasts.example.org/ep-42.mp3",
      language: "en",
      verbatim: false,
    };
    const sttMiss = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(sttBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sttMiss.status, 200);
    assert.equal(sttMiss.headers.get("X-ReaderPod-Cache"), "MISS");
    assert.equal(counts.stt, 1);

    const sttHit = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify(sttBody),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sttHit.status, 200);
    assert.equal(sttHit.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(counts.stt, 1, "Zone A STT cache HIT must not invoke container transcription");

    // Unauthenticated request even when EDGE_REQUIRE_AUTH is unset MUST still be rejected before reading R2 cache!
    const sttUnauth = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(sttBody),
      }),
      { ...strictEnv, EDGE_REQUIRE_AUTH: undefined },
      { waitUntil() {} }
    );
    assert.equal(sttUnauth.status, 401, "Unauthenticated STT request must never read cached R2 transcripts");

    // Revoked/expired token even when EDGE_REQUIRE_AUTH is unset (CLERK_JWKS_URL present) MUST be rejected before reading R2!
    const sttRevoked = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: revokedAuthHeaders,
        body: JSON.stringify(sttBody),
      }),
      { ...strictEnv, EDGE_REQUIRE_AUTH: undefined },
      { waitUntil() {} }
    );
    assert.equal(sttRevoked.status, 401, "Revoked token must never bypass STT auth via R2 cache hit");

    const r2CountBeforePrivateStt = bucket.store.size;
    const sttPrivate = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify({ ...sttBody, visibility_zone: "private" }),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(sttPrivate.status, 200);
    assert.equal(sttPrivate.headers.get("X-ReaderPod-Cache"), "BYPASS");
    assert.equal(sttPrivate.headers.get("Cache-Control"), "private, no-store");
    assert.equal(counts.stt, 2);
    assert.equal(bucket.store.size, r2CountBeforePrivateStt);

    // --- 5. Extract: private visibility_zone bypasses Zone A cache/extract/v6/ read & write ---
    const extractKeysBefore = [...bucket.store.keys()].filter((k) => k.startsWith("cache/extract/"));
    const extractPrivate = await worker.fetch(
      new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: validAuthHeaders,
        body: JSON.stringify({
          url: "https://private-extract.example.org/memo",
          visibility_zone: "private",
        }),
      }),
      strictEnv,
      { waitUntil() {} }
    );
    assert.equal(extractPrivate.status, 200);
    assert.equal(extractPrivate.headers.get("X-ReaderPod-Cache"), "BYPASS");
    assert.equal(extractPrivate.headers.get("Cache-Control"), "private, no-store");
    const extractKeysAfter = [...bucket.store.keys()].filter((k) => k.startsWith("cache/extract/"));
    assert.deepEqual(extractKeysAfter, extractKeysBefore, "Private extract must never write to Zone A cache/extract/");
  } finally {
    globalThis.fetch = originalFetch;
    setContainerFetchForTests(null);
    setClerkJwtVerifierForTests(null);
  }
});

test("drainLegacyPrewarmMessages logs discover_prewarm_cancelled_legacy and acks every legacy message without side effects", () => {
  const logs = [];
  const originalInfo = console.info;
  console.info = (...args) => logs.push(args.join(" "));
  try {
    let acks = 0;
    const summary = drainLegacyPrewarmMessages([
      {
        body: {
          kind: "discover_prewarm",
          url: "https://aeon.co/essays/example#fragment",
          idempotencyKey: "k-1",
          enqueuedAt: "2026-12-08T00:00:00Z",
        },
        ack() {
          acks += 1;
        },
      },
    ]);
    assert.equal(summary.drained, 1);
    assert.equal(summary.reason, DISCOVER_PREWARM_DISABLED_REASON);
    assert.deepEqual(summary.urls, ["https://aeon.co/essays/example"]);
    assert.equal(acks, 1);
    assert.ok(
      logs.some((line) => line.includes("discover_prewarm_cancelled_legacy")),
      "Draining legacy discover_prewarm messages must emit structured discover_prewarm_cancelled_legacy log"
    );
  } finally {
    console.info = originalInfo;
  }
});

test("iOS static boundary: zero implicit Cloud STT triggers and default-off automatic translation/summary on open", () => {
  const iosAppRoot = path.join(REPO_ROOT, "ios/Apps/ReaderPodApp");
  const swiftFiles = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const fullPath = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(fullPath);
      else if (entry.isFile() && entry.name.endsWith(".swift")) swiftFiles.push(fullPath);
    }
  };
  walk(iosAppRoot);

  const automaticSttHits = swiftFiles.flatMap((file) => {
    const source = fs.readFileSync(file, "utf8");
    return source.includes("transcribeAudioViaCloudSTT") || source.includes("Auto Cloud STT fallback")
      ? [path.relative(REPO_ROOT, file)]
      : [];
  });
  assert.deepEqual(
    automaticSttHits,
    [],
    "automatic/background Cloud STT helpers must not exist in iOS save/open/refresh/sync paths"
  );

  const storeSource = fs.readFileSync(
    path.join(iosAppRoot, "Features/Library/ReaderPodAppStore.swift"),
    "utf8"
  );
  assert.equal(
    storeSource.includes("CloudSTTClient.transcribeStream"),
    false,
    "ReaderPodAppStore automatic library sync/self-healing must never invoke STT"
  );

  const readerModelsSource = fs.readFileSync(
    path.join(iosAppRoot, "Features/Reader/ReaderModels.swift"),
    "utf8"
  );
  assert.ok(
    readerModelsSource.includes("public var autoTranslateArticles: Bool = false"),
    "autoTranslateArticles must default to false"
  );

  const readerViewSource = fs.readFileSync(
    path.join(iosAppRoot, "Features/Reader/ArticleReaderView.swift"),
    "utf8"
  );
  assert.ok(
    readerViewSource.includes("@State private var isSummaryExpanded: Bool = false"),
    "InlineArticleSummaryCard must default to collapsed so opening an article never auto-generates a summary"
  );
});

test("retired prewarm bursts acknowledge each delivery once, including duplicate URLs", t => {
  const logs = t.mock.method(console, "info", () => {});
  t.mock.method(globalThis, "fetch", () => assert.fail("retired work must stay offline"));
  for (const size of [0, 1, 2, 19, 100]) {
    const acknowledgements = Array(size).fill(0);
    const urls = Array.from({ length: size }, (_, i) => "https://news.example/essay/" + ((i * 7) % 11));
    const messages = urls.map((url, i) => ({
      body: { kind: "discover_prewarm", url },
      ack: () => { acknowledgements[i]++; },
      retry: () => assert.fail("legacy delivery scheduled again"),
    }));
    const prior = logs.mock.callCount();
    const summary = drainLegacyPrewarmMessages(messages);
    assert.equal(summary.drained, size);
    assert.equal(summary.reason, DISCOVER_PREWARM_DISABLED_REASON);
    assert.deepEqual(summary.urls, urls);
    assert.deepEqual(acknowledgements, Array(size).fill(1));
    assert.equal(logs.mock.callCount() - prior, Number(size > 0));
  }
});
