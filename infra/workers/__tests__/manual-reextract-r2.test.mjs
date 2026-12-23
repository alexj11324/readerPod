import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, {
  handleLibraryItemReextract,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import { sha256Hex } from "../r2-cache.ts";
import { PUBLISHED_READING_KEY, readingDigest } from "../public-reading.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const ITEM_UUID = "11111111-2222-4333-8444-555555555555";
const ARTICLE_UUID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

function createMemoryBucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        uploaded: entry.uploaded,
        async text() {
          return entry.text;
        },
        async json() {
          return JSON.parse(entry.text);
        },
      };
    },
    async put(key, value) {
      const text = typeof value === "string" ? value : new TextDecoder().decode(value);
      store.set(key, { text, uploaded: new Date() });
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function makeLibraryItemResponse(overrides = {}) {
  const articleOverrides = overrides.article || {};
  return Response.json(
    {
      id: ITEM_UUID,
      article_id: ARTICLE_UUID,
      state: "queue",
      saved_via: overrides.saved_via ?? "manual",
      import_status: "ready",
      article: {
        id: ARTICLE_UUID,
        source_type: articleOverrides.source_type ?? "web",
        canonical_url:
          articleOverrides.canonical_url ?? "https://example-journal.org/essays/manual-reextract",
        source_domain: "example-journal.org",
        title: "Old Corrupted Title",
        authors: [],
        detected_language: "en",
        access_state: articleOverrides.access_state ?? "public_full",
        word_count: 10,
        content_version: 1,
      },
    },
    { status: 200 }
  );
}

describe("Manual Article Re-Extraction Edge Pipeline (POST /v1/library/items/{id}/reextract)", () => {
  it("intercepts reextract, strips spoofed client input, force-refreshes past R2 cache, and forwards trusted payload to Django", async () => {
    const targetUrl = "https://example-journal.org/essays/manual-reextract";
    const freshHtml = `<!doctype html>
      <html>
      <head>
        <title>Fresh Defuddle Re-Extracted Essay</title>
        <meta property="og:title" content="Fresh Defuddle Re-Extracted Essay">
        <meta name="author" content="Grace Hopper">
      </head>
      <body>
        <article>
          <h1>Fresh Defuddle Re-Extracted Essay</h1>
          <figure>
            <img src="https://cdn.example-journal.org/fresh-hero-2400.jpg" alt="Hero diagram" width="2400" height="1350">
            <figcaption>Fresh cover illustration</figcaption>
          </figure>
          <p>Manual re-extraction forces a fresh Cloudflare Edge Defuddle pass and permanently upgrades the stored R2 edition.</p>
          <p>Even if an older cached copy exists in extract v6 cache, force_refresh guarantees the origin page is fetched cleanly.</p>
        </article>
      </body>
      </html>`;

    const bucket = createMemoryBucket();
    const cacheHash = await sha256Hex(targetUrl);
    await bucket.put(
      `cache/extract/v6/${cacheHash}.json`,
      JSON.stringify({
        title: "STALE R2 CACHE TITLE",
        authors: ["Stale Cache"],
        access_state: "public_full",
        blocks: [
          {
            locator_id: "blk_v1_0000_stale001",
            position: 0,
            block_type: "paragraph",
            plain_text: "This stale cached paragraph must be bypassed by force_refresh.",
          },
        ],
        _cached_at: Date.now(),
      })
    );

    const originalFetch = globalThis.fetch;
    let originFetches = 0;
    globalThis.fetch = async (input) => {
      const target =
        typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === targetUrl) {
        originFetches += 1;
        return new Response(freshHtml, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const containerCalls = [];
    setClerkJwtVerifierForTests(async (token) => ({
      ok: token === "clerk-user-jwt",
      sub: "fixture-reextract-owner",
    }));
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      const parsedUrl = new URL(req.url);
      if (req.method === "GET" && parsedUrl.pathname === `/v1/library/items/${ITEM_UUID}`) {
        containerCalls.push({
          step: "lookup",
          method: req.method,
          pathname: parsedUrl.pathname,
          search: parsedUrl.search,
          auth: req.headers.get("Authorization"),
          workerSecret: req.headers.get("X-Worker-Secret"),
          manualReextractHeader: req.headers.get("X-ReaderPod-Manual-Reextract"),
        });
        return makeLibraryItemResponse({ article: { canonical_url: targetUrl } });
      }
      if (
        req.method === "POST" &&
        parsedUrl.pathname === `/v1/library/items/${ITEM_UUID}/reextract`
      ) {
        const body = JSON.parse(await req.text());
        containerCalls.push({
          step: "reextract",
          method: req.method,
          pathname: parsedUrl.pathname,
          search: parsedUrl.search,
          auth: req.headers.get("Authorization"),
          workerSecret: req.headers.get("X-Worker-Secret"),
          manualReextractHeader: req.headers.get("X-ReaderPod-Manual-Reextract"),
          body,
        });
        return Response.json(
          {
            library_item: { id: ITEM_UUID, article: { content_version: 2 } },
            content: { content_version: 2, content_format: "markdown_v1", blocks: [] },
            hero_image_url: body.preextracted_content.hero_image_url,
          },
          { status: 200 }
        );
      }
      throw new Error(`Unexpected container call: ${req.method} ${req.url}`);
    });

    try {
      const req = new Request(
        `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract?format=markdown_v1`,
        {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer clerk-user-jwt",
            "X-Worker-Secret": "spoofed-client-secret",
            "X-ReaderPod-Manual-Reextract": "1",
          },
          body: JSON.stringify({
            url: "https://evil.invalid/ssrf-override",
            preextracted_content: {
              title: "SPOOFED BY CLIENT",
              blocks: [{ block_type: "paragraph", plain_text: "Forged text" }],
            },
          }),
        }
      );

      const resp = await worker.fetch(
        req,
        { WORKER_SHARED_SECRET: "real-edge-secret-999", CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      assert.equal(originFetches, 1, "force_refresh must bypass stale R2 cache and fetch origin once");
      assert.equal(containerCalls.length, 2);

      // Step A: Authoritative lookup
      const lookup = containerCalls[0];
      assert.equal(lookup.step, "lookup");
      assert.equal(lookup.method, "GET");
      assert.equal(lookup.search, "");
      assert.equal(lookup.auth, "Bearer clerk-user-jwt");
      assert.equal(lookup.workerSecret, null);
      assert.equal(lookup.manualReextractHeader, null);

      // Step C: Trusted forward to Django reextract
      const forwarded = containerCalls[1];
      assert.equal(forwarded.step, "reextract");
      assert.equal(forwarded.method, "POST");
      assert.equal(forwarded.search, "?format=markdown_v1");
      assert.equal(forwarded.auth, "Bearer clerk-user-jwt");
      assert.equal(forwarded.workerSecret, "real-edge-secret-999");
      assert.equal(forwarded.manualReextractHeader, "1");
      assert.equal(forwarded.body.url, undefined);

      const pre = forwarded.body.preextracted_content;
      assert.ok(pre);
      assert.equal(pre.title, "Fresh Defuddle Re-Extracted Essay");
      assert.notEqual(pre.title, "SPOOFED BY CLIENT");
      assert.notEqual(pre.title, "STALE R2 CACHE TITLE");
      assert.deepEqual(pre.authors, ["Grace Hopper"]);
      assert.equal(pre.access_state, "public_full");
      assert.equal(pre.content_format, "markdown_v1");
      assert.equal(pre.canonical_url, targetUrl);
      assert.match(String(pre.content_sha256), /^[a-f0-9]{64}$/);
      assert.ok(
        typeof pre.markdown_body === "string" &&
          pre.markdown_body.includes("permanently upgrades the stored R2 edition")
      );
      assert.ok(pre.blocks.some((b) => b.plain_text.includes("force_refresh")));
      assert.ok(pre.sidecar && Array.isArray(pre.sidecar.blocks));
      assert.ok(pre.blocks.some((b) => b.block_type === "cover" && b.media_ref?.includes("fresh-hero-2400.jpg")));
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("fails closed when unauthenticated or when WORKER_SHARED_SECRET is absent", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      throw new Error(`Must not fetch origin when auth/config fails: ${String(input)}`);
    };

    try {
      const unauthReq = new Request(
        `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`,
        { method: "POST" }
      );
      const unauthResp = await worker.fetch(
        unauthReq,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(unauthResp.status, 401);

      const directUnauth = await handleLibraryItemReextract(
        unauthReq,
        ITEM_UUID,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(directUnauth.status, 401);

      const missingSecretReq = new Request(
        `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`,
        { method: "POST", headers: { Authorization: "Bearer clerk-user-jwt" } }
      );
      const missingSecretResp = await handleLibraryItemReextract(
        missingSecretReq,
        ITEM_UUID,
        {},
        { waitUntil() {} }
      );
      assert.equal(missingSecretResp.status, 503);
      assert.equal((await missingSecretResp.json()).code, "reextract_unavailable");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("returns exact 404/401/403 status from Django lookup without touching any external URL", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      throw new Error(`Origin fetch forbidden on non-200 lookup: ${String(input)}`);
    };

    try {
      for (const status of [404, 401, 403]) {
        const calls = [];
        setContainerFetchForTests(async (req) => {
          calls.push(`${req.method} ${new URL(req.url).pathname}`);
          return Response.json({ code: `err_${status}`, message: "denied" }, { status });
        });

        const req = new Request(
          `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`,
          { method: "POST", headers: { Authorization: "Bearer clerk-user-jwt" } }
        );
        const resp = await handleLibraryItemReextract(
          req,
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, status);
        assert.equal((await resp.json()).code, `err_${status}`);
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      }
    } finally {
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("returns 422 reextract_not_eligible for file_import, authorized_web, non-web/x_post, and non-http URLs without extracting", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      throw new Error(`Ineligible item must never trigger origin fetch: ${String(input)}`);
    };

    const cases = [
      { label: "file_import", saved_via: "file_import" },
      { label: "authorized_web", saved_via: "authorized_web" },
      { label: "authorized_full", article: { access_state: "authorized_full" } },
      { label: "pdf", article: { source_type: "pdf" } },
      { label: "epub", article: { source_type: "epub" } },
      { label: "podcast", article: { source_type: "podcast" } },
      { label: "youtube", article: { source_type: "youtube" } },
      { label: "email", article: { source_type: "email" } },
      { label: "gmail_scheme", article: { canonical_url: "gmail://thread/12345" } },
      { label: "mailto_scheme", article: { canonical_url: "mailto:author@example.org" } },
      { label: "loopback_ssrf", article: { canonical_url: "http://127.0.0.1/admin" } },
    ];

    try {
      for (const testCase of cases) {
        const calls = [];
        setContainerFetchForTests(async (req) => {
          calls.push(`${req.method} ${new URL(req.url).pathname}`);
          return makeLibraryItemResponse(testCase);
        });

        const req = new Request(
          `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`,
          { method: "POST", headers: { Authorization: "Bearer clerk-user-jwt" } }
        );
        const resp = await handleLibraryItemReextract(
          req,
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422, testCase.label);
        assert.equal((await resp.json()).code, "reextract_not_eligible", testCase.label);
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`], testCase.label);
      }
    } finally {
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("returns 422 reextract_withheld for paywalled, owner-excluded, blocklisted, or Discover-withheld articles without calling Django reextract", async () => {
    const originalFetch = globalThis.fetch;

    // 1. Owner paywall domain (ft.com) -> 422 without even touching origin
    {
      globalThis.fetch = async (input) => {
        throw new Error(`Owner paywall domain must not fetch origin: ${String(input)}`);
      };
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: "https://www.ft.com/content/12345" },
        });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422);
        assert.equal((await resp.json()).code, "reextract_withheld");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }

    // 2. Owner-held paywall (wsj.com) -> 422 reextract_withheld without touching origin
    {
      globalThis.fetch = async (input) => {
        throw new Error(`Owner paywall domain must not fetch origin: ${String(input)}`);
      };
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: "https://www.wsj.com/articles/example-story" },
        });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422);
        assert.equal((await resp.json()).code, "reextract_withheld");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }

    // 2b. Non-owner-held publisher returning factual JSON-LD isAccessibleForFree=false -> 422 reextract_withheld
    {
      globalThis.fetch = async () =>
        new Response(
          `<!doctype html><html><head><title>Subscriber Analysis</title><script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script></head><body><article><h1>Subscriber Analysis</h1><p>Subscriber preview paragraph for factual paywall reextract verification.</p></article></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
        );
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: "https://www.economist.com/leaders/2026/12/23/sample-story" },
        });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422);
        assert.equal((await resp.json()).code, "reextract_withheld");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }

    // 3. Admin blocklisted domain (451) -> 422 reextract_withheld
    {
      globalThis.fetch = async (input) => {
        throw new Error(`Blocklisted domain must not fetch origin: ${String(input)}`);
      };
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: "https://blocked.example.org/essay" },
        });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          {
            WORKER_SHARED_SECRET: "real-edge-secret-999",
            EXTRACTION_DOMAIN_BLOCKLIST: "blocked.example.org",
          },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422);
        assert.equal((await resp.json()).code, "reextract_withheld");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }

    // 4. Discover reading withheld (X-Discover-Reading: withheld) -> 422 reextract_withheld
    {
      const withdrawnUrl = "https://research.example.org/withdrawn-essay";
      const bucket = createMemoryBucket();
      await bucket.put(
        PUBLISHED_READING_KEY,
        JSON.stringify({
          automated: true,
          daily_run_date: "2026-12-22",
          items: [],
          withdrawn_article_digests: [readingDigest(withdrawnUrl)],
        })
      );
      globalThis.fetch = async (input) => {
        throw new Error(`Withdrawn Discover article must not fetch origin: ${String(input)}`);
      };
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({ article: { canonical_url: withdrawnUrl } });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          {
            WORKER_SHARED_SECRET: "real-edge-secret-999",
            DISCOVER_PUBLIC_READING: "true",
            DISCOVER_AUTOMATIC_READING: "true",
            CONTENT_BUCKET: bucket,
          },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 422);
        assert.equal((await resp.json()).code, "reextract_withheld");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }
  });

  it("returns 502 reextract_failed on upstream 503 or empty extraction without calling Django reextract", async () => {
    const originalFetch = globalThis.fetch;

    for (const scenario of ["upstream_503", "empty_body"]) {
      globalThis.fetch = async () => {
        if (scenario === "upstream_503") {
          return new Response("Service Unavailable", { status: 503 });
        }
        return new Response("<!doctype html><html><head><title>Empty</title></head><body></body></html>", {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      };

      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: `https://flaky.example.org/${scenario}` },
        });
      });

      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 502, scenario);
        assert.equal((await resp.json()).code, "reextract_failed", scenario);
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`], scenario);
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }
  });

  it("returns 502 reextract_failed on Edge extraction timeout without calling Django reextract", async () => {
    const originalFetch = globalThis.fetch;
    const originalSetTimeout = globalThis.setTimeout;
    let triggerReextractTimeout;
    let releaseOrigin;
    const originHung = new Promise((resolve) => {
      releaseOrigin = resolve;
    });

    globalThis.setTimeout = (fn, ms, ...rest) => {
      if (ms === 20_000) {
        triggerReextractTimeout = fn;
        return originalSetTimeout(() => {}, 60_000);
      }
      return originalSetTimeout(fn, ms, ...rest);
    };

    let enteredOrigin;
    const originStarted = new Promise((resolve) => {
      enteredOrigin = resolve;
    });
    globalThis.fetch = async () => {
      enteredOrigin();
      await originHung;
      return new Response("too late", { status: 200 });
    };

    const calls = [];
    setContainerFetchForTests(async (req) => {
      calls.push(`${req.method} ${new URL(req.url).pathname}`);
      return makeLibraryItemResponse({
        article: { canonical_url: "https://slow-publisher.example.org/long-article" },
      });
    });

    try {
      const pending = handleLibraryItemReextract(
        new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
          method: "POST",
          headers: { Authorization: "Bearer clerk-user-jwt" },
        }),
        ITEM_UUID,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      await originStarted;
      assert.equal(typeof triggerReextractTimeout, "function");
      triggerReextractTimeout();

      const resp = await pending;
      assert.equal(resp.status, 502);
      assert.equal((await resp.json()).code, "reextract_failed");
      assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
    } finally {
      releaseOrigin();
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
      globalThis.setTimeout = originalSetTimeout;
    }
  });

  it("prevents percent-encoded or repeated-slash reextract bypass (rejecting retired PATs and guarding Clerk JWTs) and never forwards client preextracted_content", async () => {
    const targetUrl = "https://example-journal.org/essays/pat-encoded-path";
    const freshHtml = `<!doctype html>
      <html>
      <head><title>Authoritative Origin Essay</title></head>
      <body><article><h1>Authoritative Origin Essay</h1><p>Real authoritative prose from origin, never client spoofed text.</p></article></body>
      </html>`;

    const patSecret = "rp_live_reextract_pat_0123456789abcdef";
    const patHash = await sha256Hex(patSecret);
    const bucket = createMemoryBucket();
    await bucket.put(
      `integrations/token-index/${patHash}.json`,
      JSON.stringify({
        user_id: "pat-owner-user",
        token_id: "tok_reextract_1",
        prefix: patSecret.slice(0, 16),
        created_at: new Date().toISOString(),
      })
    );
    await bucket.put(
      "integrations/tokens/pat-owner-user.json",
      JSON.stringify({
        tokens: [{ id: "tok_reextract_1", token_hash: patHash, scopes: ["read", "write"], revoked_at: null }],
      })
    );

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target =
        typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === targetUrl) {
        return new Response(freshHtml, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const pathsToTest = [
      `/v1/library/items/${ITEM_UUID}/%72eextract`,
      `/v1/library/%69tems/${ITEM_UUID}/reextract`,
      `/v1/library/items/${ITEM_UUID}/reextract//`,
      `/v1//library//items/${ITEM_UUID}//reextract`,
    ];

    try {
      // 1. Retired PATs fail closed with 401 across all percent-encoded/repeated-slash variants
      for (const path of pathsToTest) {
        const patResp = await worker.fetch(
          new Request(`https://api.getreaderpod.app${path}`, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: `Bearer ${patSecret}`,
              "X-ReaderPod-Manual-Reextract": "1",
            },
            body: JSON.stringify({ preextracted_content: { title: "SPOOFED" } }),
          }),
          { WORKER_SHARED_SECRET: "real-edge-secret-999", CONTENT_BUCKET: bucket },
          { waitUntil() {} }
        );
        assert.equal(patResp.status, 401, `Retired PAT must fail closed on ${path}`);
      }

      // 2. Valid Clerk session JWT across percent-encoded/repeated-slash variants MUST still route through handleLibraryItemReextract and strip client preextracted_content
      setClerkJwtVerifierForTests(async (tok) =>
        tok === "valid-reextract-jwt" ? { ok: true, sub: "reextract-owner-user", sid: "sess_reextract" } : { ok: false, reason: "invalid" }
      );
      for (const path of pathsToTest) {
        const containerCalls = [];
        setContainerFetchForTests(async (req) => {
          const parsedUrl = new URL(req.url);
          if (parsedUrl.pathname === "/v1/internal/accounts/product-session") {
            return new Response(null, {
              status: 204,
              headers: {
                "Cache-Control": "private, no-store",
                "X-ReaderPod-Product-Admission": "readerpod-existing-owner-v1",
              },
            });
          }
          if (req.method === "GET" && parsedUrl.pathname === `/v1/library/items/${ITEM_UUID}`) {
            containerCalls.push({
              step: "lookup",
              manualReextractHeader: req.headers.get("X-ReaderPod-Manual-Reextract"),
            });
            return makeLibraryItemResponse({ article: { canonical_url: targetUrl } });
          }
          if (
            req.method === "POST" &&
            parsedUrl.pathname === `/v1/library/items/${ITEM_UUID}/reextract`
          ) {
            containerCalls.push({
              step: "reextract",
              manualReextractHeader: req.headers.get("X-ReaderPod-Manual-Reextract"),
              workerSecret: req.headers.get("X-Worker-Secret"),
              body: JSON.parse(await req.text()),
            });
            return Response.json({ ok: true }, { status: 200 });
          }
          throw new Error(`Bypassed reextract handler! Unexpected call: ${req.method} ${req.url}`);
        });

        const req = new Request(`https://api.getreaderpod.app${path}`, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer valid-reextract-jwt",
            "X-ReaderPod-Manual-Reextract": "1",
            "CF-Connecting-IP": `198.51.100.${pathsToTest.indexOf(path) + 10}`,
          },
          body: JSON.stringify({
            preextracted_content: {
              title: "SPOOFED VIA PERCENT ENCODING",
              blocks: [{ block_type: "paragraph", plain_text: "Poisoned Zone A text" }],
            },
          }),
        });

        const resp = await worker.fetch(
          req,
          { WORKER_SHARED_SECRET: "real-edge-secret-999", CONTENT_BUCKET: bucket },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 200, path);
        assert.equal(containerCalls.length, 2, path);
        assert.equal(containerCalls[0].step, "lookup", path);
        assert.equal(containerCalls[0].manualReextractHeader, null, path);
        assert.equal(containerCalls[1].step, "reextract", path);
        assert.equal(containerCalls[1].manualReextractHeader, "1", path);
        assert.equal(containerCalls[1].workerSecret, "real-edge-secret-999", path);
        assert.equal(containerCalls[1].body.preextracted_content.title, "Authoritative Origin Essay", path);
      }

      // Malformed percent-encoding fails closed with 400
      const malformedReq = new Request(
        `https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/%ZZeextract`,
        {
          method: "POST",
          headers: { Authorization: "Bearer valid-reextract-jwt" },
        }
      );
      const malformedResp = await worker.fetch(
        malformedReq,
        { WORKER_SHARED_SECRET: "real-edge-secret-999", CONTENT_BUCKET: bucket },
        { waitUntil() {} }
      );
      assert.equal(malformedResp.status, 400);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects public URL redirecting to an owner-paywalled or blocklisted canonical_url with 422 reextract_withheld", async () => {
    const originalFetch = globalThis.fetch;

    // Redirect to ft.com even when PAYWALL_ALLOWLIST_DOMAINS overrides ft.com -> discoverOwnerPaywallUrl blocks it
    const sourceUrl = "https://open-redirect.example.org/to-ft";
    const ftTarget = "https://www.ft.com/content/123456";
    globalThis.fetch = async (input) => {
      const target =
        typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === sourceUrl) {
        return new Response(null, { status: 302, headers: { Location: ftTarget } });
      }
      if (target === ftTarget) {
        return new Response(
          "<!doctype html><html><head><title>FT Essay</title></head><body><article><p>Long enough article body text from Financial Times to verify owner paywall check catches full URLs.</p></article></body></html>",
          { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
        );
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const calls = [];
    setContainerFetchForTests(async (req) => {
      calls.push(`${req.method} ${new URL(req.url).pathname}`);
      return makeLibraryItemResponse({ article: { canonical_url: sourceUrl } });
    });

    try {
      const resp = await handleLibraryItemReextract(
        new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
          method: "POST",
          headers: { Authorization: "Bearer clerk-user-jwt" },
        }),
        ITEM_UUID,
        {
          WORKER_SHARED_SECRET: "real-edge-secret-999",
          PAYWALL_ALLOWLIST_DOMAINS: "nytimes.com,ft.com",
        },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 422);
      assert.equal((await resp.json()).code, "reextract_withheld");
      assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
    } finally {
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects existing paywall_preview items on Step A without fetching origin", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      throw new Error(`Existing paywall_preview item must not trigger origin fetch: ${String(input)}`);
    };
    const calls = [];
    setContainerFetchForTests(async (req) => {
      calls.push(`${req.method} ${new URL(req.url).pathname}`);
      return makeLibraryItemResponse({ article: { access_state: "paywall_preview" } });
    });
    try {
      const resp = await handleLibraryItemReextract(
        new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
          method: "POST",
          headers: { Authorization: "Bearer clerk-user-jwt" },
        }),
        ITEM_UUID,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 422);
      assert.equal((await resp.json()).code, "reextract_withheld");
      assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
    } finally {
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("enforces Edge extract rate limiting with 429 RATE_LIMIT_EXCEEDED and Retry-After", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response("<html><head><title>Quick</title></head><body><article><p>Quick test article prose.</p></article></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });

    setClerkJwtVerifierForTests(async (token) => ({
      ok: token === "clerk-rl-jwt",
      sub: "fixture-rl-owner",
    }));
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-rl-jwt");
      if (receipt) return receipt;
      if (req.method === "GET") {
        return makeLibraryItemResponse({
          article: { canonical_url: "https://rate-limit.example.org/story" },
        });
      }
      return Response.json({ ok: true }, { status: 200 });
    });

    const env = {
      WORKER_SHARED_SECRET: "real-edge-secret-999",
      EDGE_RATE_LIMIT_MAX_PER_MIN: "1",
    };
    const makeReq = () =>
      new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
        method: "POST",
        headers: {
          Authorization: "Bearer clerk-rl-jwt",
          "CF-Connecting-IP": "203.0.113.77",
        },
      });

    try {
      const first = await worker.fetch(makeReq(), env, { waitUntil() {} });
      assert.equal(first.status, 200);

      const second = await worker.fetch(makeReq(), env, { waitUntil() {} });
      assert.equal(second.status, 429);
      assert.ok(Number(second.headers.get("Retry-After")) >= 1);
      assert.equal((await second.json()).code, "RATE_LIMIT_EXCEEDED");
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("returns transient 503 reextract_failed on Discover 503 withheld outage and 502 reextract_failed on Step C transport error", async () => {
    const originalFetch = globalThis.fetch;

    // 1. Transient R2 outage while checking Discover reading authority -> 503 reextract_failed (not 422 withheld)
    {
      const outageBucket = {
        async get(key) {
          if (key === PUBLISHED_READING_KEY) throw new Error("R2 outage");
          return null;
        },
        async put() {},
      };
      const calls = [];
      setContainerFetchForTests(async (req) => {
        calls.push(`${req.method} ${new URL(req.url).pathname}`);
        return makeLibraryItemResponse({
          article: { canonical_url: "https://research.example.org/outage-essay" },
        });
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          {
            WORKER_SHARED_SECRET: "real-edge-secret-999",
            DISCOVER_PUBLIC_READING: "true",
            DISCOVER_AUTOMATIC_READING: "true",
            CONTENT_BUCKET: outageBucket,
          },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 503);
        assert.equal((await resp.json()).code, "reextract_failed");
        assert.deepEqual(calls, [`GET /v1/library/items/${ITEM_UUID}`]);
      } finally {
        setContainerFetchForTests(null);
      }
    }

    // 2. Step C non-timeout container failure -> 502 reextract_failed with Cache-Control: private, no-store
    {
      globalThis.fetch = async () =>
        new Response(
          "<!doctype html><html><head><title>Step C Failure</title></head><body><article><p>Valid prose whose Step C container call fails with transport error.</p></article></body></html>",
          { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
        );
      setContainerFetchForTests(async (req) => {
        if (req.method === "GET") {
          return makeLibraryItemResponse({
            article: { canonical_url: "https://step-c-failure.example.org/essay" },
          });
        }
        throw new Error("Container socket reset");
      });
      try {
        const resp = await handleLibraryItemReextract(
          new Request(`https://api.getreaderpod.app/v1/library/items/${ITEM_UUID}/reextract`, {
            method: "POST",
            headers: { Authorization: "Bearer clerk-user-jwt" },
          }),
          ITEM_UUID,
          { WORKER_SHARED_SECRET: "real-edge-secret-999" },
          { waitUntil() {} }
        );
        assert.equal(resp.status, 502);
        assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
        assert.equal((await resp.json()).code, "reextract_failed");
      } finally {
        setContainerFetchForTests(null);
        globalThis.fetch = originalFetch;
      }
    }
  });
});
