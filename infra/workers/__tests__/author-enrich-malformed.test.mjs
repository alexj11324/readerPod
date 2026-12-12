// Regression: malformed/poison queue messages are acked+dropped, never retried forever.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { handleAuthorEnrichQueue } from "../authors.ts";

function createCasMemoryR2() {
  const store = new Map();
  let etagCounter = 1;
  return {
    store,
    async get() { return null; },
    async put(key, value) { const etag = `e${etagCounter++}`; store.set(key, { value, etag }); return { etag }; },
    async delete() {},
    async list() { return { objects: [], truncated: false, cursor: "" }; },
  };
}

function mkMsg(body, hooks = {}) {
  return {
    id: "m-x", timestamp: new Date(), attempts: 1, body,
    ack() { hooks.onAck?.(); }, retry(o) { hooks.onRetry?.(o); },
  };
}

describe("malformed author_enrich queue messages", () => {
  it("poison messages are acked and dropped, never retried", async () => {
    const bucket = createCasMemoryR2();
    const origFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("Not Found", { status: 404 });
    try {
      const events = { acked: 0, retried: 0 };
      const hooks = { onAck: () => { events.acked += 1; }, onRetry: () => { events.retried += 1; } };
      const result = await handleAuthorEnrichQueue(
        [
          mkMsg(null, hooks),
          mkMsg({}, hooks),
          mkMsg({ kind: "wrong_kind", domain: "x.example" }, hooks),
          mkMsg({ kind: "author_enrich" }, hooks), // missing domain
        ],
        { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" },
        { waitUntil() {} }
      );
      assert.equal(result.dropped, 4, "all four poison messages dropped");
      assert.equal(events.acked, 4, "all four acked — no poison redelivery loop");
      assert.equal(events.retried, 0, "none retried — poison is never resumable work");
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
