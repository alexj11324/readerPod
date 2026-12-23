#!/usr/bin/env bash
set -euo pipefail

# ReaderPod P0-6: Client–Server API Contract Gate
# 1) Exports & validates Django Ninja OpenAPI 3.1.0 schema (paths & required routes).
# 2) Validates golden JSON response schemas for Edge Worker endpoints consumed by iOS:
#    - POST /v1/extract
#    - GET  /v1/authors/resolve
#    - GET  /v1/publishers/brand
#    - GET  /v1/publishers/asset/:key
#    - POST /v1/translations/blocks
#    - POST /v1/co-reader/co-reader/ask
#    - POST /v1/co-reader/co-reader/summary
# 3) Enforces mandatory telemetry governance (SSOT registry, zero wild events, zero dead frameworks, zero PII keys).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -x "${REPO_ROOT}/backend/.venv/bin/python" ]]; then
  PYTHON_BIN="${REPO_ROOT}/backend/.venv/bin/python"
elif command -v python3 >/dev/null 2>&1; then
  PYTHON_BIN="$(command -v python3)"
else
  echo "ERROR: python3 is required for Django OpenAPI contract verification." >&2
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  echo "ERROR: node is required for Edge Worker contract verification." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
OPENAPI_OUT="${TMP_DIR}/django-openapi.json"

echo "==> [1/3] Exporting & validating Django Ninja OpenAPI schema..."
(
  cd "${REPO_ROOT}/backend"
  DJANGO_SETTINGS_MODULE="${DJANGO_SETTINGS_MODULE:-readerpod.settings}" \
  DJANGO_SECRET_KEY="${DJANGO_SECRET_KEY:-contract-check-secret-key}" \
  DATABASE_URL="${DATABASE_URL:-sqlite:///ci_contract_check.sqlite3}" \
  "${PYTHON_BIN}" - "$OPENAPI_OUT" <<'PY'
import json
import os
import sys
import django

out_path = sys.argv[1]
django.setup()
from readerpod.api import api  # noqa: E402

schema = api.get_openapi_schema()
assert isinstance(schema, dict), "OpenAPI schema must be a JSON object"
assert str(schema.get("openapi", "")).startswith("3."), f"Expected OpenAPI 3.x, got {schema.get('openapi')}"
paths = schema.get("paths") or {}
assert len(paths) >= 50, f"Expected >= 50 OpenAPI paths, got {len(paths)}"

required_prefixes = [
    "/v1/health",
    "/v1/library/imports",
    "/v1/library/items",
    "/v1/library/items/{item_id}/reextract",
    "/v1/feeds/subscriptions",
    "/v1/discover/",
    "/v1/translations/",
    "/v1/co-reader/",
    "/v1/reader-audio/audio/voices",
]
for prefix in required_prefixes:
    if not any(p == prefix or p.startswith(prefix) for p in paths):
        raise AssertionError(f"Missing required Django OpenAPI route prefix: {prefix}")

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(schema, fh, indent=2)

print(
    f"PASS: Django Ninja OpenAPI {schema['openapi']} (v{schema['info']['version']}) — "
    f"{len(paths)} paths verified."
)
PY
)

echo "==> [2/3] Validating Edge Worker JSON response contracts (hermetic offline)..."
(
  cd "${REPO_ROOT}/infra"
  node --import ./workers/__tests__/ts-loader.mjs - <<'MJS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

import { handleWebExtract } from "./workers/extract.ts";
import { handleFeedFetch } from "./workers/feed-fetch.ts";
import { handleAuthorBatchLookup, handleAuthorResolve } from "./workers/authors.ts";
import {
  handlePublisherAssetServe,
  handlePublisherBrandGet,
} from "./workers/publisher-brand.ts";
import {
  handleLiveBlockTranslation,
  handleLiveCoReaderAsk,
} from "./workers/index.ts";
import {
  handleListDynamicVoices,
  handleVoicePreview,
} from "./workers/voices.ts";
import {
  handleHNDigest,
  handleHNLookup,
  handleHNTranslateComments,
} from "./workers/hacker-news.ts";
import worker, { setClerkJwtVerifierForTests } from "./workers/index.ts";
import { handleOAuthProtectedResourceMetadata } from "./workers/mcp-oauth.ts";

function assertKeys(obj, keys, label) {
  for (const k of keys) {
    assert.ok(Object.prototype.hasOwnProperty.call(obj, k), `${label}: missing required contract key '${k}'`);
  }
}

// 1. POST /v1/extract contract
{
  const html = fs.readFileSync(path.resolve("workers/__tests__/fixtures/nyt-longform.html"), "utf8");
  const req = new Request("https://api.readerpod.app/v1/extract", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      url: "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html",
      html,
    }),
  });
  const resp = await handleWebExtract(req, {});
  assert.equal(resp.status, 200);
  const data = await resp.json();
  assertKeys(
    data,
    [
      "title",
      "authors",
      "blocks",
      "hero_image_url",
      "paywall_policy",
      "is_paywall_allowlisted",
      "quality_signals",
      "content_format",
      "markdown_body",
      "content_sha256",
      "sidecar",
    ],
    "POST /v1/extract"
  );
  assert.equal(data.content_format, "markdown_v1", "POST /v1/extract: content_format must be markdown_v1");
  assert.ok(typeof data.markdown_body === "string" && data.markdown_body.length > 0, "POST /v1/extract: markdown_body must be non-empty string");
  assert.match(String(data.content_sha256), /^[a-f0-9]{64}$/, "POST /v1/extract: content_sha256 must be 64-char sha256 hex");
  assertKeys(data.sidecar, ["schema_version", "content_format", "dialect", "offset_encoding", "content_sha256", "blocks"], "POST /v1/extract sidecar");
  assert.equal(data.sidecar.offset_encoding, "utf16", "POST /v1/extract sidecar: offset_encoding must be utf16");
  assert.ok(Array.isArray(data.authors), "POST /v1/extract: authors must be array");
  assert.ok(Array.isArray(data.blocks) && data.blocks.length > 0, "POST /v1/extract: blocks must be non-empty array");
  assertKeys(data.blocks[0], ["locator_id", "block_type", "plain_text"], "POST /v1/extract blocks[0]");
  assertKeys(
    data.quality_signals,
    ["raw_img_count", "extracted_image_count", "has_cover_image", "word_count", "image_retention_ratio"],
    "POST /v1/extract quality_signals"
  );
  console.log("  ✔ POST /v1/extract (markdown_v1 + sidecar + backward-compatible blocks) contract verified");
}

// 2. GET /v1/authors/resolve contract
{
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (target.includes("oliverburkeman.com")) {
      return new Response(
        `<!doctype html><html><head><title>Oliver Burkeman</title><meta name="description" content="Author of Four Thousand Weeks."><meta property="og:image" content="https://oliverburkeman.com/portrait.jpg"></head><body><h1>Oliver Burkeman</h1><a href="/river">The River</a></body></html>`,
        { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
      );
    }
    return new Response("Not Found", { status: 404 });
  };
  try {
    const req = new Request(
      "https://api.readerpod.app/v1/authors/resolve?domain=oliverburkeman.com&author=Oliver+Burkeman",
      { method: "GET" }
    );
    const resp = await handleAuthorResolve(req, undefined, {});
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assertKeys(
      data,
      [
        "domain",
        "display_name",
        "is_personal_site",
        "avatar_url",
        "feed_url",
        "articles",
        "source",
        "avatar_source",
        "same_as",
        "bio",
      ],
      "GET /v1/authors/resolve"
    );
    assert.ok(Array.isArray(data.articles), "GET /v1/authors/resolve: articles must be array");
    assert.ok(Array.isArray(data.same_as), "GET /v1/authors/resolve: same_as must be array");
    console.log("  ✔ GET /v1/authors/resolve contract verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 2b. POST /v1/authors/batch contract (read-only R2 batch lookup)
{
  const req = new Request("https://api.readerpod.app/v1/authors/batch", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      authors: [{ key: "k1", domain: "theatlantic.com", author_name: "Annie Lowrey" }],
    }),
  });
  const resp = await handleAuthorBatchLookup(req, {});
  assert.equal(resp.status, 200);
  const data = await resp.json();
  assertKeys(data, ["results", "checked_count", "hit_count", "read_only"], "POST /v1/authors/batch");
  assert.equal(data.read_only, true);
  assert.equal(data.checked_count, 1);
  assertKeys(
    data.results[0],
    [
      "key",
      "author_id",
      "found",
      "domain",
      "display_name",
      "is_personal_site",
      "avatar_url",
      "avatar_source",
      "feed_url",
      "stale_while_revalidate",
      "cached_at",
    ],
    "POST /v1/authors/batch results[0]"
  );
  console.log("  ✔ POST /v1/authors/batch contract verified");
}

// 3. POST /v1/translations/blocks contract
{
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () =>
    Response.json({
      id: "chatcmpl-contract-test",
      object: "chat.completion",
      created: Math.floor(Date.now() / 1000),
      model: "google-vertex-ai/google/gemini-3.8-flash",
      choices: [
        {
          index: 0,
          message: {
            role: "assistant",
            content: JSON.stringify({
              elements: [{ locator_id: "b1", translated_text: "这是一个用于契约验证的中文段落。" }],
            }),
          },
          finish_reason: "stop",
        },
      ],
      usage: { prompt_tokens: 32, completion_tokens: 16, total_tokens: 48 },
    });
  try {
    const req = new Request("https://api.readerpod.app/v1/translations/blocks", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        target_lang: "zh-Hans",
        blocks: [{ locator_id: "b1", text: "This is an English paragraph for contract verification." }],
      }),
    });
    const resp = await handleLiveBlockTranslation(req, { CF_AIG_TOKEN: "contract-test-token" });
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assertKeys(
      data,
      ["target_lang", "provider_model", "validated_count", "retried_count", "blocks"],
      "POST /v1/translations/blocks"
    );
    assert.equal(data.blocks.length, 1);
    assertKeys(data.blocks[0], ["locator_id", "translated_text"], "POST /v1/translations/blocks blocks[0]");
    console.log("  ✔ POST /v1/translations/blocks contract verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 4. POST /v1/co-reader/co-reader/ask & /summary contracts
{
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    const body = JSON.parse(String(init?.body || "{}"));
    if (Array.isArray(body.messages)) {
      const schemaName = body.response_format?.json_schema?.name;
      const payload =
        schemaName === "folio_chat_response"
          ? {
              answerMarkdown: "Edge caching cuts p95 latency to 42ms.",
              citedBlockIds: ["b1"],
              suggestedFollowUps: [
                "Which workloads benefit most from edge caching?",
                "How should latency budgets guide rollout?",
              ],
            }
          : {
              bullets: [
                "Edge caching cuts p95 latency to 42ms.",
                "Edge inference reduces repeated origin work.",
                "Cache placement determines tail-latency improvements.",
                "Measured latency budgets should guide rollout decisions.",
              ],
            };
      if (body.stream === true) {
        const serialized = JSON.stringify(payload);
        const pieceSize = Math.max(1, Math.ceil(serialized.length / 3));
        const frames = [];
        for (let index = 0; index < serialized.length; index += pieceSize) {
          const content = serialized.slice(index, index + pieceSize);
          frames.push(
            `data: ${JSON.stringify({
              id: "chatcmpl-contract",
              object: "chat.completion.chunk",
              created: 0,
              model: "google-vertex-ai/google/gemini-3.8-flash",
              choices: [{ index: 0, delta: { content }, finish_reason: null }],
            })}\n\n`
          );
        }
        frames.push(
          `data: ${JSON.stringify({
            id: "chatcmpl-contract",
            object: "chat.completion.chunk",
            created: 0,
            model: "google-vertex-ai/google/gemini-3.8-flash",
            choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
            usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 },
          })}\n\n`
        );
        frames.push("data: [DONE]\n\n");
        return new Response(frames.join(""), {
          status: 200,
          headers: { "Content-Type": "text/event-stream; charset=utf-8" },
        });
      }
      return Response.json({
        id: "chatcmpl-contract",
        object: "chat.completion",
        created: 0,
        model: "google-vertex-ai/google/gemini-3.8-flash",
        choices: [
          {
            index: 0,
            message: {
              role: "assistant",
              content: JSON.stringify(payload),
            },
            finish_reason: "stop",
          },
        ],
        usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 },
      });
    }
    return Response.json({
      candidates: [
        {
          content: {
            parts: [
              {
                text: JSON.stringify({
                  answer_markdown: "Edge caching cuts p95 latency to 42ms.",
                  citations: [{ locator_id: "b1", quoted_text: "Edge caching cuts p95 latency to 42ms." }],
                }),
              },
            ],
          },
        },
      ],
    });
  };
  try {
    const askReq = new Request("https://api.readerpod.app/v1/co-reader/co-reader/ask", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        article_title: "Edge Caching",
        question: "How much does edge caching cut latency?",
        blocks: [{ locator_id: "b1", plain_text: "Edge caching cuts p95 latency to 42ms." }],
      }),
    });
    const askResp = await handleLiveCoReaderAsk(askReq, { CF_AIG_TOKEN: "contract-test-token" }, false);
    assert.equal(askResp.status, 200);
    const askData = await askResp.json();
    assertKeys(
      askData,
      ["provider_model", "mode", "answer_markdown", "citations", "grounding_used", "grounding_sources"],
      "POST /v1/co-reader/co-reader/ask"
    );
    assert.equal(askData.mode, "qa");
    assert.equal(askData.citations[0].locator_id, "b1");

    const sumReq = new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        article_title: "Edge Caching",
        blocks: [{ locator_id: "b1", plain_text: "Edge caching cuts p95 latency to 42ms." }],
      }),
    });
    const sumResp = await handleLiveCoReaderAsk(sumReq, { CF_AIG_TOKEN: "contract-test-token" }, true);
    assert.equal(sumResp.status, 200);
    const sumData = await sumResp.json();
    assertKeys(
      sumData,
      ["provider_model", "mode", "answer_markdown", "citations", "grounding_used", "grounding_sources"],
      "POST /v1/co-reader/co-reader/summary"
    );
    assert.equal(sumData.mode, "summary");

    const uiAskReq = new Request("https://api.readerpod.app/v1/co-reader/co-reader/ask", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "text/event-stream",
        "X-ReaderPod-AI-Protocol": "vercel-ui-v1",
      },
      body: JSON.stringify({
        article_title: "Edge Caching",
        question: "How much does edge caching cut latency?",
        blocks: [{ locator_id: "b1", plain_text: "Edge caching cuts p95 latency to 42ms." }],
      }),
    });
    const uiAskResp = await handleLiveCoReaderAsk(uiAskReq, { CF_AIG_TOKEN: "contract-test-token" }, false);
    assert.equal(uiAskResp.status, 200);
    assert.equal(uiAskResp.headers.get("x-vercel-ai-ui-message-stream"), "v1");
    const uiRaw = await uiAskResp.text();
    const uiTypes = uiRaw
      .split(/\r?\n\r?\n/)
      .map((frame) => frame.trim())
      .filter(Boolean)
      .map((frame) => {
        const payload = frame
          .split(/\r?\n/)
          .filter((line) => line.startsWith("data:"))
          .map((line) => line.slice(5).trim())
          .join("\n");
        return payload === "[DONE]" ? "[DONE]" : JSON.parse(payload).type;
      });
    for (const type of ["start", "text-start", "text-delta", "text-end", "data-citations", "data-follow-ups", "finish", "[DONE]"]) {
      assert.ok(uiTypes.includes(type), `missing UI Message Stream part ${type}`);
    }
    console.log("  ✔ POST /v1/co-reader/* (ask & summary) contracts verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 5. GET /v1/publishers/brand & GET /v1/publishers/asset/:key contracts
{
  const store = new Map();
  const bucket = {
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
          return entry.bytes.buffer.slice(
            entry.bytes.byteOffset,
            entry.bytes.byteOffset + entry.bytes.byteLength
          );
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
    async delete(key) {
      store.delete(key);
    },
  };

  const pngBytes = new Uint8Array([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  ]);
  const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 30"><rect width="120" height="30" fill="#3cffd0"/></svg>';
  const pngKey = `${"a".repeat(64)}.png`;
  const svgKey = `${"b".repeat(64)}.svg`;

  await bucket.put(`publishers/assets/${pngKey}`, pngBytes, {
    httpMetadata: { contentType: "image/png" },
  });
  await bucket.put(`publishers/assets/${svgKey}`, svgMarkup, {
    httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
  });
  await bucket.put(
    "publishers/by-domain/theverge.com.json",
    JSON.stringify({
      schema_version: 1,
      domain: "theverge.com",
      site_name: "The Verge",
      brand_color_hex: "#3cffd0",
      brand_color_source: "firecrawl_brandfetch",
      brand_colors: [
        { hex: "#3cffd0", name: "Aquamarine", rgb: [60, 255, 208], role: "accent", is_chromatic: true },
      ],
      logo_light_r2_key: `publishers/assets/${pngKey}`,
      logo_dark_r2_key: null,
      logo_light_svg_r2_key: `publishers/assets/${svgKey}`,
      logo_dark_svg_r2_key: null,
      symbol_svg_r2_key: null,
      icon_r2_key: `publishers/assets/${pngKey}`,
      logo_source: "brandfetch_logo_api",
      brand_description: "Technology and media publication.",
      brand_industry: "Media",
      social_links: ["https://x.com/verge"],
      status: "complete",
      firecrawl_used: true,
      firecrawl_attempted_at: "2026-12-09T00:00:00.000Z",
      updated_at: "2026-12-09T00:00:00.000Z",
    })
  );

  const brandReq = new Request("https://api.readerpod.app/v1/publishers/brand?domain=theverge.com");
  const brandResp = await handlePublisherBrandGet(brandReq, { CONTENT_BUCKET: bucket });
  assert.equal(brandResp.status, 200);
  const brandData = await brandResp.json();
  assertKeys(
    brandData,
    [
      "schema_version",
      "domain",
      "site_name",
      "brand_color_hex",
      "brand_color_source",
      "brand_colors",
      "logo_light_url",
      "logo_dark_url",
      "logo_light_svg_url",
      "logo_dark_svg_url",
      "symbol_svg_url",
      "icon_url",
      "logo_source",
      "brand_description",
      "brand_industry",
      "social_links",
      "status",
      "cache_status",
      "firecrawl_used",
      "updated_at",
    ],
    "GET /v1/publishers/brand"
  );
  assert.equal(brandData.schema_version, 1);
  assert.equal(brandData.cache_status, "hit");
  assert.equal(brandData.brand_color_hex, "#3cffd0");
  assert.equal(brandData.logo_light_url, `https://api.readerpod.app/v1/publishers/asset/${pngKey}`);
  assert.equal(brandData.logo_light_svg_url, `https://api.readerpod.app/v1/publishers/asset/${svgKey}`);
  assert.ok(Array.isArray(brandData.brand_colors) && brandData.brand_colors.length === 1);
  assert.ok(Array.isArray(brandData.social_links));
  console.log("  ✔ GET /v1/publishers/brand contract verified");

  const pngAssetResp = await handlePublisherAssetServe(
    new Request(`https://api.readerpod.app/v1/publishers/asset/${pngKey}`),
    pngKey,
    { CONTENT_BUCKET: bucket }
  );
  assert.equal(pngAssetResp.status, 200);
  assert.equal(pngAssetResp.headers.get("Content-Type"), "image/png");
  assert.equal(pngAssetResp.headers.get("Cache-Control"), "public, max-age=31536000, immutable");
  assert.equal(pngAssetResp.headers.get("X-Content-Type-Options"), "nosniff");

  const svgAssetResp = await handlePublisherAssetServe(
    new Request(`https://api.readerpod.app/v1/publishers/asset/${svgKey}`),
    svgKey,
    { CONTENT_BUCKET: bucket }
  );
  assert.equal(svgAssetResp.status, 200);
  assert.equal(svgAssetResp.headers.get("Content-Type"), "image/svg+xml; charset=utf-8");
  assert.equal(
    svgAssetResp.headers.get("Content-Security-Policy"),
    "sandbox; default-src 'none'; style-src 'unsafe-inline'"
  );

  const traversalResp = await handlePublisherAssetServe(
    new Request("https://api.readerpod.app/v1/publishers/asset/..%2Fsecret.png"),
    "..%2Fsecret.png",
    { CONTENT_BUCKET: bucket }
  );
  assert.equal(traversalResp.status, 400);
  console.log("  ✔ GET /v1/publishers/asset/:key contract verified");
}

// 6. POST /v1/feeds/fetch canonical contract (Issue #49)
{
  const sspaiXml = fs.readFileSync(path.resolve("workers/__tests__/fixtures/sspai-feed.xml"), "utf8");
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () =>
    new Response(sspaiXml, {
      status: 200,
      headers: { "Content-Type": "application/xml; charset=UTF-8" },
    });
  try {
    const feedReq = new Request("https://api.readerpod.app/v1/feeds/fetch", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Request-Id": "contract_feed_001",
      },
      body: JSON.stringify({ url: "https://sspai.com/feed", max_entries: 15 }),
    });
    const feedResp = await handleFeedFetch(feedReq, {});
    assert.equal(feedResp.status, 200);
    assert.equal(feedResp.headers.get("X-Request-Id"), "contract_feed_001");
    const feedData = await feedResp.json();
    assertKeys(
      feedData,
      [
        "contract_version",
        "status",
        "not_modified",
        "parser_version",
        "content_version",
        "format",
        "feed_url",
        "resolved_feed_url",
        "title",
        "distinct_authors",
        "upstream_status",
        "fetched_at",
        "request_id",
        "entries",
      ],
      "POST /v1/feeds/fetch"
    );
    assert.equal(feedData.status, "ok");
    assert.ok(Array.isArray(feedData.entries) && feedData.entries.length === 10);
    assertKeys(
      feedData.entries[0],
      [
        "url",
        "canonical_url",
        "title",
        "authors",
        "primary_author",
        "has_full_content",
        "body_completeness",
        "content_version",
        "media",
      ],
      "POST /v1/feeds/fetch entries[0]"
    );
    assert.equal(feedData.entries[0].body_completeness, "summary_only");
    console.log("  ✔ POST /v1/feeds/fetch contract verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 7. GET /v1/reader-audio/audio/voices & GET /v1/reader-audio/audio/voices/:voiceId/preview contracts (Issue #6)
{
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () =>
    Response.json([
      { Locale: "zh-HK", ShortName: "zh-HK-HiuMaanNeural", Gender: "Female" },
      { Locale: "zh-CN", ShortName: "zh-CN-XiaoxiaoNeural", Gender: "Female" },
      { Locale: "zh-TW", ShortName: "zh-TW-HsiaoChenNeural", Gender: "Female" },
      { Locale: "en-US", ShortName: "en-US-AvaNeural", Gender: "Female" },
    ]);
  try {
    const zhResp = await handleListDynamicVoices(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/voices?lang=zh-Hans")
    );
    assert.equal(zhResp.status, 200);
    const zhData = await zhResp.json();
    assertKeys(
      zhData,
      ["language", "total", "default_voice_id", "edge_catalog", "voices"],
      "GET /v1/reader-audio/audio/voices"
    );
    assert.equal(zhData.edge_catalog, "complete");
    assert.equal(zhData.default_voice_id, "edge_zh_cn_xiaoxiaoneural");
    assert.ok(
      zhData.voices.every((v) => v.provider_voice_id !== "zh-HK-HiuMaanNeural"),
      "Cantonese voice must be excluded from Mandarin catalog"
    );
    assertKeys(
      zhData.voices[0],
      [
        "id",
        "display_name",
        "provider",
        "provider_voice_id",
        "language_codes",
        "language_tag",
        "subtitle",
        "primary_rgb",
        "secondary_rgb",
        "accent_rgb",
        "is_default",
        "preview_url",
      ],
      "GET /v1/reader-audio/audio/voices voices[0]"
    );

    const yueResp = await handleListDynamicVoices(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/voices?lang=yue")
    );
    assert.equal(yueResp.status, 200);
    const yueData = await yueResp.json();
    assert.equal(yueData.edge_catalog, "complete");
    assert.deepEqual(yueData.voices, []);

    const previewStore = new Map();
    const previewBucket = {
      async get(key) {
        const entry = previewStore.get(key);
        if (!entry) return null;
        return {
          key,
          size: entry.bytes.byteLength,
          body: new ReadableStream({
            start(controller) {
              controller.enqueue(entry.bytes);
              controller.close();
            },
          }),
          httpMetadata: entry.httpMetadata,
          customMetadata: entry.customMetadata,
        };
      },
      async put(key, value, options) {
        const bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
        previewStore.set(key, {
          bytes,
          httpMetadata: options?.httpMetadata || {},
          customMetadata: options?.customMetadata || {},
        });
      },
    };
    let synthCalls = 0;
    const synthStub = async () => {
      synthCalls += 1;
      return new Response(new Uint8Array([0x49, 0x44, 0x33, 0x04]), {
        status: 200,
        headers: { "Content-Type": "audio/mpeg", "X-ReaderPod-TTS-Provider": "edge_tts" },
      });
    };
    const prev1 = await handleVoicePreview(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview"),
      "edge_zh_xiaoxiao",
      { CONTENT_BUCKET: previewBucket },
      undefined,
      synthStub
    );
    assert.equal(prev1.status, 200);
    assert.equal(prev1.headers.get("X-ReaderPod-Cache"), "MISS");
    const prev2 = await handleVoicePreview(
      new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/edge_zh_xiaoxiao/preview"),
      "edge_zh_xiaoxiao",
      { CONTENT_BUCKET: previewBucket },
      undefined,
      synthStub
    );
    assert.equal(prev2.status, 200);
    assert.equal(prev2.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(synthCalls, 1);
    console.log("  ✔ GET /v1/reader-audio/audio/voices & /preview contracts verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 8. GET /v1/hn/lookup, POST /v1/hn/digest & POST /v1/hn/translate-comments contracts
{
  const originalFetch = globalThis.fetch;
  const hnStore = new Map();
  const hnBucket = {
    async get(key) {
      const val = hnStore.get(key);
      if (!val) return null;
      return { key, async json() { return JSON.parse(val); }, async text() { return val; } };
    },
    async put(key, val) {
      hnStore.set(key, typeof val === "string" ? val : new TextDecoder().decode(val));
    },
  };
  globalThis.fetch = async (input, init) => {
    const urlStr = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr === "https://hn.algolia.com/api/v1/items/42001234") {
      return Response.json({
        id: 42001234,
        title: "Contract HN Story",
        url: "https://example.com/hn-contract",
        author: "op",
        points: 120,
        created_at: "2026-12-18T12:00:00.000Z",
        children: [
          {
            id: 42001240,
            author: "eng1",
            text: "<p>Firsthand systems note.</p>",
            created_at: "2026-12-18T12:10:00.000Z",
            children: [],
          },
        ],
      });
    }
    if (urlStr.includes("gateway.ai.cloudflare.com")) {
      const body = JSON.parse(String(init?.body || "{}"));
      const schemaName = body.response_format?.json_schema?.name;
      const content =
        schemaName === "hn_discussion_digest"
          ? {
              overview: "Strong consensus on keeping systems simple.",
              consensus: ["Simple single-node systems scale surprisingly far."],
              debates: [
                {
                  topic: "Complexity vs scale",
                  pro: "Simple setups reduce ops overhead.",
                  con: "Multi-region writes still need distributed systems.",
                  cited_comment_ids: [42001240],
                },
              ],
              notable_insights: [
                { text: "Firsthand systems note.", author: "eng1", comment_id: 42001240 },
              ],
            }
          : {
              elements: [{ comment_id: 42001240, translated_text: "一线系统经验。" }],
            };
      return Response.json({
        id: "chatcmpl-hn-contract",
        object: "chat.completion",
        created: 0,
        model: "google-vertex-ai/google/gemini-3.8-flash",
        choices: [{ index: 0, message: { role: "assistant", content: JSON.stringify(content) }, finish_reason: "stop" }],
        usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 },
      });
    }
    return new Response("Not Found", { status: 404 });
  };
  try {
    const hnEnv = { CONTENT_BUCKET: hnBucket, CF_AIG_TOKEN: "contract-test-token" };
    const lookupResp = await handleHNLookup(
      new Request("https://api.readerpod.app/v1/hn/lookup?hn_id=42001234"),
      hnEnv
    );
    assert.equal(lookupResp.status, 200);
    const lookupData = await lookupResp.json();
    assertKeys(lookupData, ["found", "story", "comments"], "GET /v1/hn/lookup");
    assert.equal(lookupData.found, true);
    assertKeys(
      lookupData.story,
      ["id", "title", "url", "hn_url", "author", "points", "num_comments", "created_at"],
      "GET /v1/hn/lookup story"
    );
    assertKeys(
      lookupData.comments[0],
      ["id", "parent_id", "author", "text", "created_at", "depth", "children_count"],
      "GET /v1/hn/lookup comments[0]"
    );

    const digestResp = await handleHNDigest(
      new Request("https://api.readerpod.app/v1/hn/digest", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ hn_id: 42001234, target_lang: "zh-Hans" }),
      }),
      hnEnv
    );
    assert.equal(digestResp.status, 200);
    const digestData = await digestResp.json();
    assertKeys(
      digestData,
      ["hn_id", "target_lang", "overview", "consensus", "debates", "notable_insights", "provider_model", "prompt_version", "cached", "generated_at"],
      "POST /v1/hn/digest"
    );

    const trResp = await handleHNTranslateComments(
      new Request("https://api.readerpod.app/v1/hn/translate-comments", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ hn_id: 42001234, comment_ids: [42001240], target_lang: "zh-Hans" }),
      }),
      hnEnv
    );
    assert.equal(trResp.status, 200);
    const trData = await trResp.json();
    assertKeys(
      trData,
      ["hn_id", "target_lang", "translations", "cached_count", "translated_count"],
      "POST /v1/hn/translate-comments"
    );
    console.log("  ✔ GET /v1/hn/lookup, POST /v1/hn/digest & /translate-comments contracts verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// 9. Spec 009: RFC 9728 Protected Resource Metadata, /v1/mcp OAuth 2.1 challenge, and retired PAT/CLI contracts
{
  const oauthEnv = { CLERK_ISSUER: "https://clerk.getreaderpod.app" };
  for (const pathname of [
    "/.well-known/oauth-protected-resource",
    "/.well-known/oauth-protected-resource/v1/mcp",
  ]) {
    const resp = await worker.fetch(new Request(`https://getreaderpod.app${pathname}`), oauthEnv, {});
    assert.equal(resp.status, 200, `GET ${pathname} must return 200`);
    assert.equal(resp.headers.get("Cache-Control"), "public, max-age=300");
    assert.equal(resp.headers.get("Access-Control-Allow-Origin"), "*");
    const meta = await resp.json();
    assertKeys(
      meta,
      [
        "resource",
        "authorization_servers",
        "bearer_methods_supported",
        "scopes_supported",
        "resource_name",
        "resource_documentation",
      ],
      `GET ${pathname}`
    );
    assert.equal(meta.resource, "https://getreaderpod.app/v1/mcp");
    assert.deepEqual(meta.authorization_servers, ["https://clerk.getreaderpod.app"]);
    assert.deepEqual(meta.bearer_methods_supported, ["header"]);
  }

  const unconfiguredMeta = handleOAuthProtectedResourceMetadata(
    new Request("https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"),
    {}
  );
  assert.equal(unconfiguredMeta.status, 503);

  const unauthMcp = await worker.fetch(
    new Request("https://getreaderpod.app/v1/mcp", { method: "POST" }),
    oauthEnv,
    {}
  );
  assert.equal(unauthMcp.status, 401);
  assert.equal(
    unauthMcp.headers.get("WWW-Authenticate"),
    'Bearer resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"'
  );
  assert.equal(unauthMcp.headers.get("Cache-Control"), "private, no-store");

  const patMcp = await worker.fetch(
    new Request("https://getreaderpod.app/v1/mcp", {
      method: "POST",
      headers: { Authorization: "Bearer rp_live_contract_retired_probe_01" },
    }),
    oauthEnv,
    {}
  );
  assert.equal(patMcp.status, 401);
  assert.match(patMcp.headers.get("WWW-Authenticate") || "", /error="invalid_token"/);
  assert.match(
    patMcp.headers.get("WWW-Authenticate") || "",
    /resource_metadata="https:\/\/getreaderpod\.app\/\.well-known\/oauth-protected-resource\/v1\/mcp"/
  );

  // Retired PAT & CLI routes: 401 unauthenticated, 404 GET /v1/integrations/tokens, 410 POST/DELETE tokens & GET /v1/library
  const unauthTokens = await worker.fetch(
    new Request("https://getreaderpod.app/v1/integrations/tokens"),
    oauthEnv,
    {}
  );
  assert.equal(unauthTokens.status, 401);

  setClerkJwtVerifierForTests(async (tok) =>
    tok === "contract-session-jwt" ? { ok: true, sub: "user_contract_1", sid: "sess_contract" } : { ok: false }
  );
  try {
    const authHeaders = { Authorization: "Bearer contract-session-jwt" };
    const getTokens = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", { headers: authHeaders }),
      oauthEnv,
      {}
    );
    assert.equal(getTokens.status, 404);
    assert.equal((await getTokens.json()).code, "API_TOKENS_RETIRED");

    const postTokens = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", { method: "POST", headers: authHeaders }),
      oauthEnv,
      {}
    );
    assert.equal(postTokens.status, 410);
    assert.equal((await postTokens.json()).code, "API_TOKENS_RETIRED");

    const delTokens = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens/tok_1", { method: "DELETE", headers: authHeaders }),
      oauthEnv,
      {}
    );
    assert.equal(delTokens.status, 410);
    assert.equal((await delTokens.json()).code, "API_TOKENS_RETIRED");

    const cliLib = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", { headers: authHeaders }),
      oauthEnv,
      {}
    );
    assert.equal(cliLib.status, 410);
    assert.equal((await cliLib.json()).code, "CLI_API_RETIRED");
  } finally {
    setClerkJwtVerifierForTests(null);
  }
  console.log("  ✔ Spec 009 RFC 9728 metadata, /v1/mcp OAuth 2.1 challenge & retired PAT/CLI contracts verified");
}

console.log("PASS: All Edge Worker & Django Ninja API contracts verified.");
MJS
)

echo "==> [3/3] Enforcing mandatory telemetry governance (SSOT registry, zero wild events, zero dead emitters, zero PII)..."
"${PYTHON_BIN}" "${REPO_ROOT}/scripts/telemetry-governance-guard.py" --check --summary
