import assert from "node:assert/strict";
import { test } from "node:test";
import worker from "../index.ts";
import { runEditorialBackfill } from "../editorial-backfill.ts";

const start = { kind: "editorial_backfill", runId: "test-1", cursor: "", step: 0 };
const cursor = "12345678-0000-4000-8000-0123456789ab";
const prefix = "discover/editorial-backfill/test-1/";
const first = { next_cursor: cursor, scanned: 250, updated: 200, with_subtopics: 45, with_entities: 80 };
const last = { next_cursor: "", scanned: 10, updated: 7, with_subtopics: 5, with_entities: 2 };

function fixture(t) {
  const store = new Map(), sent = [], requests = [];
  let version = 0;
  const env = {
    WORKER_SHARED_SECRET: "fake-secret",
    get AI() { throw new Error("no paid bindings"); },
    get FIRECRAWL_API_KEY() { throw new Error("no paid bindings"); },
    IMPORT_QUEUE: { async send(body, options) { sent.push({ body, options }); } },
    CONTENT_BUCKET: {
      async get(key) {
        const entry = store.get(key);
        return entry ? { etag: entry.etag, json: async () => JSON.parse(entry.value) } : null;
      },
      async put(key, value, { onlyIf } = {}) {
        if (onlyIf?.etagDoesNotMatch === "*" && store.has(key)) return null;
        if (onlyIf?.etagMatches && onlyIf.etagMatches !== store.get(key)?.etag) return null;
        const etag = String(++version);
        store.set(key, { etag, value });
        return { etag };
      },
    },
    DJANGO_BACKEND: {
      async __fetch(request) {
        const body = await request.json();
        requests.push({ url: request.url, method: request.method, secret: request.headers.get("X-Worker-Secret"), body });
        return Response.json({ ...(body.cursor ? last : first), private: "sensitive" });
      },
    },
  };
  t.mock.method(globalThis, "fetch", async () => { throw new Error("unexpected external request"); });
  return { env, sent, requests, read: key => JSON.parse(store.get(prefix + key + ".json").value), store };
}

async function dispatch(env, body) {
  const results = [];
  await worker.queue({ messages: [{ body, ack() { results.push("ack"); }, retry(opts) { results.push(opts); } }] }, env, {});
  return results;
}

test("queue sends only the cursor to Django, advances once and saves cumulative aggregate counts", async t => {
  const { env, sent, requests, read, store } = fixture(t);
  assert.deepEqual(await dispatch(env, { ...start, text: "sensitive" }), ["ack"]);
  assert.deepEqual(await dispatch(env, start), ["ack"]);
  assert.deepEqual(sent, [{ body: { ...start, cursor, step: 1 }, options: { delaySeconds: 3 } }]);
  assert.equal(read(0).status, "queued");
  assert.deepEqual(await dispatch(env, sent[0].body), ["ack"]);
  assert.deepEqual(await dispatch(env, sent[0].body), ["ack"]);
  assert.equal(sent.length, 1);
  assert.deepEqual(requests, ["", cursor].map(value => ({
    url: "https://django.readerpod.internal/v1/discover/catalog/editorial-backfill",
    method: "POST", secret: "fake-secret", body: { cursor: value },
  })));
  assert.deepEqual(read("complete"), { step: 1, status: "complete", next_cursor: "",
    scanned: 260, updated: 207, with_subtopics: 50, with_entities: 82 });
  assert.deepEqual(read(1), read("complete"));
  assert.doesNotMatch(JSON.stringify([...store]), /sensitive|fake-secret/);
});

test("outbox failure retries without another POST and a simultaneous delivery cannot claim the page", async t => {
  const { env, sent, requests, read } = fixture(t);
  const send = env.IMPORT_QUEUE.send;
  env.IMPORT_QUEUE.send = async () => { throw new Error("offline"); };
  const results = await Promise.all([dispatch(env, start), dispatch(env, start)]);
  assert.deepEqual(results, [[{ delaySeconds: 60 }], [{ delaySeconds: 60 }]]);
  assert.equal(requests.length, 1);
  assert.equal(read("0-page").status, "pending");
  env.IMPORT_QUEUE.send = send;
  assert.deepEqual(await dispatch(env, start), ["ack"]);
  assert.equal(requests.length, 1);
  assert.equal(sent.length, 1);
});

test("strict chain, step and cursor bounds reject invalid work and non-advancing replies", async t => {
  const { env, sent, requests } = fixture(t);
  for (const invalid of [{ runId: "../bad" }, { step: -1 }, { cursor }, { step: 1 }, { step: 20000, cursor }]) {
    await runEditorialBackfill(env, { ...start, ...invalid });
  }
  await assert.rejects(runEditorialBackfill(env, { ...start, cursor, step: 1 }), /invalid_chain/);
  assert.equal(requests.length, 0);
  await runEditorialBackfill(env, start);
  env.DJANGO_BACKEND.__fetch = async () => Response.json(first);
  await assert.rejects(runEditorialBackfill(env, sent[0].body), /invalid_response/);
  assert.equal(sent.length, 1);
});

test("HTTP errors omit backend content, retries recover expired claims and preserve the endpoint", async t => {
  const { env, read } = fixture(t);
  const now = Date.now();
  const clock = t.mock.method(Date, "now", () => now);
  env.BACKEND_ORIGIN = "https://backend.example/";
  const fetch = t.mock.method(globalThis, "fetch", async () => new Response("sensitive", { status: 503 }));
  await assert.rejects(runEditorialBackfill(env, start), { message: "editorial_backfill_http_503" });
  clock.mock.mockImplementation(() => now + 60_000);
  fetch.mock.mockImplementation(async (url, options) => {
    assert.equal(url, "https://backend.example/v1/discover/catalog/editorial-backfill");
    assert.equal(options.redirect, "manual");
    assert.deepEqual(JSON.parse(options.body), { cursor: "" });
    return Response.json(last);
  });
  await runEditorialBackfill(env, start);
  assert.equal(read("complete").updated, 7);
});
