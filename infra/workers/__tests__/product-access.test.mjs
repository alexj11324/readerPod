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
  const frozen = "signed-frozen-product-fixture";
  const unverified = "signed-missing-owner-proof-fixture";
  const ownerPath = "/v1/internal/accounts/product-session";
  const ownerChecks = [];
  const cached = [];
  const assetKey = "a".repeat(64) + ".png";
  const upstream = [];
  const forwarded = [];
  const env = {
    // A disabled legacy flag is not an anonymous product mode.
    EDGE_REQUIRE_AUTH: "false",
    PLOY_SITE_ORIGIN: "https://public-site.invalid",
    INTERNAL_WORKER_SECRET: "synthetic-only-worker",
    CONTENT_BUCKET: {
      async get(key) {
        cached.push(key);
        if (key.endsWith(assetKey)) return {
          body: new TextEncoder().encode("synthetic artwork"),
          httpMetadata: { contentType: "image/png" },
        };
        return null;
      },
      async put() { cached.push("write"); },
    },
  };
  setClerkJwtVerifierForTests(async value => [token, frozen, unverified].includes(value)
    ? { ok: true, sub: value }
    : { ok: false, reason: value === "synthetic-expired-token" ? "token_expired" : "invalid" });
  setContainerFetchForTests(async request => {
    const path = new URL(request.url).pathname;
    if (path === ownerPath) {
      const session = request.headers.get("Authorization");
      ownerChecks.push(session);
      if (session === "Bearer " + frozen) return new Response(null, { status: 401 });
      if (session === "Bearer " + unverified) return new Response("unknown");
      assert.equal(session, "Bearer " + token);
      return new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });
    }
    forwarded.push(path);
    if (path === "/v1/health") return Response.json({ status: "ok" });
    if (path === "/v1/users/session/initialize") {
      assert.equal(request.method, "POST");
      const authorization = request.headers.get("Authorization");
      assert.deepEqual(await request.json(),{});
      if (authorization==="Bearer "+frozen) return new Response(null,{status:401});
      assert.equal(authorization, "Bearer " + token);
      return Response.json({policy:"readerpod-account-v1",ready:true},
        { headers: { "Cache-Control": "private, no-store" } });
    }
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
  async function dispatch(method, path, auth, headers = {}) {
    const h = { ...headers, ...(auth ? { Authorization: "Bearer " + auth } : {}) };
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
      ["GET","/v1/authors/avatar/" + assetKey], ["GET","/v1/publishers/asset/" + assetKey],
      ["GET","/v1/email/preview"],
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
    assert.deepEqual(ownerChecks, []);
    assert.deepEqual(upstream, []);

    assert.equal((await dispatch("GET", ownerPath, token)).status, 404);
    assert.equal((await dispatch("GET", "/v1/discover/feed", frozen)).status, 401);
    assert.equal((await dispatch("POST", "/v1/tts", frozen)).status, 401);
    assert.equal((await dispatch("POST", "/v1/tts", unverified)).status, 503);
    assert.deepEqual(ownerChecks, ["Bearer " + frozen, "Bearer " + frozen, "Bearer " + unverified]);
    assert.deepEqual(cached, []);
    assert.deepEqual(forwarded, []);
    const initialized = await dispatch("POST", "/v1/users/session/initialize", token);
    assert.equal(initialized.status,200);
    assert.deepEqual(await initialized.json(),{policy:"readerpod-account-v1",ready:true});
    const deniedInitialization = await dispatch("POST","/v1/users/session/initialize",frozen);
    assert.equal(deniedInitialization.status,401);
    assert.equal(await deniedInitialization.text(),'{"code":"sign_in_required"}');
    assert.equal(deniedInitialization.headers.get("WWW-Authenticate"),"Bearer");
    assert.equal((await dispatch("POST","/v1/users/session/initialize?owner=ignored",token)).status,400);
    assert.equal(ownerChecks.length, 3);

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

    // Service ownership is not a guest or a substitute for a product session.
    const workerHeaders = { "X-Worker-Secret": "synthetic-only-worker", "X-ReaderPod-User-Id": "owner-fixture" };
    assert.equal((await dispatch("GET", "/v1/integrations/tokens")).status, 401);
    const tokenAdmin = await dispatch("GET", "/v1/integrations/tokens", undefined, workerHeaders);
    assert.equal(tokenAdmin.status, 200);
    assert.deepEqual(await tokenAdmin.json().then(value => value.tokens), []);
    assert.deepEqual(cached, ["integrations/tokens/owner-fixture.json"]);
    const operatorPreview = await dispatch("GET", "/v1/email/preview", undefined, workerHeaders);
    assert.equal(operatorPreview.status, 200);
    assert.equal(operatorPreview.headers.get("Cache-Control"), "private, no-store");
    assert.equal((await dispatch("GET", "/v1/discover/feed", undefined, workerHeaders)).status, 401);

    for (const route of ["/v1/authors/avatar/", "/v1/publishers/asset/"]) {
      const artwork = await dispatch("GET", route + assetKey, token);
      assert.equal(artwork.status, 200, route);
      assert.equal(await artwork.text(), "synthetic artwork");
      assert.match(artwork.headers.get("Cache-Control"), /^private, max-age=/);
      assert.match(artwork.headers.get("Cache-Control"), /immutable/);
      assert.equal(artwork.headers.get("Vary"), "Authorization");
      assert.equal((await dispatch("GET", route + assetKey)).status, 401);
    }

    assert.equal((await dispatch("GET","/v1/library",token)).status, 200);
    const synth = await dispatch("POST","/v1/tts",token);
    assert.equal(synth.status, 200);
    assert.equal(await synth.text(), "synthetic audio");
    await Promise.all(tasks);
    assert.deepEqual(forwarded, ["/v1/users/session/initialize", "/v1/users/session/initialize",
      "/v1/health", "/v1/library/items", "/v1/reader-audio/audio/synthesize"]);
    assert.deepEqual(ownerChecks.slice(3), Array(4).fill("Bearer " + token));
    assert.deepEqual(upstream, ["/support"]);
  } finally {
    globalThis.fetch = savedFetch;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});
