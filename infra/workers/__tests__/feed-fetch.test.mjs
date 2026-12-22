import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  FEED_FETCH_CONTRACT_VERSION,
  handleFeedFetch,
  resolveSafeRequestId,
  withRequestIdHeader,
} from "../feed-fetch.ts";
import { FEED_PARSER_VERSION, classifyBodyCompleteness } from "../feed-parser.ts";
import { handleWebExtract } from "../extract.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.join(__dirname, "fixtures");

describe("Edge Canonical Feed Fetcher (POST /v1/feeds/fetch) & sspai.com Golden Fixtures (#49, #30)", () => {
  it("parses real live-captured sspai.com/feed RSS fixture as summary_only with 10 entries & 7 authors", async () => {
    const sspaiXml = fs.readFileSync(path.join(FIXTURES_DIR, "sspai-feed.xml"), "utf8");
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      assert.equal(target, "https://sspai.com/feed");
      return new Response(sspaiXml, {
        status: 200,
        headers: {
          "Content-Type": "application/xml; charset=UTF-8",
          ETag: '"sspai-v1"',
        },
      });
    };

    try {
      const req = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Request-Id": "req-sspai-test-001",
        },
        body: JSON.stringify({ url: "https://sspai.com/feed", max_entries: 15 }),
      });
      const resp = await handleFeedFetch(req, {});
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("X-Request-Id"), "req-sspai-test-001");

      const data = await resp.json();
      assert.equal(data.contract_version, FEED_FETCH_CONTRACT_VERSION);
      assert.equal(data.status, "ok");
      assert.equal(data.not_modified, false);
      assert.equal(data.parser_version, FEED_PARSER_VERSION);
      assert.equal(data.format, "rss");
      assert.equal(data.title, "少数派");
      assert.equal(data.resolved_feed_url, "https://sspai.com/feed");
      assert.equal(data.etag, '"sspai-v1"');
      assert.equal(data.request_id, "req-sspai-test-001");
      assert.equal(data.entries.length, 10);
      assert.ok(data.distinct_authors.length >= 6);

      // Every sspai.com/feed entry is truncated summary_only — NEVER marked full!
      for (const entry of data.entries) {
        assert.equal(entry.has_full_content, false);
        assert.equal(entry.body_completeness, "summary_only");
        assert.equal(entry.content_version, 1);
      }

      const appleAtWork = data.entries.find((e) => e.canonical_url === "https://sspai.com/post/120244");
      assert.ok(appleAtWork, "Expected Apple at Work post https://sspai.com/post/120244 in sspai feed");
      assert.equal(appleAtWork.primary_author, "waychane");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("extracts real live-captured sspai.com/post/120244 HTML retaining full prose and 6 inline cdnfile.sspai.com images", async () => {
    const sspaiHtml = fs.readFileSync(path.join(FIXTURES_DIR, "sspai-apple-at-work.html"), "utf8");
    const req = new Request("https://api.getreaderpod.app/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        url: "https://sspai.com/post/120244",
        html: sspaiHtml,
      }),
    });
    const resp = await handleWebExtract(req, {});
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.access_state, "public_full");
    assert.ok(data.blocks.length >= 20, `Expected >= 20 blocks, got ${data.blocks.length}`);
    assert.ok(data.quality_signals.word_count >= 500, `Expected >= 500 words, got ${data.quality_signals.word_count}`);
    const imageBlocks = data.blocks.filter((b) => b.block_type === "image" && typeof b.media_ref === "string");
    assert.equal(imageBlocks.length, 6, "Expected all 6 inline cdnfile.sspai.com images retained");
    for (const img of imageBlocks) {
      assert.ok(img.media_ref.startsWith("https://cdnfile.sspai.com/"), `Unexpected inline img URL: ${img.media_ref}`);
    }
  });

  it("never classifies truncated content:encoded (查看全文 / Read more / ellipsis) as full", () => {
    const zhTrunc = classifyBodyCompleteness(
      `<p>${"这是少数派文章的预览摘要，长度超过一百二十个字符，但尾部带有截断标记。".repeat(5)}...<a href="https://sspai.com/post/1">查看全文</a></p>`,
      null,
      "短摘要"
    );
    assert.equal(zhTrunc.hasFullContent, false);
    assert.notEqual(zhTrunc.completeness, "full");

    const enTrunc = classifyBodyCompleteness(
      `<p>${"Long summary paragraph that looks substantial in length but is cut off. ".repeat(5)}<a href="https://example.com/a">Read more</a></p>`,
      null,
      "Teaser"
    );
    assert.equal(enTrunc.hasFullContent, false);
    assert.notEqual(enTrunc.completeness, "full");

    const ellipsisTrunc = classifyBodyCompleteness(
      `<p>${"Another preview body ending with unicode ellipsis character. ".repeat(4)}…</p>`,
      null,
      null
    );
    assert.equal(ellipsisTrunc.hasFullContent, false);
    assert.notEqual(ellipsisTrunc.completeness, "full");
  });

  it("supports conditional If-None-Match / If-Modified-Since -> 304 not_modified", async () => {
    const originalFetch = globalThis.fetch;
    let seenIfNoneMatch = null;
    let seenIfModifiedSince = null;
    globalThis.fetch = async (_input, init) => {
      const h = new Headers(init?.headers);
      seenIfNoneMatch = h.get("If-None-Match");
      seenIfModifiedSince = h.get("If-Modified-Since");
      return new Response(null, {
        status: 304,
        headers: { ETag: '"etag-99"' },
      });
    };
    try {
      const req = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://example.org/feed.xml",
          etag: '"etag-99"',
          last_modified: "Wed, 09 Dec 2026 10:00:00 GMT",
        }),
      });
      const resp = await handleFeedFetch(req, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.status, "not_modified");
      assert.equal(data.not_modified, true);
      assert.equal(data.upstream_status, 304);
      assert.equal(data.etag, '"etag-99"');
      assert.equal(seenIfNoneMatch, '"etag-99"');
      assert.equal(seenIfModifiedSince, "Wed, 09 Dec 2026 10:00:00 GMT");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("discovers alternate feed URL from website HTML (e.g. sspai.com -> sspai.com/feed)", async () => {
    const sspaiXml = fs.readFileSync(path.join(FIXTURES_DIR, "sspai-feed.xml"), "utf8");
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === "https://sspai.com/") {
        return new Response(
          `<!doctype html><html><head><title>少数派</title></head><body><a href="https://sspai.com/feed">RSS</a></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
        );
      }
      if (target === "https://sspai.com/feed") {
        return new Response(sspaiXml, {
          status: 200,
          headers: { "Content-Type": "application/xml; charset=UTF-8" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      const req = new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "https://sspai.com/", discover: true }),
      });
      const resp = await handleFeedFetch(req, {});
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.resolved_feed_url, "https://sspai.com/feed");
      assert.equal(data.entries.length, 10);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("classifies 403, 404, 429 (with Retry-After), 503, timeout, parse_failed, and SSRF distinctly", async () => {
    const originalFetch = globalThis.fetch;
    try {
      // SSRF blocked without network call
      const ssrfResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "http://127.0.0.1:8080/feed" }),
        }),
        {}
      );
      assert.equal(ssrfResp.status, 422);
      assert.equal((await ssrfResp.json()).error_category, "unsafe_url");

      const cases = [
        { status: 403, expectedCat: "http_403", expectedHttp: 502 },
        { status: 404, expectedCat: "http_404", expectedHttp: 502 },
        { status: 429, expectedCat: "http_429", expectedHttp: 429, headers: { "Retry-After": "45" } },
        { status: 503, expectedCat: "http_5xx", expectedHttp: 502 },
      ];
      for (const tc of cases) {
        globalThis.fetch = async () => new Response("err", { status: tc.status, headers: tc.headers });
        const resp = await handleFeedFetch(
          new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ url: "https://example.org/feed.xml" }),
          }),
          {}
        );
        assert.equal(resp.status, tc.expectedHttp);
        const body = await resp.json();
        assert.equal(body.error_category, tc.expectedCat);
        assert.equal(body.upstream_status, tc.status);
        if (tc.status === 429) {
          assert.equal(body.retry_after_seconds, 45);
          assert.equal(resp.headers.get("Retry-After"), "45");
        }
      }

      // Timeout -> 504 + error_category=timeout
      globalThis.fetch = async () => {
        const err = new Error("The operation was aborted");
        err.name = "AbortError";
        throw err;
      };
      const timeoutResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://slow.example.org/feed.xml" }),
        }),
        {}
      );
      assert.equal(timeoutResp.status, 504);
      assert.equal((await timeoutResp.json()).error_category, "timeout");

      // Malformed non-HTML body -> 422 parse_failed
      globalThis.fetch = async () =>
        new Response("<<<broken-xml>>>", {
          status: 200,
          headers: { "Content-Type": "application/xml" },
        });
      const badResp = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://broken.example.org/feed.xml" }),
        }),
        {}
      );
      assert.equal(badResp.status, 422);
      assert.equal((await badResp.json()).error_category, "parse_failed");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("sanitizes X-Request-Id strictly (accepts safe opaque IDs, replaces URLs/JWTs/PII)", () => {
    const safeReq = new Request("https://api.getreaderpod.app/health", {
      headers: { "X-Request-Id": "op_12345678-abcd-ef01" },
    });
    assert.equal(resolveSafeRequestId(safeReq), "op_12345678-abcd-ef01");

    const unsafeUrlReq = new Request("https://api.getreaderpod.app/health", {
      headers: { "X-Request-Id": "https://evil.com/secret?token=123" },
    });
    const replaced1 = resolveSafeRequestId(unsafeUrlReq);
    assert.notEqual(replaced1, "https://evil.com/secret?token=123");
    assert.match(replaced1, /^[0-9a-f-]{36}$/i);

    const jwtReq = new Request("https://api.getreaderpod.app/health", {
      headers: { "X-Request-Id": "eyJhbGciOiJIUzI1NiJ9.payload.sig" },
    });
    assert.match(resolveSafeRequestId(jwtReq), /^[0-9a-f-]{36}$/i);

    const wrapped = withRequestIdHeader(Response.json({ ok: true }), "req-abc-12345");
    assert.equal(wrapped.headers.get("X-Request-Id"), "req-abc-12345");
    assert.strictEqual(withRequestIdHeader(wrapped, "req-different-999"), wrapped);
  });

  it("emits non-blocking privacy-safe edge_feed_fetch_failed telemetry via ctx.waitUntil with zero PII/URL leakage and respects missing token opt-out", async () => {
    const originalFetch = globalThis.fetch;
    const posthogRequests = [];
    let releasePostHogFetch = null;

    const createCtx = () => {
      const pending = [];
      return {
        pending,
        waitUntil(promise) {
          pending.push(Promise.resolve(promise));
        },
        async flush() {
          await Promise.all(pending);
        },
      };
    };

    try {
      // 1. Non-blocking waitUntil + zero PII/raw URL leakage on HTTP 503 failure
      let posthogFinishedBeforeResponse = false;
      globalThis.fetch = async (input, init) => {
        const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (target.includes("posthog.com/capture")) {
          const payload = JSON.parse(String(init?.body || "{}"));
          posthogRequests.push(payload);
          await new Promise((resolve) => {
            releasePostHogFetch = () => {
              posthogFinishedBeforeResponse = true;
              resolve();
            };
          });
          return new Response(JSON.stringify({ status: 1 }), { status: 200 });
        }
        return new Response("upstream down", { status: 503 });
      };

      const ctx1 = createCtx();
      const privateFeedUrl = "https://private-newsletter.example.org/secret/feed.xml?token=secret_feed_tok&email=alice@example.com";
      const resp503 = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "X-Request-Id": "req-feed-fail-503",
          },
          body: JSON.stringify({ url: privateFeedUrl }),
        }),
        { POSTHOG_PROJECT_TOKEN: "phc_test_project_token" },
        ctx1
      );

      // Response MUST return before PostHog capture finishes (strictly non-blocking via ctx.waitUntil)
      assert.equal(resp503.status, 502);
      assert.equal(posthogFinishedBeforeResponse, false);
      assert.equal(ctx1.pending.length, 1);

      releasePostHogFetch?.();
      await ctx1.flush();

      assert.equal(posthogRequests.length, 1);
      const evt503 = posthogRequests[0];
      assert.equal(evt503.event, "edge_feed_fetch_failed");
      assert.equal(evt503.distinct_id, "readerpod-edge-worker");
      assert.equal(evt503.properties.error_code, "http_5xx");
      assert.equal(evt503.properties.is_rsshub, false);
      assert.equal(evt503.properties.upstream_status, 503);
      assert.equal(evt503.properties.http_status, 502);
      assert.equal(evt503.properties.request_id, "req-feed-fail-503");
      assert.equal(typeof evt503.properties.duration_ms, "number");
      assert.ok(evt503.properties.duration_ms >= 0);

      // Strict privacy guard: zero raw feed URLs, private hostnames, tokens, or emails in serialized payload
      const serialized = JSON.stringify(evt503);
      assert.ok(!serialized.includes("private-newsletter.example.org"), "Must not leak private feed host");
      assert.ok(!serialized.includes("secret_feed_tok"), "Must not leak query token");
      assert.ok(!serialized.includes("alice@example.com"), "Must not leak email PII");
      assert.ok(!serialized.includes("/secret/feed.xml"), "Must not leak private feed path");

      // 2. Timeout failure emits error_code=timeout + upstream_status=null; PostHog network failure never breaks response
      globalThis.fetch = async (input, init) => {
        const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (target.includes("posthog.com/capture")) {
          posthogRequests.push(JSON.parse(String(init?.body || "{}")));
          throw new Error("PostHog unreachable");
        }
        const err = new Error("The operation was aborted");
        err.name = "AbortError";
        throw err;
      };

      const ctx2 = createCtx();
      const respTimeout = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Request-Id": "req-feed-timeout-1" },
          body: JSON.stringify({ url: "https://slow.example.org/rss.xml" }),
        }),
        { POSTHOG_PROJECT_TOKEN: "phc_test_project_token" },
        ctx2
      );
      await ctx2.flush();
      assert.equal(respTimeout.status, 504);
      assert.equal(posthogRequests.length, 2);
      assert.equal(posthogRequests[1].event, "edge_feed_fetch_failed");
      assert.equal(posthogRequests[1].properties.error_code, "timeout");
      assert.equal(posthogRequests[1].properties.is_rsshub, false);
      assert.equal(posthogRequests[1].properties.upstream_status, null);

      // 3. Opt-out / unset POSTHOG_PROJECT_TOKEN emits zero PostHog requests and schedules no waitUntil task
      const ctx3 = createCtx();
      const respNoToken = await handleFeedFetch(
        new Request("https://api.getreaderpod.app/v1/feeds/fetch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://slow.example.org/rss.xml" }),
        }),
        { POSTHOG_PROJECT_TOKEN: "   " },
        ctx3
      );
      await ctx3.flush();
      assert.equal(respNoToken.status, 504);
      assert.equal(ctx3.pending.length, 0);
      assert.equal(posthogRequests.length, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
