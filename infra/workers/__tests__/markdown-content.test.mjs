import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  computeCanonicalBlockLocator,
  convertLegacyBlocksToMarkdown,
  htmlToCanonicalMarkdown,
  isDirectMarkdownResponse,
  MARKDOWN_V1_CONTENT_FORMAT,
  parseMarkdownToCanonicalDocument,
  sha256HexSync,
  verifyMarkdownMarkerIntegrity,
} from "../markdown-content.ts";
import {
  extractArticleFromHtml,
  extractXPostOrArticleViaFxTwitter,
  fetchCfBrowserRunFallback,
  handleWebExtract,
} from "../extract.ts";
import { formatMarkdownToContentBlocks } from "../apify.ts";
import worker, {
  buildFolioMarkdownContext,
  computeTranslationCacheKeys,
  handleLiveBlockTranslation,
  handleLiveBlockTranslationStream,
  handleLiveCoReaderAsk,
  isTranslationQualityValid,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import {
  buildBlockTranslationSystemInstruction,
  buildBlockTranslationUserPrompt,
  NO_TRANSLATION_NEEDED_SENTINEL,
} from "../prompts/translation.ts";
import { normalizeCacheText, sha256Hex } from "../r2-cache.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.join(__dirname, "fixtures");
const REPO_ROOT = path.resolve(__dirname, "../../..");

function makeOpenAICompatibleJsonResponse(payload) {
  return Response.json({
    id: "chatcmpl-markdown-test",
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model: "google-vertex-ai/google/gemini-3.8-flash",
    choices: [
      {
        index: 0,
        message: { role: "assistant", content: JSON.stringify(payload) },
        finish_reason: "stop",
      },
    ],
    usage: { prompt_tokens: 64, completion_tokens: 32, total_tokens: 96 },
  });
}

function createInMemoryR2Bucket() {
  const store = new Map();
  const deletedKeys = [];
  return {
    store,
    deletedKeys,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        size: entry.bytes.byteLength,
        body: null,
        httpMetadata: entry.httpMetadata,
        async text() {
          return new TextDecoder().decode(entry.bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder().decode(entry.bytes));
        },
        async arrayBuffer() {
          return entry.bytes.buffer.slice(entry.bytes.byteOffset, entry.bytes.byteOffset + entry.bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      const bytes =
        typeof value === "string"
          ? new TextEncoder().encode(value)
          : value instanceof Uint8Array
            ? value
            : new Uint8Array(value);
      store.set(key, { bytes, httpMetadata: options?.httpMetadata || {} });
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) {
        deletedKeys.push(k);
        store.delete(k);
      }
    },
  };
}

describe("P0 Markdown-First Content Migration (markdown_v1 conformance, extraction, translation & Folio)", () => {
  it("passes 100% byte-for-byte conformance on all cases in evals/markdown-v1-conformance.json with zero duplicated prose in sidecar", () => {
    const conformancePath = path.join(REPO_ROOT, "evals", "markdown-v1-conformance.json");
    const spec = JSON.parse(fs.readFileSync(conformancePath, "utf8"));
    assert.equal(spec.schema_version, 1);
    assert.equal(spec.content_format, "markdown_v1");
    assert.ok(Array.isArray(spec.cases) && spec.cases.length >= 6);

    for (const testCase of spec.cases) {
      const parsed = parseMarkdownToCanonicalDocument(testCase.markdown_body, testCase.sidecar ?? null);
      assert.equal(parsed.schema_version, 1, `${testCase.id}: schema_version`);
      assert.equal(parsed.content_format, "markdown_v1", `${testCase.id}: content_format`);
      assert.equal(parsed.dialect, "gfm+math+footnotes+controlled-html", `${testCase.id}: dialect`);
      assert.equal(parsed.offset_encoding, "utf16", `${testCase.id}: offset_encoding`);
      assert.equal(parsed.content_sha256, sha256HexSync(testCase.markdown_body), `${testCase.id}: content_sha256`);

      if (testCase.sidecar?.content_sha256) {
        assert.equal(parsed.content_sha256, testCase.sidecar.content_sha256, `${testCase.id}: sidecar sha256 match`);
      }

      assert.equal(
        parsed.blocks.length,
        testCase.expected_blocks.length,
        `${testCase.id}: expected ${testCase.expected_blocks.length} blocks, got ${parsed.blocks.length}`
      );

      for (let i = 0; i < testCase.expected_blocks.length; i += 1) {
        const exp = testCase.expected_blocks[i];
        const got = parsed.blocks[i];
        assert.equal(got.position, exp.position, `${testCase.id}[${i}]: position`);
        assert.equal(got.block_type, exp.block_type, `${testCase.id}[${i}]: block_type`);
        assert.equal(got.level, exp.level, `${testCase.id}[${i}]: level`);
        assert.equal(got.plain_text, exp.plain_text, `${testCase.id}[${i}]: plain_text`);
        if (Object.prototype.hasOwnProperty.call(exp, "media_ref")) {
          assert.equal(got.media_ref, exp.media_ref, `${testCase.id}[${i}]: media_ref`);
        }
        assert.equal(got.locator_id, exp.locator_id, `${testCase.id}[${i}]: locator_id`);
        assert.deepEqual(got.rich_spans, exp.rich_spans, `${testCase.id}[${i}]: rich_spans`);
      }

      // Guarantee NO duplicated plain_text is stored in sidecar
      for (const sb of parsed.sidecar.blocks) {
        assert.equal(
          Object.prototype.hasOwnProperty.call(sb, "plain_text"),
          false,
          `${testCase.id}: sidecar block must not store plain_text`
        );
      }
    }
  });

  it("sha256HexSync matches WebCrypto crypto.subtle.digest byte-for-byte across ASCII, CJK, emoji, empty, and 25KB payloads", async () => {
    const samples = [
      "",
      "Designing Calm Readers",
      "中文排版 🚀 核心原则与 cafe\u0301 的 说明。",
      "مرحبا بالعالم في قارئ النصوص",
      "A".repeat(25_000),
    ];
    for (const s of samples) {
      const asyncHash = await sha256Hex(s);
      const syncHash = sha256HexSync(s);
      assert.equal(syncHash, asyncHash, `SHA-256 mismatch on sample length=${s.length}`);
    }
  });

  it("handles expanded Markdown edge cases: 3-level lists, aligned GFM tables, standalone $$ math, footnotes, relative URLs, duplicates, emoji/combining/RTL, XSS, and 25KB docs", () => {
    const md = [
      "## Section with [relative link](/docs/spec) and **bold *nested***",
      "",
      "1. Level one item with `code`",
      "   - Level two item",
      "     - Level three item",
      "",
      "| Left | Center | Right |",
      "| :--- | :---: | ---: |",
      "| A | B | C |",
      "| D | E | F |",
      "",
      "$$",
      "\\int_0^1 x^2 \\, dx = \\frac{1}{3}",
      "$$",
      "",
      "Claim with footnote[^1].",
      "",
      "[^1]: Supporting citation with *emphasis*.",
      "",
      "Duplicate paragraph.",
      "",
      "Duplicate paragraph.",
      "",
      "![Relative figure](/assets/diagram.png)",
      "",
      "<script>alert('xss')</script>Safe prose with [bad1](javascript:alert(1)) and [bad2](data:text/html,boom) and [mail](mailto:hi@example.org).",
      "",
      "![bad img](javascript:alert(1))",
      "",
      "![bad data](data:image/svg+xml,<svg/>)",
      "",
      "שלום **עולם** 🚀 e\u0301 [קישור](https://example.org/rtl)",
    ].join("\n");

    const doc = parseMarkdownToCanonicalDocument(md, null, { baseUrl: "https://readerpod.example/blog/post" });

    // Relative link resolved cleanly
    assert.equal(doc.blocks[0].block_type, "heading");
    assert.equal(doc.blocks[0].level, 2);
    assert.ok(doc.blocks[0].rich_spans.some((s) => s.kind === "link" && s.href === "https://readerpod.example/docs/spec"));
    assert.ok(doc.blocks[0].rich_spans.some((s) => s.kind === "bold"));
    assert.ok(doc.blocks[0].rich_spans.some((s) => s.kind === "italic"));

    // 3-level nested lists
    const listItems = doc.blocks.filter((b) => b.block_type === "list_item");
    assert.deepEqual(
      listItems.map((b) => b.level),
      [1, 2, 3]
    );

    // Aligned GFM table
    const tableBlock = doc.blocks.find((b) => b.block_type === "table");
    assert.ok(tableBlock);
    assert.equal(tableBlock.plain_text, "Left | Center | Right\nA | B | C\nD | E | F");
    assert.deepEqual(tableBlock.media_meta?.alignments, ["left", "center", "right"]);

    // Standalone $$...$$ formula
    const formulaBlock = doc.blocks.find((b) => b.block_type === "formula");
    assert.ok(formulaBlock);
    assert.equal(formulaBlock.plain_text, "\\int_0^1 x^2 \\, dx = \\frac{1}{3}");

    // Footnote preserved with inline emphasis
    const fnDef = doc.blocks.find((b) => b.plain_text.startsWith("[^1]:"));
    assert.ok(fnDef);
    assert.ok(fnDef.rich_spans.some((s) => s.kind === "italic"));

    // Duplicate paragraphs have distinct positions and distinct locators
    const dups = doc.blocks.filter((b) => b.plain_text === "Duplicate paragraph.");
    assert.equal(dups.length, 2);
    assert.notEqual(dups[0].locator_id, dups[1].locator_id);

    // Relative image resolved; malicious javascript:/data: images dropped completely
    const imgs = doc.blocks.filter((b) => b.block_type === "image");
    assert.equal(imgs.length, 1);
    assert.equal(imgs[0].media_ref, "https://readerpod.example/assets/diagram.png");

    // XSS links stripped from rich_spans while mailto: is preserved
    const xssPara = doc.blocks.find((b) => b.plain_text.includes("Safe prose"));
    assert.ok(xssPara);
    const allowedLinkProtocols = new Set(["http:", "https:", "mailto:"]);
    assert.equal(
      xssPara.rich_spans.every(
        (s) =>
          s.kind !== "link" ||
          (typeof s.href === "string" && allowedLinkProtocols.has(new URL(s.href).protocol))
      ),
      true
    );
    assert.ok(xssPara.rich_spans.some((s) => s.kind === "link" && s.href === "mailto:hi@example.org"));

    // RTL + surrogate pair + combining mark UTF-16 slice verification
    const rtlBlock = doc.blocks[doc.blocks.length - 1];
    for (const sp of rtlBlock.rich_spans) {
      const sliced = rtlBlock.plain_text.slice(sp.start, sp.end);
      if (sp.kind === "bold") assert.equal(sliced, "עולם");
      if (sp.kind === "link") assert.equal(sliced, "קישור");
    }

    // Ultra-long 25KB+ document parses fast and maps UTF-16 offsets cleanly
    const bigSections = Array.from(
      { length: 150 },
      (_, idx) =>
        `## Chapter ${idx + 1}\n\nParagraph ${idx + 1} explores **distributed systems**, \`edge caches\`, and [canonical formats](https://example.org/ch/${idx + 1}) with repeatable precision across multilingual surfaces.`
    ).join("\n\n");
    assert.ok(bigSections.length > 25_000, `Expected >25KB doc, got ${bigSections.length}`);
    const t0 = performance.now();
    const bigDoc = parseMarkdownToCanonicalDocument(bigSections);
    const elapsedMs = performance.now() - t0;
    assert.equal(bigDoc.blocks.length, 300);
    assert.ok(elapsedMs < 200, `Expected 25KB parse < 200ms, got ${elapsedMs.toFixed(2)}ms`);
    assert.ok(
      bigDoc.markdown_body.slice(bigDoc.blocks[0].md_start, bigDoc.blocks[0].md_end).includes("Chapter 1")
    );
  });

  it("supports direct text/markdown origin responses in a single fetch, rejects spoofed HTML, and caches under cache/extract/v6/", async () => {
    assert.equal(isDirectMarkdownResponse("text/markdown; charset=utf-8", "# Title\n\nBody text."), true);
    assert.equal(isDirectMarkdownResponse("text/x-markdown", "Body text."), true);
    assert.equal(isDirectMarkdownResponse("text/markdown", "<!doctype html><html><body>Hi</body></html>"), false);
    assert.equal(isDirectMarkdownResponse("text/html", "# Title\n\nBody text."), false);

    const bucket = createInMemoryR2Bucket();
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    const mdBody = [
      "---",
      'title: "Cloudflare Markdown for Agents"',
      'author: "Alex Rivera"',
      'date: "2026-12-08T10:00:00Z"',
      "---",
      "",
      "# Cloudflare Markdown for Agents",
      "",
      "Serving **canonical Markdown** natively eliminates redundant HTML boilerplate and preserves [structured links](https://example.org/md).",
      "",
      "```ts",
      "export const format = 'markdown_v1';",
      "```",
      "",
      "Long-form essays and technical specifications arrive cleanly in a single edge fetch with zero DOM scraping overhead.",
      "",
      "Readers retain exact inline emphasis, code blocks, and tables across iOS, Django, and Cloudflare Workers.",
    ].join("\n");

    globalThis.fetch = async (input) => {
      fetchCalls += 1;
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === "https://docs.example.org/guides/markdown-first.md") {
        return new Response(mdBody, {
          status: 200,
          headers: { "Content-Type": "text/markdown; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    try {
      const makeReq = () =>
        new Request("https://api.readerpod.app/v1/extract", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://docs.example.org/guides/markdown-first.md" }),
        });

      const resp1 = await handleWebExtract(makeReq(), { CONTENT_BUCKET: bucket });
      assert.equal(resp1.status, 200);
      assert.equal(resp1.headers.get("X-ReaderPod-Cache"), "MISS");
      assert.equal(fetchCalls, 1);

      const data1 = await resp1.json();
      assert.equal(data1.extractor_provider, "direct_markdown");
      assert.equal(data1.content_format, MARKDOWN_V1_CONTENT_FORMAT);
      assert.equal(data1.title, "Cloudflare Markdown for Agents");
      assert.deepEqual(data1.authors, ["Alex Rivera"]);
      assert.ok(typeof data1.markdown_body === "string" && data1.markdown_body.includes("**canonical Markdown**"));
      assert.equal(data1.content_sha256, sha256HexSync(data1.markdown_body));
      assert.equal(data1.sidecar.content_format, "markdown_v1");
      assert.ok(data1.blocks.some((b) => b.block_type === "code" && b.media_meta?.language === "ts"));

      // Verify stored under cache/extract/v6/ (not v5!)
      const cacheKeys = Array.from(bucket.store.keys());
      assert.ok(cacheKeys.some((k) => k.startsWith("cache/extract/v6/")), `Expected v6 key, got: ${cacheKeys}`);
      assert.equal(cacheKeys.some((k) => k.startsWith("cache/extract/v5/")), false);

      // Second call hits v6 R2 cache with 0 additional fetches
      const resp2 = await handleWebExtract(makeReq(), { CONTENT_BUCKET: bucket });
      assert.equal(resp2.status, 200);
      assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
      assert.equal(fetchCalls, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("emits canonical markdown_v1 + sidecar for FxTwitter (video/tweet embeds), WeChat, YouTube fallback, and preserves video fields in Edge Import SSOT", async () => {
    // 1. FxTwitter X Post with photo, video, and quote tweet
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      const parsedTarget = new URL(target);
      if (parsedTarget.hostname === "api.fxtwitter.com") {
        return Response.json({
          tweet: {
            id: "199999999",
            text: "Shipping Markdown-first storage across Edge, Django, and iOS.\n\nZero silent re-anchoring.",
            created_timestamp: 1765200000,
            author: { name: "Alex", screen_name: "alexdev", avatar_url: "https://pbs.twimg.com/avatar.jpg" },
            media: {
              photos: [{ url: "https://pbs.twimg.com/media/chart.jpg", altText: "Benchmark chart" }],
              videos: [{ url: "https://video.twimg.com/demo.mp4", thumbnail_url: "https://pbs.twimg.com/poster.jpg" }],
            },
            quote: {
              id: "188888888",
              text: "Quoted architecture note.",
              author: { name: "Pat", screen_name: "pateng" },
            },
          },
        });
      }
      if (target === "https://aeon.co/videos/roots-weaver") {
        return new Response(fs.readFileSync(path.join(FIXTURES_DIR, "aeon-video.html"), "utf8"), {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const capturedImports = [];
    setClerkJwtVerifierForTests(async token => ({ok:token==="clerk-jwt",sub:"synthetic-import-owner"}));
    setContainerFetchForTests(async (req) => {
      const proof=existingOwnerReceipt(req,"Bearer clerk-jwt");
      if (proof) return proof;
      const path = new URL(req.url).pathname;
      if (path === "/v1/library/imports/existing-readable") {
        assert.equal(req.headers.get("X-ReaderPod-Import-Replay"), "1");
        return new Response(null, { status: 404 });
      }
      assert.equal(path, "/v1/library/imports");
      capturedImports.push(JSON.parse(await req.text()));
      return Response.json({ deduplicated: false, import_job_id: "job-video" }, { status: 201 });
    });

    try {
      const fx = await extractXPostOrArticleViaFxTwitter("https://x.com/alexdev/status/199999999");
      assert.ok(fx);
      assert.equal(fx.content_format, "markdown_v1");
      assert.ok(fx.markdown_body && fx.content_sha256 && fx.sidecar);
      const reparsedFx = parseMarkdownToCanonicalDocument(fx.markdown_body, fx.sidecar);
      assert.equal(reparsedFx.blocks.length, fx.blocks.length);
      assert.ok(reparsedFx.blocks.some((b) => b.block_type === "video" && b.media_ref === "https://video.twimg.com/demo.mp4"));
      assert.ok(reparsedFx.blocks.some((b) => b.block_type === "tweet" && b.media_ref?.includes("188888888")));
      assert.deepEqual(
        reparsedFx.blocks.map((b) => b.locator_id),
        fx.blocks.map((b) => b.locator_id)
      );

      // 2. Import SSOT forwards markdown_v1 fields AND fixes video metadata stripping bug
      const importReq = new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer clerk-jwt",
          "Idempotency-Key": "idem-video-01",
        },
        body: JSON.stringify({ url: "https://aeon.co/videos/roots-weaver", saved_via: "manual" }),
      });
      const importResp = await worker.fetch(
        importReq,
        { WORKER_SHARED_SECRET: "edge-sec" },
        { waitUntil() {} }
      );
      assert.equal(importResp.status, 201);
      const pre = capturedImports[0].preextracted_content;
      assert.equal(pre.content_format, "markdown_v1");
      assert.ok(typeof pre.markdown_body === "string" && pre.markdown_body.length > 50);
      assert.equal(pre.content_sha256, sha256HexSync(pre.markdown_body));
      assert.ok(pre.sidecar && Array.isArray(pre.sidecar.blocks));
      assert.equal(pre.blocks[0].block_type, "video");
      assert.equal(pre.blocks[0].type, "video");
      const embedUrlParsed = new URL(pre.blocks[0].embed_url);
      assert.equal(embedUrlParsed.hostname, "player.vimeo.com");
      assert.equal(embedUrlParsed.pathname, "/video/470078466");
      const videoUrlParsed = new URL(pre.blocks[0].video_url);
      assert.equal(videoUrlParsed.hostname, "player.vimeo.com");
      assert.equal(videoUrlParsed.pathname, "/video/470078466");
      assert.equal(pre.blocks[0].duration_seconds, 750);
      assert.equal(pre.blocks[0].provider, "vimeo");
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }

    // 3. WeChat & YouTube fixtures emit complete markdown_v1 envelopes
    const wechat = await extractArticleFromHtml(
      fs.readFileSync(path.join(FIXTURES_DIR, "wechat-official-account.html"), "utf8"),
      "https://mp.weixin.qq.com/s/test-md"
    );
    assert.equal(wechat.content_format, "markdown_v1");
    assert.ok(wechat.markdown_body && wechat.sidecar);
    assert.equal(wechat.markdown_body.includes("长按识别二维码"), false);

    const yt = await extractArticleFromHtml(
      fs.readFileSync(path.join(FIXTURES_DIR, "youtube-transcript.html"), "utf8"),
      "https://www.youtube.com/watch?v=swift6demo26"
    );
    assert.equal(yt.content_format, "markdown_v1");
    assert.equal(yt.extractor_provider, "dom_readability");
    assert.ok(yt.markdown_body?.includes("OSAllocatedUnfairLock"));
  });

  it("convertLegacyBlocksToMarkdown preserves 100% of historical locator_ids, block types, and video/tweet metadata on round-trip", () => {
    const legacyBlocks = [
      {
        locator_id: "blk_v1_0000_aaaa1111",
        position: 0,
        block_type: "cover",
        level: null,
        plain_text: "Lead editorial photo",
        media_ref: "https://cdn.example.org/cover.jpg",
      },
      {
        locator_id: "blk_v1_0001_bbbb2222",
        position: 1,
        block_type: "video",
        level: null,
        plain_text: "Documentary clip",
        media_ref: "https://cdn.example.org/poster.jpg",
        video_url: "https://player.vimeo.com/video/999",
        embed_url: "https://player.vimeo.com/video/999",
        poster: "https://cdn.example.org/poster.jpg",
        duration_seconds: 420,
        provider: "vimeo",
      },
      {
        locator_id: "blk_v1_0002_cccc3333",
        position: 2,
        block_type: "heading",
        level: 2,
        plain_text: "Architecture Overview",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0003_dddd4444",
        position: 3,
        block_type: "paragraph",
        level: null,
        plain_text: "- Leading dash and **literal stars** stay plain paragraph text.",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0004_eeee5555",
        position: 4,
        block_type: "blockquote",
        level: null,
        plain_text: "First quoted line\nSecond quoted line",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0005_ffff6666",
        position: 5,
        block_type: "list_item",
        level: 1,
        plain_text: "Parent bullet",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0006_1111aaaa",
        position: 6,
        block_type: "list_item",
        level: 2,
        plain_text: "Child bullet",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0007_2222bbbb",
        position: 7,
        block_type: "code",
        level: null,
        plain_text: "const s = ```triple```;",
        media_ref: null,
        media_meta: { language: "ts" },
      },
      {
        locator_id: "blk_v1_0008_3333cccc",
        position: 8,
        block_type: "table",
        level: null,
        plain_text: "Key | Value\nLatency | 12ms",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0009_4444dddd",
        position: 9,
        block_type: "formula",
        level: null,
        plain_text: "a^2 + b^2 = c^2",
        media_ref: null,
      },
      {
        locator_id: "blk_v1_0010_5555eeee",
        position: 10,
        block_type: "tweet",
        level: null,
        plain_text: "Quoted social commentary",
        media_ref: JSON.stringify({ tweetID: "42", screenName: "readerpod", text: "Quoted social commentary" }),
      },
      {
        locator_id: "blk_v1_0011_6666ffff",
        position: 11,
        block_type: "divider",
        level: null,
        plain_text: "",
        media_ref: null,
      },
    ];

    const converted = convertLegacyBlocksToMarkdown(legacyBlocks);
    assert.equal(converted.content_format, "markdown_v1");
    assert.equal(converted.content_sha256, sha256HexSync(converted.markdown_body));

    // Deterministic second pass produces identical SHA-256
    const convertedAgain = convertLegacyBlocksToMarkdown(legacyBlocks);
    assert.equal(convertedAgain.content_sha256, converted.content_sha256);

    // Round-trip re-parse from (markdown_body, sidecar) preserves 100% of historical locators and types
    const roundTrip = parseMarkdownToCanonicalDocument(converted.markdown_body, converted.sidecar);
    assert.equal(roundTrip.blocks.length, legacyBlocks.length);
    for (let i = 0; i < legacyBlocks.length; i += 1) {
      assert.equal(roundTrip.blocks[i].locator_id, legacyBlocks[i].locator_id, `block[${i}] locator_id`);
      assert.equal(roundTrip.blocks[i].block_type, legacyBlocks[i].block_type, `block[${i}] block_type`);
      assert.equal(roundTrip.blocks[i].plain_text, legacyBlocks[i].plain_text, `block[${i}] plain_text`);
      assert.equal(roundTrip.blocks[i].media_ref, legacyBlocks[i].media_ref, `block[${i}] media_ref`);
    }
    assert.equal(roundTrip.blocks[1].embed_url, "https://player.vimeo.com/video/999");
    assert.equal(roundTrip.blocks[1].duration_seconds, 420);
    assert.equal(roundTrip.blocks[1].provider, "vimeo");
  });

  it("validates translation Markdown marker integrity, v2/v1 cache fallback, poisoned cache eviction, 2000-char context, and NO_TRANSLATION_NEEDED sentinel", async () => {
    // 1. Marker integrity checks
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Read **clarity**, `fast AST`, $x^2$, and [open specs](https://example.org/spec).",
        "阅读 **清晰度**、`fast AST`、$x^2$ 与 [开放规范](https://example.org/spec)。"
      ).ok,
      true
    );
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Check [spec](https://example.org/spec).",
        "查看 [规范](https://corrupted.org/wrong)。"
      ).ok,
      false
    );
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Check [spec](https://example.org/spec).",
        "查看 [规范](javascript:alert(1))。"
      ).ok,
      false
    );
    assert.equal(
      verifyMarkdownMarkerIntegrity("Keep **bold** intact.", "保留 **粗体 完整。").ok,
      false
    );
    assert.equal(
      verifyMarkdownMarkerIntegrity("Run `git status` now.", "立即运行 git status。").ok,
      false
    );
    // Plain prose with currency/multiplication/snake_case must NOT false-positive
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Revenue reached $100 million with 5 * 5 = 25 and foo_bar_baz.",
        "营收达到 $100 百万，5 * 5 = 25 且 foo_bar_baz。"
      ).ok,
      true
    );

    // 2. Context limit upgraded to 2000 chars (beyond old 600-char cap)
    const longContext = `${"A".repeat(1200)} MARKER_AT_1200 ${"B".repeat(500)}`;
    const sysPrompt = buildBlockTranslationSystemInstruction({
      targetLang: "zh-Hans",
      articleTitle: "Long Context",
      articleContext: longContext,
      contentFormat: "markdown_v1",
    });
    assert.ok(sysPrompt.includes("MARKER_AT_1200"), "Expected 2000-char article_context to retain char 1200");
    assert.ok(sysPrompt.includes("Preserve ALL inline Markdown formatting"));

    // 3. End-to-end cache v2/v1 fallback + poisoned v2 eviction + marker integrity rejection + NO_TRANSLATION_NEEDED
    const bucket = createInMemoryR2Bucket();
    const targetLang = "zh-Hans";
    const plainCachedSrc = "Legacy cached English sentence served from v1 fallback.";
    const mdBlockSrc = "Read **clarity** and [open specs](https://example.org/spec) with `fast AST`.";
    const alreadyZhSrc = "这一段本身就已经是简体中文，无需再次翻译。";

    // Pre-seed v1 cache for plainCachedSrc
    const plainV1Hash = await sha256Hex(`${targetLang}\n${normalizeCacheText(plainCachedSrc)}`);
    const plainV1Key = `cache/translations/v1/${targetLang}/${plainV1Hash}.json`;
    await bucket.put(plainV1Key, JSON.stringify({ translated_text: "来自 v1 缓存的旧英文译文。" }));

    // Pre-seed POISONED v2 cache for mdBlockSrc (missing URL / broken bold)
    const mdKeys = await computeTranslationCacheKeys({
      targetLang,
      text: mdBlockSrc,
      contentFormat: "markdown_v1",
      articleTitle: "Markdown Cache Test",
      articleContext: "Context",
    });
    await bucket.put(mdKeys.v2Key, JSON.stringify({ translated_text: "阅读 **破损的粗体 与 丢失的链接" }));

    const originalFetch = globalThis.fetch;
    let callNum = 0;
    globalThis.fetch = async () => {
      callNum += 1;
      if (callNum === 1) {
        // First batch: mdBlock returns degraded output (missing link URL) -> MUST NOT cache, triggers retry;
        // alreadyZh returns NO_TRANSLATION_NEEDED sentinel -> resolves to original Chinese text!
        return makeOpenAICompatibleJsonResponse({
          elements: [
            { locator_id: "b_md", translated_text: "阅读 **清晰** 并丢掉了链接。" },
            { locator_id: "b_zh", translated_text: NO_TRANSLATION_NEEDED_SENTINEL },
          ],
        });
      }
      // Single-block strict retry for b_md succeeds with intact Markdown markers
      return makeOpenAICompatibleJsonResponse({
        elements: [
          {
            locator_id: "b_md",
            translated_text: "阅读 **清晰度** 与 [开放规范](https://example.org/spec)，配合 `fast AST`。",
          },
        ],
      });
    };

    try {
      const req = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          target_lang: targetLang,
          content_format: "markdown_v1",
          article_title: "Markdown Cache Test",
          article_context: "Context",
          blocks: [
            { locator_id: "b_v1", text: plainCachedSrc },
            { locator_id: "b_md", text: mdBlockSrc },
            { locator_id: "b_zh", text: alreadyZhSrc },
          ],
        }),
      });
      const resp = await handleLiveBlockTranslation(req, {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();

      // Poisoned v2 cache entry was evicted!
      assert.ok(bucket.deletedKeys.includes(mdKeys.v2Key), "Poisoned v2 cache entry must be deleted");
      assert.equal(data.cache_hits, 1, "Legacy v1 entry must hit without re-translation");
      assert.equal(data.cache_misses, 2);
      assert.equal(data.retried_count, 1, "Degraded Markdown output must trigger single-block retry");
      const expectedTranslatedMd = "阅读 **清晰度** 与 [开放规范](https://example.org/spec)，配合 `fast AST`。";
      assert.equal(data.blocks.length, 3);
      assert.equal(data.blocks[0].translated_text, "来自 v1 缓存的旧英文译文。");
      assert.equal(data.blocks[1].translated_text, expectedTranslatedMd);
      assert.equal(data.blocks[2].translated_text, alreadyZhSrc);
      assert.notEqual(data.blocks[2].translated_text, NO_TRANSLATION_NEEDED_SENTINEL);

      // Fresh valid translation persisted cleanly to v2
      const savedMd = await (await bucket.get(mdKeys.v2Key)).json();
      assert.equal(savedMd.translated_text, expectedTranslatedMd);
      assert.equal(savedMd.content_format, "markdown_v1");

      // Stream endpoint also honors NO_TRANSLATION_NEEDED without leaking sentinel text
      const streamReq = new Request("https://api.readerpod.app/v1/translations/blocks/stream", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          target_lang: targetLang,
          content_format: "markdown_v1",
          article_title: "Markdown Cache Test",
          article_context: "Context",
          blocks: [{ locator_id: "b_md", text: mdBlockSrc }],
        }),
      });
      const streamResp = await handleLiveBlockTranslationStream(streamReq, {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      const streamText = await streamResp.text();
      const sseEvents = streamText
        .split(/\r?\n\r?\n/)
        .map((frame) => frame.trim())
        .filter((frame) => frame.startsWith("data:"))
        .map((frame) => JSON.parse(frame.slice(5).trim()));
      const cachedBlockEvt = sseEvents.find((evt) => evt.type === "block" && evt.locator_id === "b_md");
      assert.ok(cachedBlockEvt);
      assert.equal(cachedBlockEvt.cached, true);
      assert.equal(cachedBlockEvt.translated_text, expectedTranslatedMd);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("grounds Folio Q&A using markdown_body + sidecar with compact [locator_id] context and locator_aliases resolution", async () => {
    const markdownBody =
      "![Lead cover photo](https://cdn.example.org/hero.jpg)\n\n" +
      "Inference accounts for **68%** of datacenter power draw.";
    const parsed = parseMarkdownToCanonicalDocument(markdownBody, {
      schema_version: 1,
      content_format: "markdown_v1",
      dialect: "gfm+math+footnotes+controlled-html",
      offset_encoding: "utf16",
      content_sha256: sha256HexSync(markdownBody),
      blocks: [
        {
          locator_id: "blk_v1_0000_legacy01",
          position: 0,
          block_type: "cover",
          media_ref: "https://cdn.example.org/hero.jpg",
          caption: "Lead cover photo",
          legacy_v1_locator_id: "blk_v1_0000_legacy01",
        },
        {
          locator_id: "blk_v1_0001_legacy02",
          position: 1,
          block_type: "paragraph",
          legacy_v1_locator_id: "blk_v1_0001_legacy02",
        },
      ],
      locator_aliases: {
        blk_v1_0001_oldalias: "blk_v1_0001_legacy02",
      },
    });

    const compactCtx = buildFolioMarkdownContext(parsed.blocks);
    assert.ok(compactCtx.includes("[blk_v1_0001_legacy02] Inference accounts for **68%**"));

    const originalFetch = globalThis.fetch;
    let capturedSystemPrompt = "";
    let capturedUserPrompt = "";
    globalThis.fetch = async (_input, init) => {
      const payload = JSON.parse(String(init?.body || "{}"));
      capturedSystemPrompt = payload?.messages?.find((message) => message.role === "system")?.content || "";
      capturedUserPrompt = payload?.messages?.filter((message) => message.role === "user")?.at(-1)?.content || "";
      return Response.json({
        id: "chatcmpl-test",
        object: "chat.completion",
        created: Math.floor(Date.now() / 1000),
        model: "google-vertex-ai/google/gemini-3.8-flash",
        choices: [
          {
            index: 0,
            message: {
              role: "assistant",
              content: JSON.stringify({
                answerMarkdown: "Inference drives 68% of datacenter power.",
                citedBlockIds: ["blk_v1_0001_oldalias", "blk_v1_9999_fake"],
                suggestedFollowUps: [
                  "Which workloads dominate inference demand?",
                  "How are datacenter operators reducing power draw?",
                ],
              }),
            },
            finish_reason: "stop",
          },
        ],
        usage: { prompt_tokens: 64, completion_tokens: 32, total_tokens: 96 },
      });
    };

    try {
      const req = new Request("https://api.readerpod.app/v1/co-reader/co-reader/ask", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          article_title: "AI Inference",
          question: "What share of power goes to inference?",
          markdown_body: parsed.markdown_body,
          sidecar: parsed.sidecar,
        }),
      });
      const resp = await handleLiveCoReaderAsk(req, { CF_AIG_TOKEN: "test-token" }, false);
      assert.equal(resp.status, 200);
      const data = await resp.json();

      // Untrusted article context uses compact locator-tagged Markdown in the user boundary,
      // not system instructions or verbose JSON blocks.
      assert.ok(capturedUserPrompt.includes("[blk_v1_0001_legacy02]"));
      assert.equal(capturedUserPrompt.includes('"locator_id"'), false);
      assert.equal(capturedSystemPrompt.includes("[blk_v1_0001_legacy02]"), false);

      // Alias resolved to canonical locator_id; fabricated locator stripped
      assert.equal(data.citations.length, 1);
      assert.equal(data.citations[0].locator_id, "blk_v1_0001_legacy02");
      assert.equal(data.answer_markdown.includes("[["), false);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("apify formatMarkdownToContentBlocks delegates to markdown-content.ts with SHA-256 blk_v1 locators", () => {
    const blocks = formatMarkdownToContentBlocks(
      "# Heading\n\nBody with **bold** and [link](https://example.org).\n\n| A | B |\n| --- | --- |\n| 1 | 2 |",
      "https://example.org/post"
    );
    assert.equal(blocks.length, 3);
    assert.equal(blocks[0].locator_id, computeCanonicalBlockLocator(0, "Heading", null, "heading"));
    assert.equal(blocks[1].locator_id, computeCanonicalBlockLocator(1, "Body with bold and link.", null, "paragraph"));
    assert.equal(blocks[2].block_type, "table");
    assert.equal(blocks[2].plain_text, "A | B\n1 | 2");
  });

  it("htmlToCanonicalMarkdown preserves <figure>/<figcaption> without detaching into orphan paragraphs", () => {
    const html = `
      <figure>
        <img src="https://cdn.example.org/chart.png" alt="Generic alt" width="1200" height="800" />
        <figcaption>Quarterly latency dropped by 45 percent.</figcaption>
      </figure>
      <p>Following editorial prose paragraph.</p>
    `;
    const doc = htmlToCanonicalMarkdown(html, "https://example.org/essay");
    assert.equal(doc.blocks.length, 2);
    assert.equal(doc.blocks[0].block_type, "image");
    assert.equal(doc.blocks[0].plain_text, "Quarterly latency dropped by 45 percent.");
    assert.equal(doc.sidecar.blocks[0].alt, "Generic alt");
    assert.equal(doc.blocks[1].block_type, "paragraph");
    assert.equal(doc.blocks[1].plain_text, "Following editorial prose paragraph.");
  });

  it("strips \\u200B placeholders and honors sidecar media_meta.empty_plain_text across migrated empty legacy blocks", () => {
    // 1. Django-migrated Markdown + sidecar using \u200B placeholders and media_meta.empty_plain_text
    const mdWithPlaceholders = [
      "## \u200b",
      "",
      "\u200b",
      "",
      "> \u200b",
      "",
      "- \u200b",
      "",
      "[Video](https://player.vimeo.com/video/42)",
    ].join("\n");

    const sidecar = {
      schema_version: 1,
      content_format: "markdown_v1",
      dialect: "gfm+math+footnotes+controlled-html",
      offset_encoding: "utf16",
      content_sha256: sha256HexSync(mdWithPlaceholders),
      blocks: [
        {
          locator_id: "blk_v1_0000_empty001",
          position: 0,
          block_type: "heading",
          level: 2,
          media_meta: { empty_plain_text: true },
          legacy_v1_locator_id: "blk_v1_0000_empty001",
        },
        {
          locator_id: "blk_v1_0001_empty002",
          position: 1,
          block_type: "paragraph",
          media_meta: { empty_plain_text: true },
          legacy_v1_locator_id: "blk_v1_0001_empty002",
        },
        {
          locator_id: "blk_v1_0002_empty003",
          position: 2,
          block_type: "blockquote",
          media_meta: { empty_plain_text: true },
          legacy_v1_locator_id: "blk_v1_0002_empty003",
        },
        {
          locator_id: "blk_v1_0003_empty004",
          position: 3,
          block_type: "list_item",
          level: 1,
          media_meta: { empty_plain_text: true },
          legacy_v1_locator_id: "blk_v1_0003_empty004",
        },
        {
          locator_id: "blk_v1_0004_empty005",
          position: 4,
          block_type: "video",
          media_ref: "https://player.vimeo.com/video/42",
          media_meta: {
            embed_url: "https://player.vimeo.com/video/42",
            empty_plain_text: true,
          },
          legacy_v1_locator_id: "blk_v1_0004_empty005",
        },
      ],
    };

    const parsedWithSidecar = parseMarkdownToCanonicalDocument(mdWithPlaceholders, sidecar);
    assert.equal(parsedWithSidecar.blocks.length, 5);
    for (let i = 0; i < 5; i += 1) {
      assert.equal(parsedWithSidecar.blocks[i].plain_text, "", `block[${i}] must strip placeholder to ""`);
      assert.deepEqual(parsedWithSidecar.blocks[i].rich_spans, [], `block[${i}] must have empty rich_spans`);
      assert.equal(parsedWithSidecar.blocks[i].locator_id, sidecar.blocks[i].locator_id);
    }

    // 2. Standalone \u200B placeholder WITHOUT sidecar also strips cleanly to ""
    const parsedNoSidecar = parseMarkdownToCanonicalDocument("\u200b\n\nNormal paragraph.");
    assert.equal(parsedNoSidecar.blocks.length, 2);
    assert.equal(parsedNoSidecar.blocks[0].plain_text, "");
    assert.deepEqual(parsedNoSidecar.blocks[0].rich_spans, []);
    assert.equal(parsedNoSidecar.blocks[1].plain_text, "Normal paragraph.");

    // 3. Edge convertLegacyBlocksToMarkdown round-trips empty legacy blocks to plain_text === ""
    const emptyLegacy = [
      { locator_id: "blk_v1_0000_legempty", position: 0, block_type: "heading", level: 2, plain_text: "", media_ref: null },
      { locator_id: "blk_v1_0001_legempty", position: 1, block_type: "paragraph", level: null, plain_text: "", media_ref: null },
      { locator_id: "blk_v1_0002_legempty", position: 2, block_type: "blockquote", level: null, plain_text: "", media_ref: null },
      { locator_id: "blk_v1_0003_legempty", position: 3, block_type: "list_item", level: 1, plain_text: "", media_ref: null },
    ];
    const converted = convertLegacyBlocksToMarkdown(emptyLegacy);
    const roundTripped = parseMarkdownToCanonicalDocument(converted.markdown_body, converted.sidecar);
    assert.equal(roundTripped.blocks.length, 4);
    for (let i = 0; i < 4; i += 1) {
      assert.equal(roundTripped.blocks[i].plain_text, "", `round-trip empty block[${i}] plain_text`);
      assert.equal(roundTripped.blocks[i].block_type, emptyLegacy[i].block_type);
      assert.equal(roundTripped.blocks[i].locator_id, emptyLegacy[i].locator_id);
      assert.equal(roundTripped.blocks[i].plain_text.includes("\u200b"), false);
    }
  });

  it("preserves <figure><picture>, multi-image figures, fenced image syntax, preserveLeadingH1 without sentinel leak, and nested list indentation", async () => {
    // 1. <figure><picture><source srcset>...</picture><figcaption>...</figcaption></figure>
    const pictureFigHtml = `
      <article>
        <figure>
          <picture>
            <source srcset="https://cdn.example.com/hi.webp 1200w" type="image/webp" />
            <img alt="Fallback alt" />
          </picture>
          <figcaption>High-res chart caption</figcaption>
        </figure>
      </article>`;
    const picDoc = htmlToCanonicalMarkdown(pictureFigHtml, "https://example.com/post");
    const picImgs = picDoc.blocks.filter((b) => b.block_type === "image");
    assert.equal(picImgs.length, 1);
    assert.equal(picImgs[0].media_ref, "https://cdn.example.com/hi.webp");
    assert.equal(picImgs[0].plain_text, "High-res chart caption");

    // 2. Multi-image <figure> emits two separate image blocks (never collapsed into one paragraph)
    const multiFigHtml = `
      <article>
        <figure>
          <img src="https://cdn.example.com/one.jpg" alt="One" />
          <img src="https://cdn.example.com/two.jpg" alt="Two" />
        </figure>
      </article>`;
    const multiDoc = htmlToCanonicalMarkdown(multiFigHtml, "https://example.com/post");
    const multiImgs = multiDoc.blocks.filter((b) => b.block_type === "image");
    assert.equal(multiImgs.length, 2);
    assert.deepEqual(
      multiImgs.map((b) => b.media_ref),
      ["https://cdn.example.com/one.jpg", "https://cdn.example.com/two.jpg"]
    );

    // 3. Fenced code block containing Markdown image syntax is NEVER corrupted
    const codeWithImgHtml = `
      <article>
        <pre><code class="language-markdown"># Title
![alt](https://example.com/a.png)
Done</code></pre>
      </article>`;
    const codeDoc = htmlToCanonicalMarkdown(codeWithImgHtml, "https://example.com/post");
    const codeBlock = codeDoc.blocks.find((b) => b.block_type === "code");
    assert.ok(codeBlock);
    assert.equal(codeBlock.plain_text, "# Title\n![alt](https://example.com/a.png)\nDone");

    // 4. preserveLeadingH1 keeps <h1> intact with ZERO sentinel string leaked anywhere
    const h1Doc = htmlToCanonicalMarkdown(
      "<article><h1>Leading Dispatch Heading</h1><p>Body prose.</p></article>",
      "https://example.com/dispatch",
      { preserveLeadingH1: true }
    );
    assert.equal(h1Doc.markdown_body.includes("SENTINEL"), false);
    assert.equal(h1Doc.blocks.length, 2);
    assert.equal(h1Doc.blocks[0].block_type, "heading");
    assert.equal(h1Doc.blocks[0].level, 1);
    assert.equal(h1Doc.blocks[0].plain_text, "Leading Dispatch Heading");

    // 5. rich-technical-essay.html retains 3-level nested list indentation in markdown_body itself
    const richHtml = fs.readFileSync(path.join(FIXTURES_DIR, "rich-technical-essay.html"), "utf8");
    const richExtracted = await extractArticleFromHtml(
      richHtml,
      "https://systemscraft.example.org/articles/canonical-markdown"
    );
    const reparsedRich = parseMarkdownToCanonicalDocument(richExtracted.markdown_body);
    const listLevels = reparsedRich.blocks
      .filter((b) => b.block_type === "list_item")
      .map((b) => b.level);
    assert.ok(listLevels.includes(2) && listLevels.includes(3), `Expected nested list levels [2,3] in reparsed markdown_body, got ${JSON.stringify(listLevels)}`);
  });

  it("preserves Markdown links with nested parentheses, GFM tables with cell links, skips redundant v1 R2 GETs on formatted blocks, and does not truncate >2400-char blocks", async () => {
    // 1. Nested-parenthesis Wikipedia URL: intact passes; corrupted suffix AFTER ')' MUST be rejected
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Read [QUIC](https://en.wikipedia.org/wiki/QUIC_(protocol)_v2) now.",
        "阅读 [QUIC](https://en.wikipedia.org/wiki/QUIC_(protocol)_v2) 现在。"
      ).ok,
      true
    );
    assert.equal(
      verifyMarkdownMarkerIntegrity(
        "Read [QUIC](https://en.wikipedia.org/wiki/QUIC_(protocol)_v2) now.",
        "阅读 [QUIC](https://en.wikipedia.org/wiki/QUIC_(protocol)_BROKEN) 现在。"
      ).ok,
      false
    );

    // 2. GFM Markdown table structure + cell link verification
    const srcTable =
      "| Runtime | Parser | License |\n" +
      "| --- | --- | --- |\n" +
      "| Cloudflare Workers | [markdown-it](https://github.com/markdown-it/markdown-it) | MIT |\n" +
      "| Django Backend | [markdown-it-py](https://github.com/executablebooks/markdown-it-py) | MIT |";
    const validTable =
      "| 运行时 | 解析器 | 协议 |\n" +
      "| --- | --- | --- |\n" +
      "| Cloudflare Workers | [markdown-it](https://github.com/markdown-it/markdown-it) | MIT |\n" +
      "| Django 后端 | [markdown-it-py](https://github.com/executablebooks/markdown-it-py) | MIT |";
    const brokenSeparatorTable = "| 运行时 | 解析器 | 协议 |\n| Cloudflare Workers 仅一行 |";
    const brokenRowCountTable =
      "| 运行时 | 解析器 | 协议 |\n" +
      "| --- | --- | --- |\n" +
      "| Cloudflare Workers | [markdown-it](https://github.com/markdown-it/markdown-it) | MIT |";
    const corruptedCellLinkTable =
      "| 运行时 | 解析器 | 协议 |\n" +
      "| --- | --- | --- |\n" +
      "| Cloudflare Workers | [markdown-it](https://evil.example/hijacked) | MIT |\n" +
      "| Django 后端 | [markdown-it-py](https://github.com/executablebooks/markdown-it-py) | MIT |";

    assert.equal(verifyMarkdownMarkerIntegrity(srcTable, validTable).ok, true);
    assert.equal(verifyMarkdownMarkerIntegrity(srcTable, brokenSeparatorTable).ok, false);
    assert.equal(verifyMarkdownMarkerIntegrity(srcTable, brokenRowCountTable).ok, false);
    assert.equal(verifyMarkdownMarkerIntegrity(srcTable, corruptedCellLinkTable).ok, false);

    // 3. Short link-heavy prose must NOT false-reject because of Latin URL characters
    assert.equal(
      isTranslationQualityValid(
        "See [RFC 9114](https://datatracker.ietf.org/doc/html/rfc9114)",
        "见 [RFC 9114](https://datatracker.ietf.org/doc/html/rfc9114)",
        "zh-Hans"
      ),
      true
    );

    // 4. Long block (>2400 chars) with trailing Markdown link must NOT be truncated mid-link by prompt builder
    const longBlock = `${"Long technical prose covering distributed systems. ".repeat(60)}See [spec](https://example.org/tail-link).`;
    assert.ok(longBlock.length > 2600);
    const userPrompt = buildBlockTranslationUserPrompt([{ locator_id: "b_long", text: longBlock }]);
    assert.ok(userPrompt.includes("https://example.org/tail-link"), "Prompt must not truncate blocks at 2400 chars");

    // 5. Cold markdown_v1 formatted block (with links/table) skips guaranteed-miss legacy v1 R2 GET (1 GET, not 2!)
    const baseBucket = createInMemoryR2Bucket();
    const readKeys = [];
    const trackedBucket = {
      ...baseBucket,
      async get(key) {
        readKeys.push(key);
        return baseBucket.get(key);
      },
    };
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      makeOpenAICompatibleJsonResponse({
        elements: [{ locator_id: "t_tbl", translated_text: validTable }],
      });
    try {
      const req = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          target_lang: "zh-Hans",
          content_format: "markdown_v1",
          article_title: "Table Cache Check",
          blocks: [{ locator_id: "t_tbl", text: srcTable }],
        }),
      });
      const resp = await handleLiveBlockTranslation(req, {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: trackedBucket,
      });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.blocks[0].translated_text, validTable);
      assert.equal(
        readKeys.length,
        1,
        `Formatted markdown_v1 block must skip guaranteed-miss v1 R2 GET (saw ${JSON.stringify(readKeys)})`
      );
      assert.ok(readKeys[0].startsWith("cache/translations/v2/"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});


it("separates an unrelated account form from a restriction on the article itself", async () => {
  const url = "https://example.org/articles/public-report";
  const account = '<form><label>Account password <input type="password"></label></form>';
  const prose = '<p>A substantial first paragraph reports how a local library expanded its opening hours to serve new readers after receiving a community grant.</p>' +
    '<p>The council agreed to measure attendance over the next year and share the results in a public report reviewed by the community committee.</p>';
  const doc = (body) => '<html><head><title>Library opening hours</title></head><body>' + body + '</body></html>';
  const article = '<article><h1>Library opening hours</h1>' + prose + '</article>';
  const ordinary = await extractArticleFromHtml(doc('<header>' + account + '</header>' + article), url);
  assert.equal(ordinary.access_state, "public_full");
  assert.ok(ordinary.blocks.some(block => block.plain_text.includes("community grant")));
  const dormant = await extractArticleFromHtml(doc('<dialog>' + account + '</dialog>' + article), url);
  assert.equal(dormant.access_state, "public_full");
  assert.ok(dormant.blocks.some(block => block.plain_text.includes("community grant")));
  for (const body of [
    '<dialog open>' + account + '</dialog>' + article,
    '<main>' + account + '<p>Sign in to continue reading</p></main>',
    article.replace('</article>', account + '</article>'),
    article.replace('<article>', '<article data-paywall="true">'),
  ]) {
    const restricted = await extractArticleFromHtml(doc(body), url);
    assert.notEqual(restricted.access_state, "public_full");
  }
});

it("Browser Run only promotes HTML with a matching successful origin receipt", async () => {
  const articleUrl = "https://example.org/articles/verified";
  const endpoint = "https://browser-run.example.net/render";
  const html = "<article><h1>Exact rendered article</h1><p>" +
    "A verified public report includes ordinary substantive prose and a full standalone description. ".repeat(10) +
    "</p><p>Another paragraph finishes this example.</p></article>";
  const originalFetch = globalThis.fetch;
  let envelope;
  globalThis.fetch = async input => {
    assert.equal(typeof input === "string" ? input : input.url, endpoint);
    return Response.json(envelope);
  };
  try {
    envelope = { html };
    assert.equal(await fetchCfBrowserRunFallback(articleUrl, endpoint), null);
    envelope = { success: true, result: html, meta: { finalUrl: articleUrl, status: 200 } };
    const exact = await fetchCfBrowserRunFallback(articleUrl, endpoint);
    assert.equal(exact?.access_state, "public_full");
    assert.ok(exact?.blocks.length > 0);
    envelope.result = '<html><head><meta property="article:template" content="preview"></head>' +
      '<body><article><h1>Restricted excerpt</h1><p>Only a short excerpt is available here.</p></article></body></html>';
    assert.equal(await fetchCfBrowserRunFallback(articleUrl, endpoint), "publisher_restricted");
    envelope.result = html;
    envelope.meta.status = 403;
    assert.equal(await fetchCfBrowserRunFallback(articleUrl, endpoint), "publisher_restricted");
    envelope.meta = { finalUrl: "https://www.ft.com/content/unrelated", status: 200 };
    assert.equal(await fetchCfBrowserRunFallback(articleUrl, endpoint), "article_identity_conflict");
    envelope.meta = { finalUrl: "https://example.org/articles/other", status: 200 };
    assert.equal(await fetchCfBrowserRunFallback(articleUrl, endpoint), "article_identity_conflict");
  } finally { globalThis.fetch = originalFetch; }
});
