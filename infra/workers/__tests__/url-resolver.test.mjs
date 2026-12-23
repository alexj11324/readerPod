import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  extractArticleFromHtml,
  handleWebExtract,
} from "../extract.ts";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import {
  isPrivateOrBlockedHost,
  resolveCanonicalUrl,
  URL_RESOLVER_NEGATIVE_CACHE_TTL_MS,
  validateSafePublicHttpUrl,
} from "../url-resolver.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APPLE_NEWS_WSJ_URL = "https://apple.news/Aj1Vhu_eaTdOYit8XfIzPpA";
const EXPECTED_WSJ_URL =
  "https://www.wsj.com/tech/ai/openai-anthropic-china-ai-model-competition-7ae7665b";
const APPLE_NEWS_WSJ_FIXTURE = fs.readFileSync(
  path.join(__dirname, "fixtures", "apple-news-wsj-interstitial.html"),
  "utf8"
);

function createMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const val = store.get(key);
      if (val === undefined) return null;
      return {
        async json() {
          return JSON.parse(val);
        },
        async text() {
          return val;
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

describe("Issue #37 Unified URL Resolver & Content Quality Gate", () => {
  it("resolves real Apple News WSJ interstitial fixture for FREE with 0 Firecrawl calls", async () => {
    let firecrawlCalls = 0;
    const mockFetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("api.firecrawl.dev")) {
        firecrawlCalls += 1;
        throw new Error("Firecrawl MUST NOT be called when free resolver succeeds");
      }
      if (target === APPLE_NEWS_WSJ_URL) {
        return new Response(APPLE_NEWS_WSJ_FIXTURE, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const result = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { FIRECRAWL_API_KEY: "fc-test-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );

    assert.equal(result.status, "resolved");
    assert.equal(result.resolvedUrl, EXPECTED_WSJ_URL);
    assert.equal(result.changed, true);
    assert.equal(result.provider, "domain_adapter_apple_news");
    assert.equal(result.adapterName, "apple_news");
    assert.equal(result.creditsUsed, 0);
    assert.equal(firecrawlCalls, 0);
    assert.equal(result.interstitialDetected, true);
    assert.equal(
      result.wrapperMeta?.title,
      "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models"
    );
    assert.equal(result.wrapperMeta?.publisher, "The Wall Street Journal");
    assert.ok(result.wrapperMeta?.imageUrl?.startsWith("https://c.apple.news/"));
  });

  it("resolves Google News RSS wrappers through the deterministic batchexecute adapter", async () => {
    const wrapperUrl = "https://news.google.com/rss/articles/testarticleid?oc=5";
    const publisherUrl = "https://aeon.co/essays/we-need-to-rethink-global-capitalism-to-see-asias-role";
    let decodeCalls = 0;
    const dataP = '%.@.&quot;en-US&quot;,&quot;US&quot;,null,null,1,1,&quot;testarticleid&quot;,1,&quot;signature&quot;]';
    const wrapperHtml = `<!doctype html><html><body><c-wiz data-p="${dataP}"></c-wiz></body></html>`;
    const mockFetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === wrapperUrl) {
        return new Response(wrapperHtml, { status: 200, headers: { "Content-Type": "text/html" } });
      }
      if (target === "https://news.google.com/_/DotsSplashUi/data/batchexecute") {
        decodeCalls += 1;
        assert.equal(init?.method, "POST");
        assert.ok(String(init?.body || "").startsWith("f.req="));
        const inner = JSON.stringify(["garturlres", publisherUrl]);
        return new Response(`')]}'\n${JSON.stringify([["wrb.fr", "Fbv4je", inner, null, null, "generic"]])}`, {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const result = await resolveCanonicalUrl(wrapperUrl, undefined, undefined, { fetchFn: mockFetch });
    assert.equal(result.status, "resolved");
    assert.equal(result.resolvedUrl, publisherUrl);
    assert.equal(result.provider, "domain_adapter_google_news");
    assert.equal(result.adapterName, "google_news");
    assert.equal(result.creditsUsed, 0);
    assert.equal(decodeCalls, 1);
  });

  it("handleWebExtract on Apple News WSJ returns wsj.com paywall_preview with real cover/title, 0 interstitial blocks, and 0 Firecrawl calls even when WSJ returns 401 DataDome", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("api.firecrawl.dev")) {
        firecrawlCalls += 1;
        throw new Error("Firecrawl MUST NOT be called");
      }
      if (target === APPLE_NEWS_WSJ_URL) {
        return new Response(APPLE_NEWS_WSJ_FIXTURE, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      if (target === EXPECTED_WSJ_URL) {
        return new Response("DataDome Challenge", {
          status: 401,
          headers: { "Content-Type": "text/html", "x-datadome": "protected" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    try {
      const req = new Request("https://api.getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: APPLE_NEWS_WSJ_URL, context: "import" }),
      });
      const resp = await handleWebExtract(
        req,
        { FIRECRAWL_API_KEY: "fc-test-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();

      assert.equal(data.canonical_url, EXPECTED_WSJ_URL);
      assert.equal(data.original_url, APPLE_NEWS_WSJ_URL);
      assert.equal(data.domain, "wsj.com");
      assert.equal(data.site_name, "The Wall Street Journal");
      assert.equal(
        data.title,
        "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models"
      );
      assert.equal(data.access_state, "paywall_preview");
      assert.equal(data.fallback_reason, "http_401");
      assert.equal(data.paywall_policy, "open_web");
      assert.equal(data.is_paywall_allowlisted, false);
      assert.deepEqual(data.blocks, []);
      assert.ok(data.hero_image_url?.startsWith("https://c.apple.news/"));
      assert.ok(!data.hero_image_url?.includes("Appicon"));
      assert.ok(data.lead_excerpt?.includes("American frontier labs"));
      assert.equal(data.url_resolution?.provider, "domain_adapter_apple_news");
      assert.equal(data.url_resolution?.credits_used, 0);
      assert.equal(firecrawlCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  for (const [kind, link] of [
    ["anchor", url => `<a href="${url}"><span class="click-here">Click here</span><span class="tap-here">Tap here</span></a>`],
    ["redirect", url => `<script>redirectToUrlAfterTimeout("${url}", 500)</script>`],
    ["refresh", url => `<meta http-equiv="refresh" content="0;url=${url}">`],
    ["canonical", url => `<link rel="canonical" href="${url}">`],
    ["metadata", url => `<meta property="og:url" content="${url}">`],
  ]) {
    it("handleWebExtract resolves an open-access Apple News link to the publisher and extracts full article for free: " + kind, async t => {
      const openAppleUrl = "https://apple.news/AopenAccessTestArticle123" + kind;
      const openPublisherUrl = "https://open-journal.example.org/2026/12/open-weights/" + kind;
      const signal = link(openPublisherUrl);
      const appleInterstitial = `<!doctype html><html><head>
        <title>Open Weights Milestone — Open Journal</title>
        <meta name="Author" content="Open Journal" />
        ${kind === "anchor" ? "" : signal}
      </head><body>
        <div class="inner-content has-icon">
          <h1>Opening story…</h1>
          <a class="more" href="https://www.apple.com/news/">Learn more about Apple News</a>
          <p>${kind === "anchor" ? signal : ""} if the story doesn't open.</p>
        </div>
      </body></html>`;
      const openArticleHtml = `<!doctype html><html><head>
        <title>Open Weights Milestone</title>
        <meta name="author" content="Grace Hopper" />
        <meta property="og:site_name" content="Open Journal" />
      </head><body><article>
        <h1>Open Weights Milestone</h1>
        <p>Developers around the world are increasingly deploying open-weight language models on commodity hardware with dramatically lower inference costs.</p>
        <p>Benchmarks across coding, reasoning, and multilingual translation show that smaller specialized models now rival frontier proprietary endpoints for many production tasks.</p>
        <p>Enterprise engineering teams report that predictable latency, local privacy guarantees, and transparent cost structures are driving the migration.</p>
      </article></body></html>`;

      const requests = [];
      t.mock.method(globalThis, "fetch", async (input) => {
        const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        requests.push(target);
        if (target === openAppleUrl) {
          return new Response(appleInterstitial, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        if (target === openPublisherUrl) {
          return new Response(openArticleHtml, { status: 200, headers: { "Content-Type": "text/html" } });
        }
        throw new Error(`Unexpected fetch URL: ${target}`);
      });

      const req = new Request("https://api.getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: openAppleUrl, context: "import" }),
      });
      const resp = await handleWebExtract(req, {}, { waitUntil() {} });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.canonical_url, openPublisherUrl);
      assert.equal(data.original_url, openAppleUrl);
      assert.equal(data.access_state, "public_full");
      assert.equal(data.title, "Open Weights Milestone");
      assert.deepEqual(data.authors, ["Grace Hopper"]);
      assert.ok(data.blocks.length >= 3);
      const prose = data.blocks.map(block => block.plain_text).join(" ");
      assert.match(prose, /open-weight language models/);
      assert.match(prose, /predictable latency/);
      assert.doesNotMatch(prose, /Opening story|Learn more about Apple News|Click here/);
      assert.deepEqual(requests, [openAppleUrl, openPublisherUrl]);
      assert.equal(data.url_resolution?.credits_used, 0);
    });
  }

  async function checkLateImport(response) {
    const originalFetch = globalThis.fetch;
    const originalSetTimeout = globalThis.setTimeout;
    let expireImport;
    let releaseWrapper;
    let wrapperEntered;
    const hold = new Promise((resolve) => { releaseWrapper = resolve; });
    const entered = new Promise((resolve) => { wrapperEntered = resolve; });
    const originPaths = [];
    const containerPaths = [];

    globalThis.setTimeout = (fn, delay, ...args) => {
      if (delay !== 8_000 || expireImport) return originalSetTimeout(fn, delay, ...args);
      expireImport = fn;
      return originalSetTimeout(() => {}, 60_000).unref();
    };
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      originPaths.push(target);
      if (target !== APPLE_NEWS_WSJ_URL) {
        throw new Error("publisher work must not start after import handoff");
      }
      wrapperEntered();
      await hold;
      return response();
    };
    setClerkJwtVerifierForTests(async token=>({ok:token==="fixture-clerk",sub:"synthetic-handoff-owner"}));
    setContainerFetchForTests(async (request) => {
      const proof=existingOwnerReceipt(request,"Bearer fixture-clerk");
      if (proof) return proof;
      const path = new URL(request.url).pathname;
      containerPaths.push(path);
      if (path.endsWith("/existing-readable")) return Response.json({code:"not_found"},{status:404,headers:{"X-ReaderPod-Import-Lookup":"miss"}});
      assert.equal(path, "/v1/library/imports");
      assert.equal((await request.json()).url, APPLE_NEWS_WSJ_URL);
      return Response.json({ deduplicated: false }, { status: 201 });
    });
    try {
      const pending = worker.fetch(new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          Authorization: "Bearer fixture-clerk",
          "Content-Type": "application/json",
          "Idempotency-Key": "idem-apple-late-01",
        },
        body: JSON.stringify({ url: APPLE_NEWS_WSJ_URL, saved_via: "manual" }),
      }), { WORKER_SHARED_SECRET: "fixture-import-secret" }, { waitUntil() {} });
      let harnessTimeout;
      try {
        await Promise.race([entered, new Promise((_, reject) => {
          harnessTimeout = originalSetTimeout(() => reject(new Error("wrapper was not reached")), 2_000);
        })]);
      } finally {
        clearTimeout(harnessTimeout);
      }
      assert.equal(typeof expireImport, "function");
      expireImport();
      assert.equal((await pending).status, 201);
      releaseWrapper();
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(containerPaths, ["/v1/library/imports/existing-readable","/v1/library/imports"]);
      assert.deepEqual(originPaths, [APPLE_NEWS_WSJ_URL]);
    } finally {
      releaseWrapper();
      globalThis.fetch = originalFetch;
      globalThis.setTimeout = originalSetTimeout;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    }
  }

  it("does not start publisher extraction after a known wrapper resolves past the import handoff", async () => {
    for (const response of [
      () => new Response(APPLE_NEWS_WSJ_FIXTURE, { headers: { "Content-Type": "text/html" } }),
      () => new Response(APPLE_NEWS_WSJ_FIXTURE.replaceAll("www.wsj.com", "journal.example.org"),
        { headers: { "Content-Type": "text/html" } }),
      () => new Response("unavailable", { status: 503 }),
      () => { throw new Error("timed out"); },
    ]) await checkLateImport(response);
  });

  it("POST /v1/library/imports rewrites Apple News URL to canonical publisher URL for deduplication and preserves original_url", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === APPLE_NEWS_WSJ_URL) {
        return new Response(APPLE_NEWS_WSJ_FIXTURE, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      if (target === EXPECTED_WSJ_URL) {
        return new Response("Blocked", { status: 401, headers: { "Content-Type": "text/html" } });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const captured = [];
    const containerPaths = [];
    setClerkJwtVerifierForTests(async token=>({ok:token==="clerk-user-jwt",sub:"synthetic-source-owner"}));
    setContainerFetchForTests(async (req) => {
      const proof=existingOwnerReceipt(req,"Bearer clerk-user-jwt");
      if (proof) return proof;
      const path = new URL(req.url).pathname;
      containerPaths.push(path);
      if (path.endsWith("/existing-readable")) return Response.json({code:"not_found"},{status:404,headers:{"X-ReaderPod-Import-Lookup":"miss"}});
      assert.equal(path, "/v1/library/imports", "an unknown wrapper still requires final-host policy");
      captured.push({
        workerSecret: req.headers.get("X-Worker-Secret"),
        body: JSON.parse(await req.text()),
      });
      return Response.json({ deduplicated: false, import_job_id: "job-apple-wsj" }, { status: 201 });
    });

    try {
      const req = new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer clerk-user-jwt",
          "Idempotency-Key": "idem-apple-wsj-01",
        },
        body: JSON.stringify({
          url: APPLE_NEWS_WSJ_URL,
          saved_via: "share_extension",
        }),
      });
      const resp = await worker.fetch(
        req,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 201);
      assert.deepEqual(containerPaths, ["/v1/library/imports/existing-readable","/v1/library/imports/existing-readable","/v1/library/imports"]);
      assert.equal(captured.length, 1);
      const forwarded = captured[0].body;
      assert.equal(forwarded.url, EXPECTED_WSJ_URL);
      assert.equal(forwarded.original_url, APPLE_NEWS_WSJ_URL);
      assert.equal(forwarded.preextracted_content.access_state, "paywall_preview");
      assert.deepEqual(forwarded.preextracted_content.blocks, []);
      assert.equal(
        forwarded.preextracted_content.title,
        "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models"
      );
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("handles HTTP 301/302/307/308 redirect chains and meta-refresh safely", async () => {
    const mockFetch = async (input) => {
      const target = typeof input === "string" ? input : input.toString();
      if (target === "https://short.example.org/a") {
        return new Response(null, { status: 301, headers: { Location: "/b" } });
      }
      if (target === "https://short.example.org/b") {
        return new Response(null, {
          status: 302,
          headers: { Location: "https://tracker.example.org/c" },
        });
      }
      if (target === "https://tracker.example.org/c") {
        return new Response(
          `<html><head><meta http-equiv="refresh" content="0; url=https://dest.example.org/story"></head><body>Redirecting...</body></html>`,
          { status: 200, headers: { "Content-Type": "text/html" } }
        );
      }
      if (target === "https://dest.example.org/story") {
        return new Response(
          `<html><head><title>Final Story</title></head><body><article><p>Real story body.</p></article></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html" } }
        );
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    const res = await resolveCanonicalUrl(
      "https://short.example.org/a",
      {},
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(res.status, "resolved");
    assert.equal(res.resolvedUrl, "https://dest.example.org/story");
    assert.equal(res.hops.length, 3);
    assert.equal(res.hops[0].kind, "http_redirect");
    assert.equal(res.hops[2].kind, "meta_refresh");
    assert.ok(res.prefetchedHtml?.includes("Real story body."));
  });

  it("blocks SSRF private/metadata/loopback IPs, unsafe schemes, embedded credentials, redirect loops, and malicious redirects", async () => {
    // Direct host / IP / obfuscation / IPv6 checks
    const blockedHosts = [
      "localhost",
      "sub.localhost",
      "internal.local",
      "service.internal",
      "metadata.google.internal",
      "127.0.0.1",
      "10.0.0.1",
      "172.16.0.1",
      "192.168.1.1",
      "169.254.169.254",
      "100.64.0.1",
      "0.0.0.0",
      "2130706433",
      "0x7f000001",
      "::1",
      "[::1]",
      "[::ffff:127.0.0.1]",
      "[::ffff:169.254.169.254]",
      "[fc00::1]",
      "[fe80::1]",
    ];
    for (const host of blockedHosts) {
      assert.equal(isPrivateOrBlockedHost(host), true, `Expected ${host} to be blocked`);
    }

    assert.equal(validateSafePublicHttpUrl("javascript:alert(1)").ok, false);
    assert.equal(validateSafePublicHttpUrl("file:///etc/passwd").ok, false);
    assert.equal(validateSafePublicHttpUrl("http://user:pass@example.com/a").ok, false);

    // Public URL redirecting to AWS/GCP cloud metadata IP
    const ssrfRedirect = await resolveCanonicalUrl(
      "https://evil.example.org/open-redirect",
      {},
      { waitUntil() {} },
      {
        fetchFn: async () =>
          new Response(null, {
            status: 302,
            headers: { Location: "http://169.254.169.254/latest/meta-data/" },
          }),
      }
    );
    assert.equal(ssrfRedirect.status, "blocked");
    assert.ok(ssrfRedirect.fallbackReason?.includes("private_or_blocked_host"));

    // Redirect loop A -> B -> A
    const loopResult = await resolveCanonicalUrl(
      "https://loop.example.org/a",
      {},
      { waitUntil() {} },
      {
        fetchFn: async (input) => {
          const u = typeof input === "string" ? input : input.toString();
          return new Response(null, {
            status: 302,
            headers: {
              Location: u.endsWith("/a") ? "https://loop.example.org/b" : "https://loop.example.org/a",
            },
          });
        },
      }
    );
    assert.equal(loopResult.status, "blocked");
    assert.equal(loopResult.fallbackReason, "redirect_loop");
  });

  it("caches resolved URLs in R2 and serves subsequent calls with cacheHit=true and 0 upstream fetches", async () => {
    const bucket = createMemoryR2Bucket();
    let fetchCount = 0;
    const mockFetch = async () => {
      fetchCount += 1;
      return new Response(APPLE_NEWS_WSJ_FIXTURE, {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    };

    const first = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(first.cacheHit, false);
    assert.equal(first.resolvedUrl, EXPECTED_WSJ_URL);
    assert.equal(fetchCount, 1);

    const second = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(second.cacheHit, true);
    assert.equal(second.provider, "cache");
    assert.equal(second.resolvedUrl, EXPECTED_WSJ_URL);
    assert.equal(second.creditsUsed, 0);
    assert.equal(fetchCount, 1, "Second lookup must hit R2 cache without upstream HTTP fetch");
  });

  it("fails closed within the total resolver deadline when a publisher stalls the response body", async () => {
    const stalledUrl = "https://slow-publisher.example/article";
    const mockFetch = async () => {
      const stream = new ReadableStream({
        start() {
          // Headers arrive, but the body never yields or closes.
        },
      });
      return new Response(stream, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    };

    const started = Date.now();
    const result = await resolveCanonicalUrl(
      stalledUrl,
      {},
      { waitUntil() {} },
      { fetchFn: mockFetch, totalTimeoutMs: 300 }
    );

    assert.equal(result.status, "failed");
    assert.equal(result.fallbackReason, "body_timeout");
    assert.ok(Date.now() - started < 2_000, "stalled body must not wait for the default 12s resolver deadline");
  });

  it("invokes Firecrawl fallback ONLY when free resolution fails and ALLOW_PAID_EXTRACTION_FALLBACK=true, and does not double-bill", async () => {
    let firecrawlCalls = 0;
    const mockFetch = async (input) => {
      const target = typeof input === "string" ? input : input.toString();
      if (target === APPLE_NEWS_WSJ_URL) {
        return new Response("Temporarily Unavailable", { status: 503 });
      }
      if (target === "https://api.firecrawl.dev/v2/scrape") {
        firecrawlCalls += 1;
        return Response.json({
          success: true,
          data: {
            markdown: "# Fallback Article\n\nRecovered paragraph.",
            metadata: { url: EXPECTED_WSJ_URL, title: "Fallback Title" },
          },
        });
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    // Fail-closed by default when ALLOW_PAID_EXTRACTION_FALLBACK is not true
    const failClosed = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { FIRECRAWL_API_KEY: "fc-test-key" },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(failClosed.status, "failed");
    assert.equal(firecrawlCalls, 0);

    // Enabled paid fallback triggers Firecrawl ONCE
    const fallbackOk = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { FIRECRAWL_API_KEY: "fc-test-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(fallbackOk.status, "resolved");
    assert.equal(fallbackOk.resolvedUrl, EXPECTED_WSJ_URL);
    assert.equal(fallbackOk.provider, "firecrawl_fallback");
    assert.equal(fallbackOk.creditsUsed, 1);
    assert.equal(firecrawlCalls, 1);
    assert.ok(fallbackOk.firecrawlScrapeData?.markdown?.includes("Recovered paragraph"));

    // Cost kill switch is a hard fail-closed gate even when paid fallback is explicitly enabled.
    const killSwitchBlocked = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      {
        FIRECRAWL_API_KEY: "fc-test-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
        COST_KILL_SWITCH: "true",
      },
      { waitUntil() {} },
      { fetchFn: mockFetch }
    );
    assert.equal(killSwitchBlocked.status, "failed");
    assert.equal(killSwitchBlocked.creditsUsed, 0);
    assert.equal(firecrawlCalls, 1, "cost kill switch must prevent a second paid Firecrawl scrape");
  });

  it("a transient wrapper outage can recover after expiry without duplicate paid work", async t => {
    let now = Date.now();
    t.mock.method(Date, "now", () => now);
    for (const code of [429, 500, 502, 503, 504]) {
      for (const enabled of [false, true]) {
        for (const stop of [false, true]) {
          let healthy = false;
          const calls = [];
          const bucket = createMemoryR2Bucket();
          const fetchFn = async target => {
            calls.push(String(target));
            if (String(target) === APPLE_NEWS_WSJ_URL) {
              return healthy
                ? new Response(APPLE_NEWS_WSJ_FIXTURE, { headers: { "Content-Type": "text/html" } })
                : new Response("temporarily unavailable", { status: code });
            }
            return Response.json({ success: true, data: {
              markdown: "Recovered article.", metadata: { url: EXPECTED_WSJ_URL },
            } });
          };
          const env = { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "test-only",
            ALLOW_PAID_EXTRACTION_FALLBACK: String(enabled), COST_KILL_SWITCH: String(stop) };
          const resolve = () => resolveCanonicalUrl(APPLE_NEWS_WSJ_URL, env, undefined, { fetchFn });
          const first = await resolve();
          const paid = enabled && !stop;
          assert.equal(first.status, paid ? "resolved" : "failed");
          assert.equal(first.creditsUsed, paid ? 1 : 0);
          assert.deepEqual(calls, [APPLE_NEWS_WSJ_URL, ...(paid ? ["https://api.firecrawl.dev/v2/scrape"] : [])]);
          if (paid) {
            assert.equal(first.resolvedUrl, EXPECTED_WSJ_URL);
          } else {
            healthy = true;
            now += URL_RESOLVER_NEGATIVE_CACHE_TTL_MS - 1;
            const delayed = await resolve();
            assert.equal(delayed.status, "failed");
            assert.equal(delayed.cacheHit, true);
            assert.deepEqual(calls, [APPLE_NEWS_WSJ_URL]);
            now++;
            const retry = await resolve();
            assert.equal(retry.resolvedUrl, EXPECTED_WSJ_URL);
            assert.equal(retry.creditsUsed, 0);
            assert.deepEqual(calls, [APPLE_NEWS_WSJ_URL, APPLE_NEWS_WSJ_URL]);
          }
        }
      }
    }
  });

  it("does not start or overrun the paid wrapper scrape after the resolver deadline is exhausted", async () => {
    let firecrawlCalls = 0;
    const delayedFailureFetch = async (input) => {
      const target = typeof input === "string" ? input : input.toString();
      if (target === APPLE_NEWS_WSJ_URL) {
        await new Promise((resolve) => setTimeout(resolve, 250));
        return new Response("Temporarily Unavailable", { status: 503 });
      }
      if (target === "https://api.firecrawl.dev/v2/scrape") {
        firecrawlCalls += 1;
        return Response.json({ success: true, data: { markdown: "late", metadata: {} } });
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    const noTimeLeft = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { FIRECRAWL_API_KEY: "fc-test-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" },
      { waitUntil() {} },
      { fetchFn: delayedFailureFetch, totalTimeoutMs: 300 }
    );
    assert.equal(noTimeLeft.status, "failed");
    assert.equal(noTimeLeft.fallbackReason, "resolver_timeout");
    assert.equal(noTimeLeft.creditsUsed, 0);
    assert.equal(firecrawlCalls, 0, "paid fallback must not start when the total resolver deadline has effectively expired");

    const hangingFirecrawlFetch = async (input, init) => {
      const target = typeof input === "string" ? input : input.toString();
      if (target === APPLE_NEWS_WSJ_URL) {
        await new Promise((resolve) => setTimeout(resolve, 250));
        return new Response("Temporarily Unavailable", { status: 503 });
      }
      if (target === "https://api.firecrawl.dev/v2/scrape") {
        firecrawlCalls += 1;
        return await new Promise((resolve, reject) => {
          init?.signal?.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true });
        });
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    const started = Date.now();
    const bounded = await resolveCanonicalUrl(
      APPLE_NEWS_WSJ_URL,
      { FIRECRAWL_API_KEY: "fc-test-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" },
      { waitUntil() {} },
      { fetchFn: hangingFirecrawlFetch, totalTimeoutMs: 600 }
    );
    assert.equal(bounded.status, "failed");
    assert.equal(bounded.creditsUsed, 1);
    assert.equal(firecrawlCalls, 1);
    assert.ok(Date.now() - started < 1_500, "paid wrapper scrape must inherit the remaining resolver deadline rather than its own 18s timeout");
  });

  it("never falls through to a paid wrapper scrape when adapter resolution exhausts its deadline", async () => {
    const firecrawlUrl = "https://api.firecrawl.dev/v2/scrape";
    const originalFetch = globalThis.fetch;
    const originalNow = Date.now;
    let simulatedNow = originalNow();
    let firecrawlCalls = 0;
    Date.now = () => simulatedNow;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === APPLE_NEWS_WSJ_URL) {
        simulatedNow += 12_100;
        return new Response("Temporarily Unavailable", { status: 503 });
      }
      if (target === firecrawlUrl) {
        firecrawlCalls += 1;
        return Response.json({
          success: true,
          data: {
            markdown: "Opening story… Learn more about Apple News.",
            metadata: { title: "Apple News Interstitial" },
          },
        });
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    try {
      const req = new Request("https://api.getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: APPLE_NEWS_WSJ_URL, context: "import" }),
      });
      const resp = await handleWebExtract(req, {
        FIRECRAWL_API_KEY: "fc-test-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
      }, { waitUntil() {} });
      const data = await resp.json();
      assert.equal(resp.status, 502, "deadline-exhausted wrapper resolution is transient and must not become stored empty content");
      assert.equal(data.code, "URL_RESOLUTION_FAILED");
      assert.equal(firecrawlCalls, 0, "extraction must not restart a paid wrapper scrape after resolver deadline exhaustion");
    } finally {
      globalThis.fetch = originalFetch;
      Date.now = originalNow;
    }
  });

  it("marks Apple News interstitial with no external URL as unresolved/fetch_failed and NEVER ingests interstitial text", async () => {
    const exclusiveUrl = "https://apple.news/AappleNewsExclusiveNoExternal";
    const exclusiveHtml = `<!doctype html><html><head>
      <title>Exclusive Apple News Story</title>
      <meta name="Author" content="Apple News" />
    </head><body>
      <div class="inner-content has-icon">
        <img class="app-icon" src="/images/Appicon_v6.png" alt="Apple News" />
        <h1>Opening story…</h1>
        <p><a class="more" href="https://www.apple.com/news/">Learn more about Apple News</a></p>
      </div>
    </body></html>`;

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input.toString();
      if (target === exclusiveUrl) {
        return new Response(exclusiveHtml, { status: 200, headers: { "Content-Type": "text/html" } });
      }
      throw new Error(`Unexpected URL: ${target}`);
    };

    try {
      const req = new Request("https://api.getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: exclusiveUrl, context: "import" }),
      });
      const resp = await handleWebExtract(req, {}, { waitUntil() {} });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.access_state, "fetch_failed");
      assert.deepEqual(data.blocks, []);
      assert.equal(data.hero_image_url, null);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Content Quality Gate rejects raw Apple News interstitial HTML, flags paid/preview truncation, and preserves legitimate short articles", async () => {
    // 1. Raw Apple News interstitial passed directly to extractArticleFromHtml
    const rejected = await extractArticleFromHtml(APPLE_NEWS_WSJ_FIXTURE, APPLE_NEWS_WSJ_URL);
    assert.equal(rejected.access_state, "fetch_failed");
    assert.equal(rejected.fallback_reason, "apple_news_interstitial");
    assert.deepEqual(rejected.blocks, []);

    // 2. Paid preview article with declared wordCount=1151 and only 2 preview paragraphs
    const paidPreviewHtml = `<!doctype html><html><head>
      <title>Paid Preview Story</title>
      <meta name="article.access" content="paid" />
      <meta name="article.template" content="preview" />
      <script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false,"wordCount":1151}</script>
    </head><body><article>
      <h1>Paid Preview Story</h1>
      <p>The first lead paragraph introduces the shift in enterprise AI model adoption across startups and cloud providers.</p>
      <p>The second lead paragraph summarizes early benchmark trends before the subscriber paywall begins.</p>
    </article></body></html>`;
    const previewRes = await extractArticleFromHtml(
      paidPreviewHtml,
      "https://paid-paper.example.org/story"
    );
    assert.equal(previewRes.access_state, "paywall_preview");
    assert.equal(previewRes.fallback_reason, "metadata_preview_truncated");

    // 3. Legitimate short open-web article (no paywall metadata) stays public_full
    const shortNoteHtml = `<!doctype html><html><head>
      <title>A Brief Note on Caching</title>
      <meta name="author" content="Jane Doe" />
    </head><body><article>
      <h1>A Brief Note on Caching</h1>
      <p>Negative caching prevents repeated upstream failures from cascading into retry storms or unnecessary billing.</p>
      <p>Keep negative TTLs short so transient outages recover automatically without manual intervention.</p>
    </article></body></html>`;
    const shortRes = await extractArticleFromHtml(shortNoteHtml, "https://blog.example.org/short-note");
    assert.equal(shortRes.access_state, "public_full");
    assert.ok(shortRes.blocks.length >= 2);
  });

  it("Direct paywalled WSJ fallback strips opaque trailing slug hash and never injects boilerplate summary text", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response("DataDome Challenge", {
        status: 401,
        headers: { "Content-Type": "text/html", "x-datadome": "protected" },
      });
    try {
      const req = new Request("https://api.getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://www.wsj.com/tech/ai/openai-anthropic-china-ai-model-competition-7ae7665b",
          context: "import",
        }),
      });
      const resp = await handleWebExtract(req, {}, { waitUntil() {} });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.access_state, "paywall_direct");
      assert.equal(data.domain, "wsj.com");
      assert.equal(data.site_name, "The Wall Street Journal");
      assert.ok(!/7ae7665b/i.test(data.title), `Unexpected opaque hash in title: ${data.title}`);
      assert.equal(data.summary, "");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
