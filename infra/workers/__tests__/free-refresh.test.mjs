import assert from "node:assert/strict";
import { test } from "node:test";
import { runFreeRefresh } from "../free-refresh.ts";

test("free refresh requires directory, isolates bindings, resumes selective outbox and preserves daily catalog", async t => {
  const store = new Map(), sent = [];
  let online = false, fail = true, calls = 0;
  const env = {
    AI: { run() { calls++; } }, TYPESAFE_API_KEY: "test",
    WORKER_SHARED_SECRET: "test", BACKEND_ORIGIN: "https://backend.example",
    IMPORT_QUEUE: { async send(msg) {
      if (fail) throw new Error("offline");
      sent.push(msg);
    } },
    CONTENT_BUCKET: {
      async put(k, v) { store.set(k, v); },
      async get(k) { return store.has(k) ? { json: async () => JSON.parse(store.get(k)) } : null; },
    },
  };
  const before = globalThis.fetch;
  t.after(() => { globalThis.fetch = before; });
  globalThis.fetch = async url => {
    if (String(url).startsWith(env.BACKEND_ORIGIN)) {
      return Response.json({ sources: online ? [{
        slug: "fixture", name: "Fixture", domain: "fixture.example",
        feed_url: "https://fixture.example/feed", topics: ["science"], is_active: true,
      }] : [] });
    }
    if (String(url) !== "https://fixture.example/feed") return new Response(null, { status: 304 });
    return new Response("<rss><channel><item><title>The deep history of early stars and the origin of the universe</title><link>https://fixture.example/p/stars</link></item></channel></rss>");
  };
  await assert.rejects(runFreeRefresh(env, "job"), /directory_unavailable/);
  online = true;
  await assert.rejects(runFreeRefresh(env, "job"), /outbox_failed/);
  fail = false;
  globalThis.fetch = async () => { calls++; throw new Error("unexpected replay"); };
  await runFreeRefresh(env, "job");
  await runFreeRefresh(env, "job");
  assert.equal(calls, 0);
  assert.deepEqual(sent.map(m => m.kind), ["discover_catalog_pg_sync"]);
  assert.deepEqual(sent[0].canonical_urls, ["https://fixture.example/p/stars"]);
  assert.equal(JSON.parse(store.get("discover/free-refresh/job/complete.json")).tagged, 1);
  assert.equal(store.has("discover/catalog_v1.json"), false);
  assert.equal([...store.keys()].some(k => k.startsWith("discover/daily-run/")), false);
});
