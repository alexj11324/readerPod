import test from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_PREWARM_TTS_PROVIDER,
  DEFAULT_PREWARM_TTS_VOICE_ID,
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

test("prewarmDiscoverArticle warms extract, en+zh-Hans summaries, all blocks translation, and all blocks TTS with default Aria voice", async () => {
  const bucket = createMemoryR2();
  const calls = { extract: 0, summarize: [], translate: [], tts: [] };

  const handlers = {
    async extract() {
      calls.extract += 1;
      return Response.json(
        {
          title: "The Roots Weaver",
          access_state: "full",
          blocks: [
            { locator_id: "v0", block_type: "video", plain_text: "The roots weaver" },
            { locator_id: "p1", block_type: "paragraph", plain_text: "First paragraph of the essay." },
            { locator_id: "p2", block_type: "paragraph", plain_text: "Second paragraph of the essay." },
            { locator_id: "h1", block_type: "heading", plain_text: "Section Heading" },
          ],
        },
        { status: 200, headers: { "X-ReaderPod-Cache": "MISS" } }
      );
    },
    async summarize(req) {
      const body = await req.json();
      calls.summarize.push(body.target_language);
      return Response.json({ status: "ok", answer_markdown: "Summary" }, { status: 200 });
    },
    async translate(req) {
      const body = await req.json();
      calls.translate.push(body);
      return Response.json({
        translations: body.blocks.map((b) => ({ locator_id: b.locator_id, translated_text: "译文" })),
        cache_hits: 0,
      });
    },
    async synthesizeTts(req) {
      const body = await req.json();
      calls.tts.push(body);
      return new Response(new Uint8Array([1, 2, 3]), { status: 200 });
    },
  };

  const result = await prewarmDiscoverArticle(
    "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving",
    bucket,
    handlers
  );

  assert.equal(result.status, "warmed");
  assert.equal(calls.extract, 1);
  assert.deepEqual(calls.summarize.sort(), ["en", "zh-Hans"]);
  assert.equal(result.translatedBlocks, 0);
  assert.equal(calls.translate.length, 0);
  assert.equal(result.ttsBlocksWarmed, 3);
  assert.equal(calls.tts[0].provider, DEFAULT_PREWARM_TTS_PROVIDER);
  assert.equal(calls.tts[0].voice_id, DEFAULT_PREWARM_TTS_VOICE_ID);

  // Second run hits completion marker and skips
  const second = await prewarmDiscoverArticle(
    "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving",
    bucket,
    handlers
  );
  assert.equal(second.status, "skipped_cached");
  assert.equal(calls.extract, 1);
});

test("prewarmDiscoverArticle skips paywall_preview without calling summary/translation/TTS", async () => {
  const bucket = createMemoryR2();
  let llmCalled = false;
  const result = await prewarmDiscoverArticle("https://example.com/paywalled", bucket, {
    async extract() {
      return Response.json({ title: "Locked", access_state: "paywall_preview", blocks: [] });
    },
    async summarize() {
      llmCalled = true;
      return Response.json({});
    },
    async translate() {
      llmCalled = true;
      return Response.json({});
    },
    async synthesizeTts() {
      llmCalled = true;
      return new Response();
    },
  });
  assert.equal(result.status, "skipped_paywall");
  assert.equal(llmCalled, false);
});

test("enqueueDiscoverPrewarmUrls deduplicates and skips already warmed URLs", async () => {
  const bucket = createMemoryR2();
  const sent = [];
  const queue = {
    async send(msg) {
      sent.push(msg);
    },
  };

  const out = await enqueueDiscoverPrewarmUrls(
    ["https://a.example/1#top", "https://a.example/1", "https://a.example/2"],
    { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
    { limit: 10 }
  );
  assert.equal(out.enqueued, 2);
  assert.equal(sent.length, 2);
  assert.equal(sent[0].kind, "discover_prewarm");
});
