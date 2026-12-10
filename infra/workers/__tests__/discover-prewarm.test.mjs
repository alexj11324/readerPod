import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import worker from "../index.ts";
import {
  DISCOVER_AI_PREWARM_ENABLED,
  DISCOVER_PREWARM_DISABLED_REASON,
  drainLegacyPrewarmMessages,
  enqueueDiscoverPrewarmUrls,
  prewarmDiscoverArticle,
} from "../discover-prewarm.ts";

function createMemoryR2() {
  const map = new Map();
  return {
    map,
    async get(key) {
      const val = map.get(key);
      if (val === undefined) return null;
      return {
        async json() {
          return JSON.parse(val);
        },
      };
    },
    async put(key, value) {
      map.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

test("Discover V2 disables all background AI pre-warming (zero extract/summary/translation/TTS calls)", async () => {
  assert.equal(DISCOVER_AI_PREWARM_ENABLED, false);
  const bucket = createMemoryR2();
  const calls = { extract: 0, summarize: 0, translate: 0, tts: 0 };

  const handlers = {
    async extract() {
      calls.extract += 1;
      return Response.json({});
    },
    async summarize() {
      calls.summarize += 1;
      return Response.json({});
    },
    async translate() {
      calls.translate += 1;
      return Response.json({});
    },
    async synthesizeTts() {
      calls.tts += 1;
      return new Response();
    },
  };

  const result = await prewarmDiscoverArticle(
    "https://aeon.co/essays/example-essay",
    bucket,
    handlers
  );

  assert.equal(result.status, "disabled_by_policy");
  assert.equal(result.reason, DISCOVER_PREWARM_DISABLED_REASON);
  assert.equal(calls.extract, 0);
  assert.equal(calls.summarize, 0);
  assert.equal(calls.translate, 0);
  assert.equal(calls.tts, 0);
  assert.equal(result.summariesWarmed, 0);
  assert.equal(result.translatedBlocks, 0);
  assert.equal(result.ttsBlocksWarmed, 0);
});

test("enqueueDiscoverPrewarmUrls is a strict no-op with zero queue sends", async () => {
  const bucket = createMemoryR2();
  const sent = [];
  const queue = {
    async send(msg) {
      sent.push(msg);
    },
  };

  const out = await enqueueDiscoverPrewarmUrls(
    ["https://a.example/1", "https://a.example/2"],
    { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
    { limit: 10, force: true }
  );
  assert.equal(out.enqueued, 0);
  assert.equal(out.disabled, true);
  assert.equal(out.reason, DISCOVER_PREWARM_DISABLED_REASON);
  assert.equal(sent.length, 0);
});

test("legacy discover_prewarm queue messages are safely drained & acked without deleting shared queue or calling AI", async () => {
  let ackCount = 0;
  let fetchCalled = false;
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => {
    fetchCalled = true;
    return new Response("unexpected", { status: 500 });
  };

  try {
    const legacyMessages = [
      {
        id: "legacy-1",
        attempts: 1,
        body: {
          kind: "discover_prewarm",
          url: "https://aeon.co/essays/old-queued-article",
          idempotencyKey: "discover-prewarm-1",
          enqueuedAt: "2026-12-08T12:00:00Z",
        },
        ack() {
          ackCount += 1;
        },
        retry() {
          assert.fail("Legacy prewarm messages must be acked, not retried");
        },
      },
    ];

    const summary = drainLegacyPrewarmMessages(legacyMessages);
    assert.equal(summary.drained, 1);
    assert.equal(ackCount, 1);

    // Also test full worker.queue() routing
    ackCount = 0;
    await worker.queue(
      {
        queue: "readerpod-import-jobs",
        messages: legacyMessages,
        ackAll() {},
        retryAll() {},
      },
      { CONTENT_BUCKET: createMemoryR2() },
      { waitUntil() {} }
    );
    assert.equal(ackCount, 1);
    assert.equal(fetchCalled, false);
  } finally {
    globalThis.fetch = originalFetch;
  }
});


test("iOS automatic library self-healing has no implicit Cloud STT trigger", () => {
  const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
  const iosAppRoot = path.join(repoRoot, "ios/Apps/ReaderPodApp");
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
      ? [path.relative(repoRoot, file)]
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
});

test("POST /v1/ops/discover/prewarm returns 410 Gone (DISCOVER_PREWARM_DISABLED)", async () => {
  const resp = await worker.fetch(
    new Request("https://api.readerpod.app/v1/ops/discover/prewarm", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: "https://aeon.co/essays/test" }),
    }),
    { CONTENT_BUCKET: createMemoryR2() },
    { waitUntil() {} }
  );
  assert.equal(resp.status, 410);
  const body = await resp.json();
  assert.equal(body.code, "DISCOVER_PREWARM_DISABLED");
});
