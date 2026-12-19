import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  FEED_DIRECTORY_CONTRACT_VERSION,
  getFeedDirectoryDocument,
  handleFeedDirectoryGet,
  handleFeedResolvePost,
} from "../feed-directory.ts";
import {
  RADAR_CACHE_R2_KEY,
  RSSHUB_CONTAINER_CACHE_SOURCE,
} from "../author-rsshub.ts";

function createMemoryR2(entries = []) {
  const store = new Map(entries);
  return {
    async get(key) {
      const value = store.get(key);
      if (value === undefined) return null;
      return {
        async json() {
          return typeof value === "string" ? JSON.parse(value) : value;
        },
      };
    },
    async put(key, value) {
      store.set(key, value);
    },
  };
}

describe("Multi-Language Feed Directory (GET /v1/feeds/directory) & Resolver (POST /v1/feeds/resolve)", () => {
  it("GET /v1/feeds/directory filters by multi-language BCP-47 codes, category, query, and advertises rsshub_enabled honestly", async () => {
    const doc = getFeedDirectoryDocument();
    assert.equal(doc.contract_version, FEED_DIRECTORY_CONTRACT_VERSION);
    assert.ok(doc.items.length >= 125 && doc.items.length <= 145, `Expected 125-145 items, got ${doc.items.length}`);
    assert.ok(doc.route_builders.length >= 6 && doc.route_builders.length <= 8);

    // Without RSSHUB binding -> rsshub_enabled: false
    const respNoRssHub = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=zh-Hans,en&category=trending&limit=30"),
      {}
    );
    assert.equal(respNoRssHub.status, 200);
    const bodyNoRssHub = await respNoRssHub.json();
    assert.equal(bodyNoRssHub.contract_version, 1);
    assert.equal(bodyNoRssHub.capabilities.rsshub_enabled, false);
    assert.ok(bodyNoRssHub.available_languages.length >= 11);
    assert.ok(bodyNoRssHub.available_categories.includes("trending"));
    assert.ok(bodyNoRssHub.items.length > 0 && bodyNoRssHub.items.length <= 30);
    for (const item of bodyNoRssHub.items) {
      assert.ok(item.language === "zh-Hans" || item.language === "en");
      assert.ok(item.categories.includes("trending"));
      assert.equal(item.subscriber_count, null, `subscriber_count must always be null (${item.id})`);
    }
    const sspai = bodyNoRssHub.items.find((i) => i.id === "sspai-index");
    assert.ok(sspai, "Expected sspai-index in zh-Hans trending results");
    assert.equal(sspai.feed_url, "rsshub://sspai/index");
    assert.equal(sspai.fallback_feed_url, "https://sspai.com/feed");

    // With RSSHUB_CONTAINER binding -> rsshub_enabled: true + search query filtering
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };
    const respWithRssHub = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=all&q=sspai"),
      { RSSHUB_CONTAINER: fakeContainer }
    );
    assert.equal(respWithRssHub.status, 200);
    const bodyWithRssHub = await respWithRssHub.json();
    assert.equal(bodyWithRssHub.capabilities.rsshub_enabled, true);
    assert.ok(bodyWithRssHub.items.some((i) => i.id === "sspai-index"));
    assert.ok(bodyWithRssHub.items.some((i) => i.id === "sspai-matrix"));
  });

  it("POST /v1/feeds/resolve classifies rsshub://, URLs (native HTML + Radar + protocol), and keywords accurately", async () => {
    // 1. rsshub:// direct
    const rsshubResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://sspai/index" }),
      }),
      {}
    );
    assert.equal(rsshubResp.status, 200);
    const rsshubData = await rsshubResp.json();
    assert.equal(rsshubData.contract_version, 1);
    assert.equal(rsshubData.query_kind, "rsshub");
    assert.equal(rsshubData.candidates[0]?.feed_url, "rsshub://sspai/index");
    assert.equal(rsshubData.candidates[0]?.fallback_feed_url, "https://sspai.com/feed");

    // Disallowed rsshub:// admin path -> 422
    const badRssHub = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "rsshub://api/namespace" }),
      }),
      {}
    );
    assert.equal(badRssHub.status, 422);

    // 2. URL with HTML <link rel="alternate"> + R2-cached Radar rule
    const bucket = createMemoryR2([
      [
        RADAR_CACHE_R2_KEY,
        {
          base_url: RSSHUB_CONTAINER_CACHE_SOURCE,
          cached_at: Date.now(),
          rules: {
            "blog.example.org": {
              _name: "Example Blog",
              ".": [{ title: "All Posts", source: ["/"], target: "/example-blog/all" }],
            },
          },
        },
      ],
    ]);
    const fakeContainer = { idFromName: () => ({}), get: () => ({ fetch: async () => new Response() }) };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response(
        `<!doctype html><html><head><title>Example Blog</title><link rel="alternate" type="application/rss+xml" href="/feed.xml" /></head><body>Hello</body></html>`,
        { status: 200, headers: { "Content-Type": "text/html" } }
      );
    try {
      const urlResp = await handleFeedResolvePost(
        new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ input: "blog.example.org" }),
        }),
        { CONTENT_BUCKET: bucket, RSSHUB_CONTAINER: fakeContainer }
      );
      assert.equal(urlResp.status, 200);
      const urlData = await urlResp.json();
      assert.equal(urlData.query_kind, "url");
      assert.ok(urlData.candidates.some((c) => c.feed_url === "https://blog.example.org/feed.xml" && c.discovered_via === "html_alternate"));
      assert.ok(urlData.candidates.some((c) => c.feed_url === "rsshub://example-blog/all" && c.discovered_via === "rsshub_radar"));
    } finally {
      globalThis.fetch = originalFetch;
    }

    // SSRF URL blocked
    const ssrfResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "http://127.0.0.1:8080/feed" }),
      }),
      {}
    );
    assert.equal(ssrfResp.status, 422);

    // 3. Keyword query surfaces SSOT items & matching route builders
    const kwResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: "youtube", langs: ["en"] }),
      }),
      {}
    );
    assert.equal(kwResp.status, 200);
    const kwData = await kwResp.json();
    assert.equal(kwData.query_kind, "keyword");
    assert.ok(kwData.candidates.some((c) => c.feed_url.startsWith("rsshub://youtube/")));
    assert.ok(kwData.route_builders.some((b) => b.id === "youtube-handle"));
  });
});
