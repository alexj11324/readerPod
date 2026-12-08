#!/usr/bin/env bash
set -euo pipefail

# ReaderPod P0-6: Client–Server API Contract Gate
# 1) Exports & validates Django Ninja OpenAPI 3.1.0 schema (paths & required routes).
# 2) Validates golden JSON response schemas for Edge Worker endpoints consumed by iOS:
#    - POST /v1/extract
#    - GET  /v1/authors/resolve
#    - POST /v1/translations/blocks
#    - POST /v1/co-reader/co-reader/ask
#    - POST /v1/co-reader/co-reader/summary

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

echo "==> [1/2] Exporting & validating Django Ninja OpenAPI schema..."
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

echo "==> [2/2] Validating Edge Worker JSON response contracts (hermetic offline)..."
(
  cd "${REPO_ROOT}/infra"
  node --import ./workers/__tests__/ts-loader.mjs - <<'MJS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

import { handleWebExtract } from "./workers/extract.ts";
import { handleAuthorResolve } from "./workers/authors.ts";
import {
  handleLiveBlockTranslation,
  handleLiveCoReaderAsk,
} from "./workers/index.ts";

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
    ],
    "POST /v1/extract"
  );
  assert.ok(Array.isArray(data.authors), "POST /v1/extract: authors must be array");
  assert.ok(Array.isArray(data.blocks) && data.blocks.length > 0, "POST /v1/extract: blocks must be non-empty array");
  assertKeys(data.blocks[0], ["locator_id", "block_type", "plain_text"], "POST /v1/extract blocks[0]");
  assertKeys(
    data.quality_signals,
    ["raw_img_count", "extracted_image_count", "has_cover_image", "word_count", "image_retention_ratio"],
    "POST /v1/extract quality_signals"
  );
  console.log("  ✔ POST /v1/extract contract verified");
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

// 3. POST /v1/translations/blocks contract
{
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () =>
    Response.json({
      candidates: [
        {
          content: {
            parts: [
              {
                text: JSON.stringify({
                  translations: [{ locator_id: "b1", translated_text: "这是一个用于契约验证的中文段落。" }],
                }),
              },
            ],
          },
        },
      ],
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
    const isSearch = Array.isArray(body.tools);
    if (isSearch) {
      return Response.json({
        candidates: [
          {
            content: { parts: [{ text: "Edge caching cuts p95 latency to 42ms [[b1]]." }] },
            groundingMetadata: {
              webSearchQueries: ["edge caching latency"],
              groundingChunks: [{ web: { uri: "https://example.org/edge", title: "Edge Caching" } }],
            },
          },
        ],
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
    console.log("  ✔ POST /v1/co-reader/* (ask & summary) contracts verified");
  } finally {
    globalThis.fetch = originalFetch;
  }
}

console.log("PASS: All Edge Worker & Django Ninja API contracts verified.");
MJS
)
