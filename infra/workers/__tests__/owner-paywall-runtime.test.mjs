import assert from "node:assert/strict";
import test from "node:test";

import worker, { handleLibraryImportWithEdgeSSOT, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { OWNER_PAYWALL_INTERNAL_PATH, readOwnerPaywallSnapshot } from "../discover-owner-paywall.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

test("one current approval changes Reader behavior without redeploy; unknown and real denial never badge", async t => {
  const host = "edition.held.example";
  const url = "https://" + host + "/article/synthetic-fixture";
  const token = "clerk-fixture";
  const secret = "local-worker-fixture";
  const env = { WORKER_SHARED_SECRET: secret };
  const headers = { Authorization: "Bearer " + token, "Content-Type": "application/json" };
  let data = { revision: 1, domains: ["held.example", "another.example"] };
  let ownerReads = 0;
  let nativeCalls = 0;
  let denied = false;
  t.mock.method(globalThis, "fetch", async (input) => {
    assert.equal(String(input), url);
    nativeCalls++;
    if (denied) return new Response("Unavailable", { status: 403 });
    const text = "# Synthetic long-form article\n\n" +
      "Each paragraph supplies readable synthetic public text without contacting any publisher.\n\n".repeat(7);
    return new Response(text, { headers: { "Content-Type": "text/markdown; charset=utf-8" } });
  });
  setClerkJwtVerifierForTests(async candidate => ({
    ok: candidate === token, sub: "existing-synthetic-reader",
  }));
  setContainerFetchForTests(async req => {
    const path = new URL(req.url).pathname;
    if (path === OWNER_PAYWALL_INTERNAL_PATH) {
      ownerReads++;
      assert.equal(req.headers.get("X-Worker-Secret"), secret);
      assert.equal(req.headers.get("Authorization"), null);
      assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"), null);
      return Response.json(data ?? { code: "unavailable" }, {
        status: data ? 200 : 503, headers: { "Cache-Control": "private, no-store" },
      });
    }
    const proof = existingOwnerReceipt(req, headers.Authorization);
    if (proof) return proof;
    if (path === "/v1/library/imports") {
      const body = await req.json();
      const revision = req.headers.get("X-ReaderPod-Owner-Paywall-Revision");
      return Response.json({ revision, reason: body.preextracted_content?.fallback_reason }, { status: 201 });
    }
    throw new Error("Unexpected internal route: " + path);
  });
  t.after(() => {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });
  const ctx = { waitUntil() {} };
  const request = (authorization = true) => worker.fetch(new Request("https://reader.fixture.example/v1/extract", {
    method: "POST", headers: authorization ? headers : { "Content-Type": "application/json" },
    body: JSON.stringify({ url, context: "reader" }),
  }), env, ctx);
  assert.equal((await worker.fetch(new Request("https://reader.fixture.example" + OWNER_PAYWALL_INTERNAL_PATH, { headers }), env, ctx)).status, 404);
  assert.equal((await request(false)).status, 401);
  for (const path of ["signals", "reading-events"]) {
    const result = await worker.fetch(new Request("https://reader.fixture.example/v1/discover/" + path, {
      method: "POST", headers, body: "{}",
    }), env, ctx);
    assert.ok(result.status >= 400, "invalid event remains rejected");
  }
  const sent = [];
  await worker.scheduled({ cron: "*/15 * * * *", scheduledTime: Date.parse("2026-12-16T05:15:00Z") },
    { ...env, RSS_QUEUE: { send: async msg => sent.push(msg.kind) } }, ctx);
  assert.deepEqual(sent, ["poll_due_feeds"]);
  await worker.queue({ queue: "unrelated", messages: [] }, env, ctx);
  assert.equal(ownerReads, 0, "telemetry, inbox and empty queues do not fetch paywall policy");

  const day = new Date().toISOString().slice(0, 10);
  const markers = [];
  await worker.scheduled({ cron: "*/15 * * * *", scheduledTime: Date.parse(day + "T05:15:00Z") }, {
    ...env, DISCOVER_AUTOMATIC_READING: "true", DISCOVER_PUBLIC_READING: "true", DISCOVER_DAILY_AUTHOR_RSS: "true",
    IMPORT_QUEUE: { send: async msg => sent.push(msg.kind) }, RSS_QUEUE: { send: async msg => sent.push(msg.kind) },
    CONTENT_BUCKET: { get: async key => {
      if (!key.endsWith("/complete.json") && !key.endsWith("/author-summary.json")) return null;
      markers.push(key.split("/").pop());
      return { customMetadata: {} };
    } },
  }, ctx);
  assert.deepEqual(markers, ["author-summary.json", "complete.json"]);
  assert.deepEqual(sent, ["poll_due_feeds", "poll_due_feeds"]);
  assert.equal(ownerReads, 0, "completed watchdog does not load policy");

  const save = async fields => {
    const response = await worker.fetch(new Request("https://reader.fixture.example/v1/library/imports", {
      method: "POST", headers, body: JSON.stringify({ url, ...fields }),
    }), env, ctx);
    assert.equal(response.status, 201);
    return response.json();
  };
  assert.deepEqual(await save({ saved_via: "authorized_web" }), { revision: null });
  const trusted = await handleLibraryImportWithEdgeSSOT(new Request("https://reader.fixture.example/v1/library/imports", {
    method: "POST", headers: { ...headers, "X-Worker-Secret": secret },
    body: JSON.stringify({ url, preextracted_content: {} }),
  }), env, ctx);
  assert.deepEqual(await trusted.json(), { revision: null });
  assert.equal(ownerReads, 0, "private and trusted pre-extracted imports only forward");
  assert.deepEqual(await save({ preextracted_content: {} }), { revision: "1", reason: "owner_paywall_policy" });
  assert.equal(ownerReads, 1, "public import applies owner policy after stripping untrusted data");
  ownerReads = 0;

  const hold = await (await request()).json();
  assert.equal(hold.fallback_reason, "owner_paywall_policy");
  assert.equal(hold.access_state, "paywall_direct");
  assert.deepEqual(hold.blocks, []);
  assert.equal(ownerReads, 1);
  assert.equal(nativeCalls, 0);

  data = { revision: 2, domains: [] };
  const open = await (await request()).json();
  assert.equal(open.access_state, "public_full");
  assert.ok(open.blocks.length);
  assert.equal(ownerReads, 2);
  assert.equal(nativeCalls, 1);

  data = null;
  const unknown = await (await request()).json();
  assert.equal(unknown.access_state, "public_full");
  assert.notEqual(unknown.fallback_reason, "owner_paywall_policy");
  assert.equal(ownerReads, 3);
  assert.equal(nativeCalls, 2);

  denied = true;
  const refusal = await (await request()).json();
  assert.equal(refusal.access_state, "fetch_failed");
  assert.equal(refusal.fallback_reason, "publisher_restricted");
  assert.equal(ownerReads, 4);
  assert.equal(nativeCalls, 3);
});

test("malformed data is unknown, unlike a versioned empty set", async () => {
  const response = body => Response.json(body, { headers: { "Cache-Control": "private, no-store" } });
  assert.equal(await readOwnerPaywallSnapshot(() => Promise.resolve(response({ revision: 0, domains: [] }))), null);
  assert.equal(await readOwnerPaywallSnapshot(() => Promise.resolve(response({ revision: 1, domains: ["owner.example", "owner.example"] }))), null);
  assert.deepEqual(await readOwnerPaywallSnapshot(() => Promise.resolve(response({ revision: 2, domains: [] }))), {
    revision: 2, domains: new Set(),
  });
});
