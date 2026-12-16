import { verifiedLinkedProductFixture } from "./fixtures/verified-product.mjs";
import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests } from "../index.ts";

const inputs = [
  { locator_id: "unit1_alpha", text: "A short guide to trees." },
  { locator_id: "unit1_beta", text: "A short guide to rivers." },
];
const labels = ["树木简明指南。", "河流简明指南。"];
const good = inputs.map(({ locator_id }, i) => ({ locator_id, translated_text: labels[i] }));
const endpoint = "https://unit.invalid/v1/translations/blocks";
const rev = id => "revision1_" + id;

function reply(stream, elements, reason) {
  const content = JSON.stringify({ elements });
  if (!stream) return Response.json({
    id: "synthetic", object: "chat.completion", created: 0, model: "fixture",
    choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: reason }],
  });
  const frame = (delta, finish_reason) => `data: ${JSON.stringify({
    id: "synthetic", object: "chat.completion.chunk", created: 0, model: "fixture",
    choices: [{ index: 0, delta, finish_reason }],
  })}\n\n`;
  return new Response(frame({ content }, null) + frame({}, reason) + "data: [DONE]\n\n",
    { headers: { "Content-Type": "text/event-stream" } });
}

function harness(t, initial, model) {
  const saved = new Map();
  let state = initial;
  let calls = 0;
  const attemptHeaders = [];
  const env = {
    CF_AIG_TOKEN: "synthetic-no-egress",
    ...(model ? { AI_GATEWAY_MODEL: model } : {}),
    CONTENT_BUCKET: {
      get: async key => saved.has(key) ? { json: async () => JSON.parse(saved.get(key)) } : null,
      put: async (key, value) => saved.set(key, value),
      delete: async key => saved.delete(key),
    },
  };
  const signed = verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests,{
    actor:"verified-synthetic-owner",token:"synthetic-reader-token",
  });
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    calls++;
    const headers = new Headers(init?.headers);
    attemptHeaders.push([headers.get("cf-aig-max-attempts"), headers.get("cf-aig-retry-delay"), headers.get("cf-aig-backoff")]);
    const stream = JSON.parse(String(init?.body)).stream === true;
    if (state === "unknown") throw new TypeError("Synthetic disconnect after potential provider admission");
    if (state === "non-stop") return reply(stream, good, "length");
    if (state === "missing") return reply(stream, good.slice(0, 1), "stop");
    if (state === "duplicate") return reply(stream, [good[0], good[0]], "stop");
    if (state === "unknown-id") return reply(stream, [good[0], { ...good[1], locator_id: "unit1_unrequested" }], "stop");
    return reply(stream, [...good].reverse(), "stop");
  });
  return {
    saved, attemptHeaders, count: () => calls, set: next => { state = next; },
    async send(stream, revision, stable = true) {
      const response = await signed(new Request(endpoint + (stable ? "/stable" : "") + (stream ? "/stream" : ""), {
        method: "POST", headers: { Authorization: "Bearer synthetic-reader-token" },
        body: JSON.stringify({ locator_contract: "stable_leaf_v1", locator_revision: revision, blocks: inputs }),
      }), env, {});
      if (!stream) {
        const terminal = await response.json();
        return { status: response.status, terminal, blocks: terminal.blocks ?? [] };
      }
      const frames = (await response.text()).split(/\r?\n\r?\n/).filter(s => s.startsWith("data: ")).map(s => JSON.parse(s.slice(6)));
      return { status: response.status, terminal: frames.at(-1), blocks: frames.filter(f => f.type === "block") };
    },
  };
}

for (const stream of [false, true]) {
  test(`stable ${stream ? "SSE" : "JSON"} has one dispatch and no new cache or final leaf for an ambiguous or incomplete batch`, async (t) => {
    const run = harness(t, "unknown");
    for (const [i, mode] of ["unknown", "non-stop", "missing", "duplicate", "unknown-id"].entries()) {
      run.set(mode);
      const revision = rev(mode);
      const result = await run.send(stream, revision);
      assert.equal(run.count(), i + 1, mode);
      assert.equal(run.saved.size, 0, mode);
      assert.equal(result.status, stream ? 200 : 502, mode);
      assert.deepEqual(result.blocks, [], mode);
      assert.equal(result.terminal.locator_revision, revision, mode);
      assert.equal(result.terminal.validated_count, 0, mode);
      assert.deepEqual(result.terminal.unresolved_locator_ids, inputs.map(x => x.locator_id), mode);
      if (!stream) assert.equal(result.terminal.retried_count, 0, mode);
    }
    // Separate later explicit authorized command, not a server-generated retry.
    run.set("complete");
    const explicitRevision = rev("explicit_new_command");
    const success = await run.send(stream, explicitRevision);
    assert.equal(run.count(), 6);
    assert.equal(success.status, 200);
    assert.equal(success.terminal.locator_revision, explicitRevision);
    assert.equal(success.terminal.validated_count, 2);
    assert.deepEqual(success.terminal.unresolved_locator_ids, []);
    assert.equal(run.saved.size, 2);
    const cached = await run.send(!stream, explicitRevision);
    assert.deepEqual(new Map(cached.blocks.map(x => [x.locator_id,x.translated_text])), new Map(good.map(x => [x.locator_id,x.translated_text])));
    assert.equal(run.count(), 6);
    assert.deepEqual(run.attemptHeaders, Array.from({ length: 6 }, () => ["1", null, null]));
  });
}

test("legacy routes still have their existing bounded fallback; no stable receipt is advertised", async (t) => {
  const run = harness(t, "missing");
  const result = await run.send(false, rev("irrelevant"), false);
  assert.equal(result.status, 200);
  assert.equal(run.count(), 2);
  assert.equal(result.terminal.retried_count, 1);
  assert.equal(result.terminal.locator_revision, undefined);
  assert.deepEqual(run.attemptHeaders, [["3", "400", "exponential"], ["3", "400", "exponential"]]);
});

test("stable never dispatches to a dynamic Gateway route with independent retry or fallback rules", async (t) => {
  const run = harness(t, "complete", "dynamic/test-only-route");
  for (const stream of [false, true]) {
    const sent = await run.send(stream, rev("stable_static_only"));
    assert.equal(sent.status, stream ? 200 : 502);
    assert.equal(sent.terminal.validated_count, 0);
    assert.deepEqual(sent.terminal.unresolved_locator_ids, inputs.map(x => x.locator_id));
    assert.deepEqual(sent.blocks, []);
    assert.equal(run.count(), 0);
    assert.equal(run.saved.size, 0);
  }
});
