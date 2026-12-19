import test from "node:test";
import assert from "node:assert/strict";

import {
  handleCachedTtsSynthesize,
  isValidAudioBytes,
  resetFishNativeConcurrencyForTests,
} from "../index.ts";

function makeValidMp3Payload(size = 2048) {
  const bytes = new Uint8Array(size);
  // Valid MPEG-1 Layer III frame header (0xFF 0xFB 0x90 0xC4)
  bytes[0] = 0xff;
  bytes[1] = 0xfb;
  bytes[2] = 0x90;
  bytes[3] = 0xc4;
  for (let i = 4; i < size; i += 1) {
    bytes[i] = (i * 31 + 17) & 0xff;
  }
  return bytes;
}

function makeMemoryR2(initial = {}) {
  const store = new Map(Object.entries(initial));
  const puts = [];
  return {
    store,
    puts,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const bytes = entry.bytes instanceof Uint8Array ? entry.bytes : new Uint8Array(entry.bytes);
      return {
        key,
        size: bytes.byteLength,
        uploaded: new Date("2026-12-19T00:00:00Z"),
        httpMetadata: entry.httpMetadata || { contentType: "audio/mpeg" },
        customMetadata: entry.customMetadata || {},
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(bytes.slice());
            controller.close();
          },
        }),
        async arrayBuffer() {
          return bytes.slice().buffer;
        },
        async text() {
          return new TextDecoder().decode(bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder().decode(bytes));
        },
      };
    },
    async head(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return { key, size: entry.bytes.byteLength, uploaded: new Date("2026-12-19T00:00:00Z") };
    },
    async put(key, value, options) {
      const bytes =
        value instanceof Uint8Array
          ? value.slice()
          : value instanceof ArrayBuffer
            ? new Uint8Array(value).slice()
            : new TextEncoder().encode(String(value));
      puts.push({ key, byteLength: bytes.byteLength, options });
      store.set(key, {
        bytes,
        httpMetadata: options?.httpMetadata || {},
        customMetadata: options?.customMetadata || {},
      });
      return { key };
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) {
        store.delete(k);
      }
    },
    async list() {
      return { objects: [], truncated: false };
    },
  };
}

test("isValidAudioBytes accepts valid MP3/ID3 headers and rejects all-zero or non-MP3 buffers", () => {
  assert.equal(isValidAudioBytes(makeValidMp3Payload(1024), "audio/mpeg"), true);
  const id3 = new Uint8Array(128);
  id3[0] = 0x49; // I
  id3[1] = 0x44; // D
  id3[2] = 0x33; // 3
  assert.equal(isValidAudioBytes(id3, "audio/mpeg"), true);

  assert.equal(isValidAudioBytes(new Uint8Array(46_734), "audio/mpeg"), false);
  assert.equal(isValidAudioBytes(new Uint8Array(0), "audio/mpeg"), false);
  assert.equal(
    isValidAudioBytes(new TextEncoder().encode('{"error":"not audio"}'.repeat(5)), "audio/mpeg"),
    false
  );
});

test("mid-stream response.body.cancel() NEVER poisons R2 with all-zero bytes", async () => {
  resetFishNativeConcurrencyForTests();
  const bucket = makeMemoryR2();
  const pendingWrites = [];
  const ctx = { waitUntil(p) { pendingWrites.push(p); }, passThroughOnException() {} };

  const chunk1 = makeValidMp3Payload(2048);
  let releaseSecondChunk;
  const secondChunkGate = new Promise((resolve) => {
    releaseSecondChunk = resolve;
  });

  const upstreamStream = new ReadableStream({
    async pull(controller) {
      if (!controller._sentFirst) {
        controller._sentFirst = true;
        controller.enqueue(chunk1);
        return;
      }
      await secondChunkGate;
      controller.close();
    },
    cancel() {
      releaseSecondChunk?.();
    },
  });

  const req = new Request("https://getreaderpod.app/v1/reader-audio/audio/synthesize", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      text: "你好，这是 ReaderPod 官方音色试听。",
      provider: "fish_audio",
      voice_id: "cf71d823861b4e0eadff1672d646da36",
      language: "zh-Hans",
    }),
  });

  const env = {
    CONTENT_BUCKET: bucket,
    WORKER_SHARED_SECRET: "test-secret",
  };
  const authReq = new Request(req, {
    headers: {
      "Content-Type": "application/json",
      "X-Worker-Secret": "test-secret",
      "X-ReaderPod-Verified-Tier": "pro",
    },
  });

  const resp = await handleCachedTtsSynthesize(
    authReq,
    env,
    ctx,
    async () =>
      new Response(upstreamStream, {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      }),
    "user_test_pro"
  );

  assert.equal(resp.status, 200);
  const reader = resp.body.getReader();
  // Read first chunk so totalBytes > 0
  const first = await reader.read();
  assert.equal(first.done, false);
  assert.equal(first.value.byteLength, 2048);

  // Kick off second pull so upstream reader.read() is in-flight, then cancel mid-stream
  // while req.signal.aborted is still false (exact Cloudflare Workers disconnect scenario!)
  const inFlightPull = reader.read();
  await new Promise((r) => setTimeout(r, 10));
  await reader.cancel("client_disconnected");
  await inFlightPull.catch(() => {});
  await Promise.allSettled(pendingWrites);

  assert.equal(bucket.puts.length, 0, "Cancelled streaming response must NEVER write to R2");
});

test("handleCachedTtsSynthesize auto-heals pre-existing all-zero poisoned R2 audio entries", async () => {
  resetFishNativeConcurrencyForTests();
  const sampleText = "你好，这是 ReaderPod 官方音色试听。";
  const bucket = makeMemoryR2();
  const validMp3 = makeValidMp3Payload(4096);
  let upstreamCalls = 0;

  const makeReq = () =>
    new Request("https://getreaderpod.app/v1/reader-audio/audio/synthesize", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Worker-Secret": "test-secret",
        "X-ReaderPod-Verified-Tier": "pro",
      },
      body: JSON.stringify({
        text: sampleText,
        provider: "fish_audio",
        voice_id: "cf71d823861b4e0eadff1672d646da36",
        language: "zh-Hans",
      }),
    });

  const env = {
    CONTENT_BUCKET: bucket,
    WORKER_SHARED_SECRET: "test-secret",
  };

  // First synthesize to discover exact canonical cache key, then poison it with 46,734 zero bytes
  const seedResp = await handleCachedTtsSynthesize(
    makeReq(),
    env,
    undefined,
    async () => {
      upstreamCalls += 1;
      return new Response(validMp3.slice(), { status: 200, headers: { "Content-Type": "audio/mpeg" } });
    },
    "user_test_pro"
  );
  assert.equal(seedResp.status, 200);
  await seedResp.arrayBuffer();
  assert.equal(bucket.puts.length, 1);
  const poisonedKey = bucket.puts[0].key;

  // Overwrite cache key with exact poisoned 46,734-byte all-zero buffer
  bucket.store.set(poisonedKey, {
    bytes: new Uint8Array(46_734),
    httpMetadata: { contentType: "audio/mpeg" },
    customMetadata: { ttsProvider: "fish_audio_stream" },
  });

  const healedResp = await handleCachedTtsSynthesize(
    makeReq(),
    env,
    undefined,
    async () => {
      upstreamCalls += 1;
      return new Response(validMp3.slice(), { status: 200, headers: { "Content-Type": "audio/mpeg" } });
    },
    "user_test_pro"
  );
  assert.equal(healedResp.status, 200);
  assert.equal(healedResp.headers.get("X-ReaderPod-Cache"), "MISS", "Poisoned all-zero cache entry must be bypassed");
  const healedBytes = new Uint8Array(await healedResp.arrayBuffer());
  assert.equal(isValidAudioBytes(healedBytes, "audio/mpeg"), true);
  assert.equal(upstreamCalls, 2);

  // Confirm R2 entry has been overwritten with valid MP3 bytes
  const storedAfter = bucket.store.get(poisonedKey);
  assert.equal(isValidAudioBytes(storedAfter.bytes, "audio/mpeg"), true);
});
