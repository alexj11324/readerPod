import { catalogReceipt } from "./fixtures/catalog-receipt.mjs";
import assert from "node:assert/strict";
import { test } from "node:test";
import { runAuthorJev } from "../author-jev.ts";

test("author decisions survive failed sync without repeating Jev, and budget stop leaves no successor", async t => {
  const store = new Map(), sent = [];
  let posts = 0, calls = 0;
  const env = {
    WORKER_SHARED_SECRET: "test", BACKEND_ORIGIN: "https://backend.example",
    IMPORT_QUEUE: { async send(m) { sent.push(m); } },
    CONTENT_BUCKET: {
      async put(k, v) { store.set(k, v); return {}; },
      async get(k) { return store.has(k) ? { json: async () => JSON.parse(store.get(k)) } : null; },
      async delete(k) { store.delete(k); },
    },
    AI: { async run() { calls++; throw new Error("unexpected paid request"); } },
  };
  const before = globalThis.fetch;
  t.after(() => { globalThis.fetch = before; });
  const start = Date.now() - 60000;
  const msg = { kind: "author_catalog_jev", since: new Date(start).toISOString(),
    until: new Date(start + 3600000).toISOString(), step: 0 };
  const row = { title: "Science", summary: "", source_name: "Nature", source_domain: "nature.com",
    source_slug: "fixture", canonical_url: "https://nature.com/article", topics: ["science"] };
  globalThis.fetch = async (url, init) => {
    if (url.includes("author-pending")) return Response.json({ items: [row] });
    assert.ok(url.endsWith("/catalog/upsert-batch"));
    assert.match(JSON.parse(init.body).sync_key, /^jev-refresh:author:/);
    return ++posts === 1 ? new Response(null, {status: 503}) : Response.json(catalogReceipt(JSON.parse(init.body)));
  };
  const prefix = "discover/author-jev/" + start + "/";
  store.set(prefix + "0-decisions.json", JSON.stringify({items:[{...row, jev_assessed:true}], pending:1}));
  await assert.rejects(runAuthorJev(env, msg), /503/);
  await runAuthorJev(env, msg);
  await runAuthorJev(env, msg);
  assert.equal(posts, 2);
  assert.equal(sent.length, 1);
  await runAuthorJev({...env, JEV_MONTHLY_BUDGET_USD:"0.000001"}, sent[0]);
  assert.equal(JSON.parse(store.get(prefix+"1.json")).stopped,true);
  assert.equal(sent.length, 1);
  assert.equal(calls, 0);
});
