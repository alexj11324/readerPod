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
});
