import assert from "node:assert/strict";
import { test } from "node:test";
import { DJANGO_CATALOG_SYNC_TIMEOUT_MS, postBatchToDjango } from "../discover-catalog-sync.ts";
import { catalogReceipt } from "./fixtures/catalog-receipt.mjs";

const env = { BACKEND_ORIGIN: "https://backend.example.test", WORKER_SHARED_SECRET: "test-only" };
const batch = n => ({
  run_date: "2026-12-15", sync_key: "batch-" + n, sources: [],
  items: Array.from({ length: n }, (_, i) => ({ canonical_url: "https://example.org/" + i })),
});

test("a receipt only confirms the same successful batch with all items accounted for", async t => {
  let response;
  t.mock.method(globalThis, "fetch", async () => response);
  const acceptedInError = [];
  for (const size of [0, 1, 2, 10, 50]) {
    const payload = batch(size);
    const valid = catalogReceipt(payload);
    for (let count = 0; count <= size; count++) {
      response = Response.json({ ...valid, items_upserted: size - count, blocked_items: count });
      assert.equal(await postBatchToDjango(env, payload), "replicated");
    }
    for (const [field, examples] of Object.entries({
      ok: [false, "true", 1],
      run_date: ["2026-12-14"],
      sync_key: ["another-batch"],
      items_upserted: [size + 1, size - 1, String(size), size + 0.1],
      blocked_items: [-1, 1, "0", 0.5],
      skipped_items: [-1, -0.5, 1, "0"],
    })) {
      for (const value of [null, undefined, ...examples]) {
        response = Response.json({ ...valid, [field]: value });
        const result = await postBatchToDjango(env, payload).catch(() => null);
        if (result) acceptedInError.push({ size, field, value });
      }
    }
    for (const count of [-1, 0.5, size + 1]) {
      response = Response.json({ ...valid, items_upserted: size - count, blocked_items: count });
      await assert.rejects(postBatchToDjango(env, payload));
    }
    for (const status of [201, 202, 206]) {
      response = Response.json(valid, { status });
      await assert.rejects(postBatchToDjango(env, payload));
    }
  }
  assert.deepEqual(acceptedInError, []);
});

test("canceling one delivery reaches its transport and never cancels the next delivery", async t => {
  const timers = new Map();
  const schedule = globalThis.setTimeout;
  const clear = globalThis.clearTimeout;
  t.mock.method(globalThis, "setTimeout", (callback, ms, ...args) => {
    if (ms !== DJANGO_CATALOG_SYNC_TIMEOUT_MS) return schedule(callback, ms, ...args);
    const handle = {};
    timers.set(handle, callback);
    return handle;
  });
  t.mock.method(globalThis, "clearTimeout", handle => {
    if (!timers.delete(handle)) clear(handle);
  });
  const signals = [];
  t.mock.method(globalThis, "fetch", async (_, init) => {
    const { signal } = init;
    signals.push(signal);
    if (signals.length % 2 === 0) return Response.json(catalogReceipt(JSON.parse(init.body)));
    return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
  });
  for (const size of [0, 1, 10]) {
    const first = postBatchToDjango(env, batch(size));
    assert.equal(timers.size, 1);
    assert.ok(signals.at(-1) instanceof AbortSignal);
    const failed = assert.rejects(first, { name: "AbortError" });
    timers.values().next().value();
    await failed;
    assert.ok(signals.at(-1).aborted);
    assert.equal(timers.size, 0);
    assert.equal(await postBatchToDjango(env, batch(size)), "replicated");
    assert.equal(signals.at(-1).aborted, false);
    assert.equal(timers.size, 0);
  }
});
