import assert from "node:assert/strict";
import { afterEach, describe, it } from "node:test";

import {
  getActiveFishNativeConcurrencyForTests,
  handleCachedTtsSynthesize,
  resetFishNativeConcurrencyForTests,
} from "../index.ts";

function createInMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const bytes = entry.bytes;
      return {
        key,
        size: bytes.byteLength,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(bytes);
            controller.close();
          },
        }),
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      const bytes =
        value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : new TextEncoder().encode(String(value));
      store.set(key, {
        bytes,
        httpMetadata: options?.httpMetadata || {},
        customMetadata: options?.customMetadata || {},
      });
    },
  };
}

function makeTtsRequest(body, signal) {
  return new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: typeof body === "string" ? body : JSON.stringify(body),
    signal,
  });
}

describe("Issue #5 Streaming TTS Acceptance: TTFB, Long-Doc, Cancellation, Concurrency, 429 & Billing", () => {
  afterEach(() => {
    resetFishNativeConcurrencyForTests();
  });

  it("TTFB fast path: streams chunk 0 immediately before upstream EOF and launches zero Vercel hedge when fast", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2027-01-01T07:59:59.999Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    const chunk1 = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0x01, 0x02]);
    const chunk2 = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0x03, 0x04]);
    let releaseChunk2 = null;
    const fetchedUrls = [];

    globalThis.fetch = async (url) => {
      fetchedUrls.push(String(url));
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(chunk1);
          releaseChunk2 = () => {
            controller.enqueue(chunk2);
            controller.close();
          };
        },
      });
      return new Response(stream, {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    };

    try {
      const resp = await handleCachedTtsSynthesize(
        makeTtsRequest({
          text: "First paragraph streaming immediately without waiting for EOF.",
          provider: "fish_audio",
          voice_id: "933563129e564b19a115bedd57b7406a",
          language: "en",
        }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket, FISH_TTS_HEDGE_DELAY_MS: "500" },
        ctx
      );

      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("X-ReaderPod-TTS-Provider"), "fish_audio_stream");
      assert.equal(fetchedUrls.length, 1, "Fast native first byte must not trigger Vercel hedge");
      assert.equal(getActiveFishNativeConcurrencyForTests(), 1, "Active stream holds 1 Fish slot until EOF");

      const reader = resp.body.getReader();
      const first = await reader.read();
      assert.equal(first.done, false);
      assert.deepEqual(first.value, chunk1, "Client receives chunk 0 before chunk 2 is even produced");
      assert.equal(bucket.store.size, 0, "Incomplete stream must not write to R2 before EOF");

      // Now finish upstream stream
      releaseChunk2();
      const second = await reader.read();
      assert.equal(second.done, false);
      assert.deepEqual(second.value, chunk2);
      const end = await reader.read();
      assert.equal(end.done, true);
      await Promise.all(bg);

      assert.equal(getActiveFishNativeConcurrencyForTests(), 0, "Slot released cleanly on EOF");
      assert.equal(bucket.store.size, 1, "Complete MP3 cached in R2 after clean EOF");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Long-article continuous playback: 12 mixed EN/ZH-Hans paragraphs keep exact order, same voice, and 0 synthesis on replay", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    const voiceId = "cf71d823861b4e0eadff1672d646da36";
    const paragraphs = [
      "Chapter 1: Memory bandwidth governs LLM inference latency in 2026.",
      "在过去一年里，AI 推理基础设施从算力受限逐步转向 HBM 内存带宽受限。",
      "Consider GPT-4, Claude 3.7, and Gemini 2.5 running at 128k context windows.",
      "量化技术（FP8 / INT4）可将权重传输量减少 50% 至 75%，显著提升首音和吞吐。",
      "In long-form essays, prosody continuity across paragraphs matters more than isolated demos.",
      "同一篇文章的朗读必须保持叙述者音色一致，绝不允许中途静默切换为其他音色。",
      "Paragraph 7 discusses numbers: $15.00 per 1M characters, 44.1 kHz, 128 kbps MP3.",
      "第八段测试中英文混排：Cloudflare Workers + R2 缓存命中时新增 TTS 调用必须为 0。",
      "Latency budgets target < 1.2s time-to-first-audio on cold paragraphs and < 150ms on cached reads.",
      "第十段验证长文连续播放不会丢段、不会重复，也不会因为前一段结束而中断。",
      "Penultimate paragraph verifies steady-state streaming across 10+ consecutive segments.",
      "最终段：全篇 12 段均应完整缓存，二次回放全部命中 R2 缓存。",
    ];

    const seenVoices = new Set();
    const synthesizedTexts = [];

    globalThis.fetch = async (url, init) => {
      assert.match(String(url), /\/custom-fish-audio\/v1\/tts$/);
      const body = JSON.parse(String(init?.body || "{}"));
      seenVoices.add(body.reference_id);
      synthesizedTexts.push(body.text);
      const tag = new TextEncoder().encode(`MP3::${synthesizedTexts.length}::${body.text.slice(0, 12)}`);
      const half = Math.floor(tag.byteLength / 2);
      const parts = [tag.slice(0, half), tag.slice(half)];
      let idx = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (idx < parts.length) {
            controller.enqueue(parts[idx++]);
          } else {
            controller.close();
          }
        },
      });
      return new Response(stream, { status: 200, headers: { "Content-Type": "audio/mpeg" } });
    };

    try {
      const firstPassOutputs = [];
      for (const p of paragraphs) {
        const resp = await handleCachedTtsSynthesize(
          makeTtsRequest({ text: p, provider: "fish_audio", voice_id: voiceId, language: "zh" }),
          { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
          ctx
        );
        assert.equal(resp.status, 200);
        assert.equal(resp.headers.get("X-ReaderPod-Cache"), "MISS");
        assert.equal(resp.headers.get("X-ReaderPod-TTS-Provider"), "fish_audio_stream");
        firstPassOutputs.push(new Uint8Array(await resp.arrayBuffer()));
      }
      await Promise.all(bg);

      assert.equal(synthesizedTexts.length, paragraphs.length);
      assert.deepEqual(synthesizedTexts, paragraphs);
      assert.deepEqual([...seenVoices], [voiceId], "Voice ID must remain identical across every paragraph");
      assert.equal(getActiveFishNativeConcurrencyForTests(), 0);

      // Replay full 12-paragraph article: 100% R2 cache hits, ZERO additional synthesis calls
      for (let i = 0; i < paragraphs.length; i += 1) {
        const replay = await handleCachedTtsSynthesize(
          makeTtsRequest({ text: paragraphs[i], provider: "fish_audio", voice_id: voiceId, language: "zh" }),
          { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
          ctx
        );
        assert.equal(replay.status, 200);
        assert.equal(replay.headers.get("X-ReaderPod-Cache"), "HIT");
        assert.equal(replay.headers.get("X-ReaderPod-TTS-Provider"), "fish_audio_stream");
        assert.deepEqual(new Uint8Array(await replay.arrayBuffer()), firstPassOutputs[i]);
      }
      assert.equal(synthesizedTexts.length, paragraphs.length, "Replay must trigger 0 new TTS synthesis calls");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Cancellation mid-stream aborts upstream fetch immediately, releases Fish concurrency slot, and caches ZERO partial garbage", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    let upstreamAborted = false;
    const chunk1 = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0xaa, 0xbb]);

    globalThis.fetch = async (_url, init) => {
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(chunk1);
          init?.signal?.addEventListener("abort", () => {
            upstreamAborted = true;
            try {
              controller.error(new DOMException("Aborted", "AbortError"));
            } catch {
              // Ignore
            }
          });
        },
      });
      return new Response(stream, { status: 200, headers: { "Content-Type": "audio/mpeg" } });
    };

    try {
      const resp = await handleCachedTtsSynthesize(
        makeTtsRequest({
          text: "User hits skip halfway through streaming this paragraph.",
          provider: "fish_audio",
          voice_id: "933563129e564b19a115bedd57b7406a",
        }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        ctx
      );
      assert.equal(resp.status, 200);
      assert.equal(getActiveFishNativeConcurrencyForTests(), 1);

      const reader = resp.body.getReader();
      const first = await reader.read();
      assert.deepEqual(first.value, chunk1);

      // Client cancels mid-stream (pause/skip/switch voice)
      await reader.cancel("user_skipped_paragraph");
      await Promise.all(bg);

      assert.equal(upstreamAborted, true, "Cancelling client stream must abort upstream fetch immediately");
      assert.equal(getActiveFishNativeConcurrencyForTests(), 0, "Fish concurrency slot must be freed on cancel");
      assert.equal(bucket.store.size, 0, "Cancelled partial audio must NEVER be written to R2");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Pre-TTFB request cancellation aborts both Fish native and Vercel hedge without leaking slots or R2 writes", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const bucket = createInMemoryR2Bucket();
    const env = { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket, FISH_TTS_HEDGE_DELAY_MS: "15" };
    for (const [id, voice, text] of [
      ["fish_en_aria", "933563129e564b19a115bedd57b7406a", "Cancel before first audio byte arrives."],
      ["fish_yutong", "cf71d823861b4e0eadff1672d646da36", "声音开始之前取消朗读。"],
    ]) {
      for (const stopAfter of [1, 2]) {
        const request = new AbortController();
        const started = [], aborted = [];
        const transport = t.mock.method(globalThis, "fetch", async (url, { body, signal }) => {
          const payload = JSON.parse(body);
          const path = new URL(url).pathname;
          const route = path.endsWith("/custom-fish-audio/v1/tts") ? "native"
            : path.endsWith("/custom-vercel-ai-gateway/v4/ai/speech-model") ? "hedge" : path;
          started.push([route, payload.reference_id ?? payload.voice, payload.text]);
          return new Promise((_resolve, reject) => {
            signal.addEventListener("abort", () => {
              aborted.push(route);
              reject(new DOMException("Aborted", "AbortError"));
            });
            if (started.length === stopAfter) queueMicrotask(() => request.abort());
          });
        });
        const resp = await handleCachedTtsSynthesize(
          makeTtsRequest({ text, provider: "fish_audio", voice_id: stopAfter === 1 ? voice : id }, request.signal), env
        );
        transport.mock.restore();
        assert.equal(resp.status, 499);
        assert.equal((await resp.json()).code, "TTS_REQUEST_CANCELLED");
        const expected = ["native", "hedge"].slice(0, stopAfter);
        assert.deepEqual(started, expected.map(route => [route, voice, text]));
        assert.deepEqual(aborted.sort(), expected.toSorted());
        assert.equal(getActiveFishNativeConcurrencyForTests(), 0);
        assert.equal(bucket.store.size, 0);
      }
    }
  });

  it("Mid-stream upstream error discards partial bytes and never poisons R2 cache", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };

    globalThis.fetch = async () => {
      let step = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (step === 0) {
            step += 1;
            controller.enqueue(new Uint8Array([0xff, 0xfb, 0x90, 0xc4]));
          } else {
            controller.error(new Error("upstream socket reset"));
          }
        },
      });
      return new Response(stream, { status: 200, headers: { "Content-Type": "audio/mpeg" } });
    };

    try {
      const resp = await handleCachedTtsSynthesize(
        makeTtsRequest({
          text: "Stream resets after first chunk.",
          provider: "fish_audio",
          voice_id: "933563129e564b19a115bedd57b7406a",
        }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        ctx
      );
      assert.equal(resp.status, 200);
      await assert.rejects(() => resp.arrayBuffer(), /upstream socket reset/);
      await Promise.all(bg);
      assert.equal(getActiveFishNativeConcurrencyForTests(), 0);
      assert.equal(bucket.store.size, 0, "Errored partial stream must never be cached in R2");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fish 5-slot concurrency cap routes 6th concurrent call to same-voice Vercel Fish without hammering native, and recovers on release", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const controllers = [];
    let nativeFetches = 0;
    let vercelFetches = 0;
    const vercelAudio = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0x55, 0x66]);

    globalThis.fetch = async (url) => {
      const target = String(url);
      if (target.endsWith("/custom-fish-audio/v1/tts")) {
        nativeFetches += 1;
        const stream = new ReadableStream({
          start(controller) {
            controller.enqueue(new Uint8Array([0xff, 0xfb, 0x90, 0xc4, nativeFetches]));
            controllers.push(controller);
          },
        });
        return new Response(stream, { status: 200, headers: { "Content-Type": "audio/mpeg" } });
      }
      if (target.endsWith("/custom-vercel-ai-gateway/v4/ai/speech-model")) {
        vercelFetches += 1;
        return Response.json({ audio: Buffer.from(vercelAudio).toString("base64") });
      }
      throw new Error(`Unexpected URL ${target}`);
    };

    try {
      const openResponses = [];
      for (let i = 0; i < 5; i += 1) {
        const r = await handleCachedTtsSynthesize(
          makeTtsRequest({ text: `Active paragraph ${i}`, provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
          { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket }
        );
        assert.equal(r.status, 200);
        assert.equal(r.headers.get("X-ReaderPod-TTS-Provider"), "fish_audio_stream");
        openResponses.push(r);
      }
      assert.equal(getActiveFishNativeConcurrencyForTests(), 5);
      assert.equal(nativeFetches, 5);

      // 6th concurrent call must NOT hit native Fish (would 429); routes directly to same-voice Vercel Fish
      const sixth = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Sixth concurrent paragraph", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket }
      );
      assert.equal(sixth.status, 200);
      assert.equal(sixth.headers.get("X-ReaderPod-TTS-Provider"), "vercel_fish_s3_pro");
      assert.equal(nativeFetches, 5, "6th call must respect 5-slot Fish cap");
      assert.equal(vercelFetches, 1);

      // Release all 5 open streams and verify slots drop cleanly to 0
      for (const c of controllers) {
        c.close();
      }
      for (const r of openResponses) {
        await r.arrayBuffer();
      }
      assert.equal(getActiveFishNativeConcurrencyForTests(), 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("429 & Retry-After: retries transient 429 on Vercel Fish, never retries 400, and surfaces HTTP 429 + Retry-After when all routes rate-limited", async (t) => {
    // Exercise the historical approved free window only; real delays and aborts are not mocked.
    t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-31T12:00:00Z") });
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const okAudio = new Uint8Array([0xff, 0xfb, 0x90, 0xc4, 0x99]);

    // Case 1: Native 429 -> Vercel 429 (Retry-After: 0) -> Vercel 200 recovers cleanly
    let vercelAttempts = 0;
    globalThis.fetch = async (url) => {
      const target = String(url);
      if (target.endsWith("/custom-fish-audio/v1/tts")) {
        return new Response("rate limited", { status: 429, headers: { "Retry-After": "1" } });
      }
      vercelAttempts += 1;
      if (vercelAttempts === 1) {
        return new Response("too many requests", { status: 429, headers: { "Retry-After": "0" } });
      }
      return Response.json({ audio: Buffer.from(okAudio).toString("base64") });
    };

    try {
      const recovered = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Transient 429 recovery test.", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket }
      );
      assert.equal(recovered.status, 200);
      assert.equal(recovered.headers.get("X-ReaderPod-TTS-Provider"), "vercel_fish_s3_pro");
      assert.equal(vercelAttempts, 2);
      assert.deepEqual(new Uint8Array(await recovered.arrayBuffer()), okAudio);

      // Case 2: Both native & Vercel return persistent 429 -> Worker surfaces 429 + Retry-After
      globalThis.fetch = async () =>
        new Response("rate limited", { status: 429, headers: { "Retry-After": "0" } });
      const limited = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Persistent 429 test.", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket }
      );
      assert.equal(limited.status, 429);
      assert.ok(Number(limited.headers.get("Retry-After")) >= 1);
      const limitedBody = await limited.json();
      assert.equal(limitedBody.code, "TTS_RATE_LIMITED");
      assert.equal(limitedBody.provider, "fish_audio");

      // Case 3: Non-retryable 400 on Vercel must NOT be retried (1 attempt only)
      vercelAttempts = 0;
      globalThis.fetch = async (url) => {
        if (String(url).endsWith("/custom-fish-audio/v1/tts")) {
          return new Response("bad voice", { status: 400 });
        }
        vercelAttempts += 1;
        return new Response("bad request", { status: 400 });
      };
      const badResp = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Bad 400 test.", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket }
      );
      assert.equal(badResp.status, 503);
      assert.equal(vercelAttempts, 1, "Non-retryable 400 must never be retried");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fail-closed billing governance: COST_KILL_SWITCH, post-promo expiry, unapproved MiMo, and invalid input block with 0 outbound fetches", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    let fetchCalls = 0;
    let upstreamCalls = 0;

    globalThis.fetch = async () => {
      fetchCalls += 1;
      return new Response("must never be called", { status: 500 });
    };
    const spyUpstream = async () => {
      upstreamCalls += 1;
      return new Response("must never wake Django", { status: 500 });
    };

    try {
      // 1. COST_KILL_SWITCH blocks fish_audio with 503 KILL_SWITCH_ACTIVE and 0 fetches
      const killFish = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Kill switch fish test", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
        { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true", CONTENT_BUCKET: bucket },
        undefined,
        spyUpstream
      );
      assert.equal(killFish.status, 503);
      assert.equal((await killFish.json()).code, "KILL_SWITCH_ACTIVE");

      // 2. COST_KILL_SWITCH blocks xiaomi_mimo even if EDGE_MIMO_TTS_APPROVED=true
      const killMimo = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Kill switch mimo test", provider: "xiaomi_mimo", voice_id: "Chloe" }),
        {
          CF_AIG_TOKEN: "test-token",
          COST_KILL_SWITCH: "true",
          EDGE_MIMO_TTS_APPROVED: "true",
          CONTENT_BUCKET: bucket,
        },
        undefined,
        spyUpstream
      );
      assert.equal(killMimo.status, 503);
      assert.equal((await killMimo.json()).code, "KILL_SWITCH_ACTIVE");

      // 3. At and after expiry (2027-01-01T08:00:00Z), fail closed before provider fetch or cache write.
      for (const nowMs of [Date.parse("2027-01-01T08:00:00Z"), Date.parse("2027-01-02T00:00:00Z")]) {
        const postPromo = await handleCachedTtsSynthesize(
          makeTtsRequest({ text: "Post promo test", provider: "fish_audio", voice_id: "933563129e564b19a115bedd57b7406a" }),
          { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
          undefined,
          spyUpstream,
          { nowMs }
        );
        assert.equal(postPromo.status, 403);
        const postPromoBody = await postPromo.json();
        assert.equal(postPromoBody.code, "TTS_BILLING_NOT_APPROVED");
        assert.equal(postPromoBody.reason, "promo_expired");
        assert.equal(bucket.store.size, 0);
        assert.equal(fetchCalls, 0);
        assert.equal(upstreamCalls, 0);
      }

      // 4. Unapproved xiaomi_mimo:mimo-v2.6-tts fails closed by default with 403 unapproved_sku
      const unapprovedMimo = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Unapproved mimo test", provider: "xiaomi_mimo", voice_id: "Chloe" }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        undefined,
        spyUpstream
      );
      assert.equal(unapprovedMimo.status, 403);
      const unapprovedBody = await unapprovedMimo.json();
      assert.equal(unapprovedBody.code, "TTS_BILLING_NOT_APPROVED");
      assert.equal(unapprovedBody.reason, "unapproved_sku");

      // 5. Approved MiMo without CF_AIG_TOKEN returns 503 without falling through to Django/edge_tts
      const noTokenMimo = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "No token mimo", provider: "xiaomi_mimo", voice_id: "Chloe" }),
        { EDGE_MIMO_TTS_APPROVED: "true", CONTENT_BUCKET: bucket },
        undefined,
        spyUpstream
      );
      assert.equal(noTokenMimo.status, 503);
      assert.equal((await noTokenMimo.json()).code, "TTS_UPSTREAM_UNAVAILABLE");

      // 6. Empty text & unknown provider fail fast with 400 without waking Django
      const emptyResp = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "   ", provider: "fish_audio" }),
        { CONTENT_BUCKET: bucket },
        undefined,
        spyUpstream
      );
      assert.equal(emptyResp.status, 400);
      assert.equal((await emptyResp.json()).code, "INVALID_TTS_REQUEST");

      const badProviderResp = await handleCachedTtsSynthesize(
        makeTtsRequest({ text: "Hello", provider: "unknown_vendor" }),
        { CONTENT_BUCKET: bucket },
        undefined,
        spyUpstream
      );
      assert.equal(badProviderResp.status, 400);
      assert.equal((await badProviderResp.json()).code, "INVALID_TTS_PROVIDER");

      assert.equal(fetchCalls, 0, "All policy/validation rejections must make 0 outbound fetches");
      assert.equal(upstreamCalls, 0, "All policy/validation rejections must make 0 Django container calls");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
