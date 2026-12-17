import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { canonicalizeSttCacheUrl, handleCachedSttTranscribe } from "../stt-proxy.ts";
import { parseCanonicalFeed } from "../feed-parser.ts";

function createMemoryR2() {
  const store = new Map();
  let getCalls = 0;
  let putCalls = 0;
  return {
    store,
    get getCalls() {
      return getCalls;
    },
    get putCalls() {
      return putCalls;
    },
    async get(key) {
      getCalls += 1;
      const val = store.get(key);
      if (val === undefined) return null;
      return {
        async json() {
          return JSON.parse(val);
        },
        async text() {
          return val;
        },
      };
    },
    async put(key, value) {
      putCalls += 1;
      store.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

describe("Issue #7 Edge STT Proxy, Auth/Account Isolation, Feed Transcript Selection & Read-Only Guards", () => {
  it("enforces Edge auth BEFORE R2 STT cache lookup so unauthenticated callers cannot read cached transcripts", async (t) => {
    setClerkJwtVerifierForTests(async (token) => ({
      ok: token === "valid-alice-jwt",
      sub: "user_alice",
    }));
    t.after(() => setClerkJwtVerifierForTests(null));

    let ownerChecks = 0;
    let containerCalls = 0;
    setContainerFetchForTests(async req => {
      const admission = existingOwnerReceipt(req, "Bearer valid-alice-jwt");
      if (admission) {
        ownerChecks += 1;
        return admission;
      }
      containerCalls += 1;
      return Response.json({
        provider: "vercel_ai_gateway",
        model: "fish-audio/transcribe-2-pro",
        text: "Alice authorized transcript.",
        language: "en",
        duration_seconds: 5.0,
        segments: [{ start_ms: 0, end_ms: 5000, speaker: "Speaker 1", text: "Alice authorized transcript." }],
      });
    });
    t.after(() => setContainerFetchForTests(null));

    const bucket = createMemoryR2();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    const env = {
      CONTENT_BUCKET: bucket,
      EDGE_REQUIRE_AUTH: "true",
      WORKER_SHARED_SECRET: "test-worker-secret",
    };

    const body = JSON.stringify({
      audio_url: "https://cdn.example.com/podcast/ep1.mp3",
      language: "en",
    });

    // 1. Authenticated request populates R2 cache
    const authedResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer valid-alice-jwt",
        },
        body,
      }),
      env,
      ctx
    );
    assert.equal(authedResp.status, 200);
    await Promise.all(bg);
    assert.equal(ownerChecks, 1);
    assert.equal(containerCalls, 1);
    assert.equal(bucket.putCalls, 1);

    // 2. Unauthenticated request MUST get 401 before touching R2 cache or Django container!
    const getCallsBefore = bucket.getCalls;
    const unauthResp = await worker.fetch(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body,
      }),
      env,
      ctx
    );
    assert.equal(unauthResp.status, 401);
    assert.equal(bucket.getCalls, getCallsBefore, "Unauthenticated request must not read R2 STT cache");
    assert.equal(ownerChecks, 1, "Unauthenticated request must not reach the account backend");
    assert.equal(containerCalls, 1);
  });

  it("bypasses global R2 cache for library_item_id requests so wrong-account isolation is always enforced by Django", async () => {
    const bucket = createMemoryR2();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    let containerCalls = 0;

    const fakeForwarder = async (req) => {
      containerCalls += 1;
      const auth = req.headers.get("Authorization") || "";
      if (auth === "Bearer bob-token") {
        return Response.json({ code: "not_found", message: "Library item not found." }, { status: 404 });
      }
      return Response.json({
        provider: "publisher_transcript",
        text: "Alice private podcast transcript.",
        language: "en",
        duration_seconds: 8.0,
        segments: [{ start_ms: 0, end_ms: 8000, speaker: "Host", text: "Alice private podcast transcript." }],
      });
    };

    const payload = JSON.stringify({
      library_item_id: "11111111-2222-4333-8444-555555555555",
      audio_url: "https://cdn.example.com/private-ep.mp3",
      language: "en",
    });

    const aliceResp = await handleCachedSttTranscribe(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: "Bearer alice-token" },
        body: payload,
      }),
      { CONTENT_BUCKET: bucket },
      ctx,
      fakeForwarder
    );
    assert.equal(aliceResp.status, 200);
    assert.equal(aliceResp.headers.get("X-ReaderPod-Cache"), "BYPASS");
    await Promise.all(bg);
    assert.equal(bucket.putCalls, 0, "User-scoped library_item_id transcript must not be written to global URL cache");

    const bobResp = await handleCachedSttTranscribe(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: "Bearer bob-token" },
        body: payload,
      }),
      { CONTENT_BUCKET: bucket },
      ctx,
      fakeForwarder
    );
    assert.equal(bobResp.status, 404);
    assert.equal(containerCalls, 2);
  });

  it("canonicalizes tracking query params so URL drift hits read-only R2 cache with 0 STT calls and never caches errors", async () => {
    assert.equal(
      canonicalizeSttCacheUrl("https://CDN.Example.com/pod/ep9.mp3/?utm_source=apple&fbclid=abc#t=10"),
      "https://cdn.example.com/pod/ep9.mp3"
    );

    const bucket = createMemoryR2();
    const bg = [];
    const ctx = { waitUntil: (p) => bg.push(p) };
    let containerCalls = 0;

    const flakyForwarder = async () => {
      containerCalls += 1;
      if (containerCalls === 1) {
        return Response.json({ code: "upstream_error", message: "Temporary outage" }, { status: 503 });
      }
      return Response.json({
        provider: "vercel_ai_gateway",
        model: "fish-audio/transcribe-2-pro",
        text: "Completed episode transcript.",
        language: "en",
        duration_seconds: 12.0,
        segments: [{ start_ms: 0, end_ms: 12000, speaker: "Speaker 1", text: "Completed episode transcript." }],
      });
    };

    // 1. First failure returns 503 and is NOT cached -> allows clean retry
    const first = await handleCachedSttTranscribe(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ audio_url: "https://cdn.example.com/pod/ep9.mp3?utm_source=rss", language: "en" }),
      }),
      { CONTENT_BUCKET: bucket },
      ctx,
      flakyForwarder
    );
    assert.equal(first.status, 503);
    await Promise.all(bg);
    assert.equal(bucket.putCalls, 0);

    // 2. Retry succeeds and caches under canonical URL
    const retry = await handleCachedSttTranscribe(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ audio_url: "https://cdn.example.com/pod/ep9.mp3?utm_medium=share", language: "en" }),
      }),
      { CONTENT_BUCKET: bucket },
      ctx,
      flakyForwarder
    );
    assert.equal(retry.status, 200);
    assert.equal(retry.headers.get("X-ReaderPod-Cache"), "MISS");
    await Promise.all(bg);
    assert.equal(containerCalls, 2);
    assert.equal(bucket.putCalls, 1);

    // 3. Subsequent read with different tracking param hits R2 cache read-only (0 container/STT calls)
    const cachedHit = await handleCachedSttTranscribe(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/transcribe", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ audio_url: "https://cdn.example.com/pod/ep9.mp3?fbclid=track123", language: "en" }),
      }),
      { CONTENT_BUCKET: bucket },
      ctx,
      flakyForwarder
    );
    assert.equal(cachedHit.status, 200);
    assert.equal(cachedHit.headers.get("X-ReaderPod-Cache"), "HIT");
    const hitBody = await cachedHit.json();
    assert.equal(hitBody.reused, true);
    assert.equal(containerCalls, 2);
  });

  it("feed-parser prefers structured JSON/VTT/SRT podcast:transcript over HTML and skips SSRF links", () => {
    const rss = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
        <channel>
          <title>Engineering Podcast</title>
          <link>https://pod.example.com</link>
          <item>
            <title>Episode 100</title>
            <link>https://pod.example.com/ep100</link>
            <enclosure url="https://cdn.example.com/ep100.mp3" type="audio/mpeg" length="123456"/>
            <podcast:transcript url="http://127.0.0.1/secret.json" type="application/json"/>
            <podcast:transcript url="https://cdn.example.com/ep100.html" type="text/html"/>
            <podcast:transcript url="https://cdn.example.com/ep100.vtt" type="text/vtt"/>
          </item>
        </channel>
      </rss>`;

    const doc = parseCanonicalFeed(rss, "https://pod.example.com/feed.xml");
    assert.ok(doc);
    assert.equal(doc.entries.length, 1);
    assert.equal(doc.entries[0].podcast?.transcript_url, "https://cdn.example.com/ep100.vtt");
    assert.equal(doc.entries[0].podcast?.transcript_type, "text/vtt");
  });
});
