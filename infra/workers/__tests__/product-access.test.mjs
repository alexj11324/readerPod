import assert from "node:assert/strict";
import { test } from "node:test";
import {
  createReaderPodWorker,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";

test("product routes reach work only after sign-in; public and service entry rules remain independent", async () => {
  const savedFetch = globalThis.fetch;
  const fixtureHost = "https://readerpod.test";
  const worker = createReaderPodWorker();
  const token = "signed-in-product-fixture";
  const cached = [];
  const upstream = [];
  const forwarded = [];
  const env = {
    // A disabled legacy flag is not an anonymous product mode.
    EDGE_REQUIRE_AUTH: "false",
    PLOY_SITE_ORIGIN: "https://public-site.invalid",
    INTERNAL_WORKER_SECRET: "synthetic-only-worker",
    CONTENT_BUCKET: {
      async get() { cached.push("read"); return null; },
      async put() { cached.push("write"); },
    },
  };
  setClerkJwtVerifierForTests(async value => value === token
    ? { ok: true, sub: "synthetic-signed-reader" }
    : { ok: false, reason: value === "synthetic-expired-token" ? "token_expired" : "invalid" });
  setContainerFetchForTests(async request => {
    const path = new URL(request.url).pathname;
    forwarded.push(path);
    if (path === "/v1/health") return Response.json({ status: "ok" });
    assert.equal(request.headers.get("Authorization"), "Bearer " + token);
    if (path === "/v1/library/items") return Response.json({ items: [] });
    if (path === "/v1/reader-audio/audio/synthesize") {
      return new Response("synthetic audio", { headers: { "Content-Type": "audio/mpeg" } });
    }
    assert.fail("Unexpected fixture upstream");
  });
  globalThis.fetch = async input => {
    const u = new URL(typeof input === "string" ? input : input.url);
    upstream.push(u.pathname);
    assert.equal(u.origin, "https://public-site.invalid", "No external provider in this fixture");
    assert.ok(u.pathname === "/support" || u.pathname === "/privacy");
    return new Response("public product information", { headers: { "Content-Type": "text/plain" } });
  };
  const tasks = [];
  const ctx = { waitUntil(promise) { tasks.push(promise); } };
  async function dispatch(method, path, auth) {
    const h = auth ? { Authorization: "Bearer " + auth } : {};
    if (method === "POST") h["Content-Type"] = "application/json";
    const payload = method === "POST"
      ? { body: path === "/v1/tts" ? JSON.stringify({text:"synthetic"}) : "{}" }
      : {};
    return worker.fetch(new Request(fixtureHost + path, { method, headers: h, ...payload }), env, ctx);
  }

  try {
    for (const [verb, route] of [
      ["GET","/v1/library/items"], ["GET","/v1/discover/feed"], ["GET","/v1/discover/related"],
      ["POST","/v1/discovery/search"], ["POST","/v1/extract"], ["POST","/v1/translations/blocks"],
      ["POST","/v1/ai/coreader/ask"], ["POST","/v1/tts"], ["POST","/v1/stt/transcribe"],
      ["GET","/v1/reader-audio/audio/voices"], ["GET","/v1/publishers/brand"],
    ]) {
      const denied = await dispatch(verb, route);
      assert.equal(denied.status, 401, route);
      assert.equal(denied.headers.get("Cache-Control"), "private, no-store");
    }
    const expired = await dispatch("POST", "/v1/tts", "synthetic-expired-token");
    assert.equal(expired.status, 401);
    assert.equal((await expired.json()).code, "TOKEN_EXPIRED");
    assert.deepEqual(cached, []);
    assert.deepEqual(forwarded, []);
    assert.deepEqual(upstream, []);

    const publicSupport = await dispatch("GET", "/support");
    assert.equal(publicSupport.status, 200);
    assert.equal((await dispatch("GET", "/privacy")).status, 200);
    assert.equal((await dispatch("GET", "/health")).status, 200);
    assert.equal((await dispatch("GET", "/v1/health")).status, 200);
    const callback = await dispatch("GET", "/v1/integrations/gmail/callback");
    assert.notEqual(callback.status, 401);
    const emailService = await dispatch("POST", "/v1/email/send-template");
    assert.equal(emailService.status, 401);
    assert.match((await emailService.json()).message, /worker secret/i);

    assert.equal((await dispatch("GET","/v1/library",token)).status, 200);
    const synth = await dispatch("POST","/v1/tts",token);
    assert.equal(synth.status, 200);
    assert.equal(await synth.text(), "synthetic audio");
    await Promise.all(tasks);
    assert.deepEqual(forwarded, ["/v1/health", "/v1/library/items", "/v1/reader-audio/audio/synthesize"]);
    assert.deepEqual(upstream, ["/support", "/privacy"]);
  } finally {
    globalThis.fetch = savedFetch;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});
