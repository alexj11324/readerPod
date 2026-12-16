import { verifiedLinkedProductFixture } from "./fixtures/verified-product.mjs";
import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests } from "../index.ts";

const path = "/v1/translations/blocks";
const revision = "rev-fixture";
const original = { label: "Original", text: "[Example](https://unresolved.invalid/never-send)" };
const signedCap = verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests,{
  actor:"fixture-owner",token:"verified-fixture-token",
});
const req = (suffix, init) => new Request(`https://unit.invalid${path}${suffix}`, init);

// Protocol acceptance harness, not app UI. It cannot dispatch a legacy or automatic retry.
async function structuralTranslation(fetch) {
  try {
    const caps = await fetch(req("/capabilities"));
    if (!caps.ok) return original;
    const body = await caps.json();
    if (body.locator_contract !== "stable_leaf_v1" || body.revision_echo !== true || body.max_blocks !== 12 || !body.transport?.includes("json")) return original;
    const result = await fetch(req("/stable", {
      method: "POST",
      body: JSON.stringify({ locator_contract: "stable_leaf_v1", locator_revision: revision,
        blocks: [{ locator_id: "leaf_fixture", text: "Example" }] }),
    }));
    if (!result.ok) return original;
    const receipt = await result.json();
    if (receipt.locator_revision !== revision ||
        !Array.isArray(receipt.unresolved_locator_ids) || receipt.unresolved_locator_ids.length !== 0 ||
        receipt.validated_count !== 1 || receipt.blocks?.length !== 1 ||
        receipt.blocks[0].locator_id !== "leaf_fixture") return original;
    return { label: "Translation", text: receipt.blocks[0].translated_text };
  } catch {
    return original;
  }
}

test("protocol probe is explicit, no-store and never contacts a provider", async () => {
  const push = globalThis.fetch;
  globalThis.fetch = async () => assert.fail("capabilities must not use upstream");
  try {
    const store = new Proxy({}, { get() { assert.fail("capabilities must not use storage"); } });
    const cfg={ CF_AIG_TOKEN: "fixture", CONTENT_BUCKET: store };
    assert.equal((await worker.fetch(req("/capabilities"),cfg,{})).status,401);
    const resp = await signedCap(req("/capabilities"), cfg);
    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
    assert.equal(resp.headers.get("Vary"), "Authorization");
    assert.deepEqual(await resp.json(), { locator_contract: "stable_leaf_v1", revision_echo: true, max_blocks: 12, transport: ["json", "sse"] });
  } finally { globalThis.fetch = push; }
});

test("legacy/absent or ambiguous capability never receives a structural POST", async () => {
  const legacyModule = process.env.TRANSLATION_LEGACY_WORKER;
  let legacy;
  if (legacyModule) legacy = (await import(legacyModule)).default;
  const oldFetch = globalThis.fetch;
  globalThis.fetch = async () => assert.fail("predecessor capability lookup must not use upstream");
  try {
    for (const scenario of ["legacy", "malformed", "unsupported", "offline"]) {
      let count = 0;
      const result = await structuralTranslation(async request => {
        count++;
        assert.equal(request.method, "GET");
        if (scenario === "legacy") {
          const response = legacy ? await legacy.fetch(request, {}, {}) : new Response("", { status: 404 });
          assert.ok(!response.ok);
          return response;
        }
        if (scenario === "offline") throw new Error("offline");
        if (scenario === "malformed") return new Response("not JSON", { status: 200 });
        return Response.json({ locator_contract: "stable_leaf_v2", max_blocks: 12 });
      });
      assert.equal(count, 1);
      assert.deepEqual(result, original);
    }
  } finally { globalThis.fetch = oldFetch; }
});

test("mixed or bad receipt keeps original; no structural URL and no second POST", async () => {
  for (const echo of [undefined, "old-revision", revision]) {
    let posts = 0;
    const result = await structuralTranslation(async request => {
      if (request.method === "GET") return signedCap(request);
      posts++;
      assert.equal(new URL(request.url).pathname, `${path}/stable`);
      const wire = await request.text();
      assert.equal(wire.includes("unresolved.invalid"), false);
      assert.equal(JSON.parse(wire).blocks[0].text, "Example");
      return Response.json({
        locator_revision: echo, unresolved_locator_ids: [], validated_count: 1,
        blocks: [{ locator_id: "leaf_fixture", translated_text: "示例" }],
      });
    });
    assert.equal(posts, 1);
    assert.deepEqual(result, echo === revision ? { label: "Translation", text: "示例" } : original);
  }
});

test("positive capability cannot cause old Worker to bill on new POST aliases", async () => {
  const legacyModule = process.env.TRANSLATION_LEGACY_WORKER;
  const legacy = legacyModule ? (await import(legacyModule)).default : null;
  const oldFetch = globalThis.fetch;
  globalThis.fetch = async () => assert.fail("old or malformed new stable aliases must not dispatch");
  try {
    let posts = 0;
    if (legacy) {
      const result = await structuralTranslation(async request => {
        if (request.method === "GET") return signedCap(request);
        posts++;
        const response = await legacy.fetch(request, { CF_AIG_TOKEN: "fixture" }, {});
        assert.ok(!response.ok);
        return response;
      });
      assert.equal(posts, 1);
      assert.deepEqual(result, original);
      const staleStream = await legacy.fetch(req("/stable/stream", {method:"POST",body:"{}"}), {CF_AIG_TOKEN:"fixture"}, {});
      assert.ok(!staleStream.ok);
    }
    for (const strict of [undefined, "true"]) for (const alias of ["/stable", "/stable/stream"]) {
      const malformed = JSON.stringify({blocks:[{locator_id:"leaf_fixture",text:"Label"}]});
      const fixtureAuth = {Authorization:"Bearer verified-fixture-token"};
      const store = new Proxy({}, { get() { assert.fail("denied stable must not touch storage"); } });
      const env = {CF_AIG_TOKEN:"fixture",...(strict ? {EDGE_REQUIRE_AUTH:strict} : {}),
        WORKER_SHARED_SECRET:"synthetic-worker-secret",CONTENT_BUCKET:store};
      const send = (headers = {}) => worker.fetch(req(alias,{method:"POST",body:malformed,headers}),env,{});
      assert.equal((await send()).status,401);
      assert.equal((await send({"X-Worker-Secret":"synthetic-worker-secret"})).status,401);
      for (const reason of ["invalid","token_expired"]) {
        setClerkJwtVerifierForTests(async () => ({ok:false,reason}));
        const rejected = await send(fixtureAuth);
        assert.equal(rejected.status,401);
        const error = await rejected.json();
        assert.equal(error.code, "sign_in_required");
      }
      const response = await signedCap(req(alias,{method:"POST",body:malformed,headers:fixtureAuth}),env,{});
      assert.equal(response.status,400);
      assert.equal((await response.json()).code,"BAD_REQUEST");
    }
    const legacyGuest = await worker.fetch(req("",{method:"POST",body:JSON.stringify({
      locator_contract:"stable_leaf_v1",locator_revision:"ignored",blocks:[],
    })}),{}, {});
    assert.equal(legacyGuest.status,401);
    assert.equal((await legacyGuest.json()).code,"sign_in_required");
  } finally {
    setClerkJwtVerifierForTests(null);
    globalThis.fetch = oldFetch;
  }
});
