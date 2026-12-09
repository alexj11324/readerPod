import assert from "node:assert/strict";
import { beforeEach, describe, it } from "node:test";

import worker, {
  callVertexGeminiDetailed,
  checkEdgeRateLimit,
  extractInlineLocatorCitations,
  extractSuggestedFollowUps,
  handleCachedTtsSynthesize,
  handleLiveBlockTranslation,
  handleLiveCoReaderAsk,
  isTranslationQualityValid,
  resetClerkJwksCacheForTests,
  resetEdgeRateLimitStoreForTests,
  setClerkJwtVerifierForTests,
  stripJsonCodeFences,
  verifyOptionalEdgeAuth,
} from "../index.ts";
import { handleClassifyArticle } from "../classify.ts";
import { sha256Hex } from "../integrations.ts";

function createInMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        body: entry.bytes,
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
      let bytes;
      if (typeof value === "string") {
        bytes = new TextEncoder().encode(value);
      } else if (value instanceof ArrayBuffer) {
        bytes = new Uint8Array(value);
      } else if (ArrayBuffer.isView(value)) {
        bytes = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
      } else {
        bytes = new TextEncoder().encode(String(value));
      }
      store.set(key, { bytes, httpMetadata: options?.httpMetadata || {} });
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) {
        store.delete(k);
      }
    },
  };
}

function makeVertexSuccessResponse(text, groundingMetadata) {
  return Response.json({
    candidates: [
      {
        content: { parts: [{ text }] },
        ...(groundingMetadata ? { groundingMetadata } : {}),
      },
    ],
  });
}

describe("Edge AI Handlers, Prompt Grounding, Rate Limiting & Auth Middleware", () => {
  beforeEach(() => {
    resetEdgeRateLimitStoreForTests();
    resetClerkJwksCacheForTests();
    setClerkJwtVerifierForTests(null);
  });

  it("stripJsonCodeFences removes markdown json fences cleanly", () => {
    const fenced = "```json\n{\"translations\":[{\"locator_id\":\"b1\",\"translated_text\":\"你好\"}]}\n```";
    const parsed = JSON.parse(stripJsonCodeFences(fenced));
    assert.equal(parsed.translations[0].locator_id, "b1");
    assert.equal(parsed.translations[0].translated_text, "你好");
  });

  it("isTranslationQualityValid rejects untranslated English and over-summarized CJK", () => {
    const src =
      "Throughout the nineteenth century, maritime insurers in London developed actuarial tables covering seasonal monsoons and hull materials across four oceans.";
    assert.equal(isTranslationQualityValid(src, "The maritime insurers in London developed tables.", "zh-Hans"), false);
    assert.equal(isTranslationQualityValid(src, "伦敦保险业。", "zh-Hans"), false);
    assert.equal(
      isTranslationQualityValid(
        src,
        "在整个十九世纪，伦敦海事保险商编制了涵盖四大洋季节性季风与船体材料的精算表，为现代风险定价奠定了基础。",
        "zh-Hans"
      ),
      true
    );
  });

  it("handleLiveBlockTranslation translates blocks, strips fences, and retries failed blocks individually", async () => {
    const originalFetch = globalThis.fetch;
    let callCount = 0;

    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      assert.ok(target.includes("gateway.ai.cloudflare.com"), `Unexpected target: ${target}`);
      callCount += 1;
      if (callCount === 1) {
        // First batch call: b1 is valid Chinese, b2 is untranslated English (triggers retry)
        return makeVertexSuccessResponse(
          "```json\n" +
            JSON.stringify({
              translations: [
                { locator_id: "b1", translated_text: "独立思考的人会从第一性原理出发验证观点。" },
                { locator_id: "b2", translated_text: "This sentence remained untranslated in English." },
              ],
            }) +
            "\n```"
        );
      }
      // Second call: single-block strict retry succeeds
      return makeVertexSuccessResponse(
        JSON.stringify({
          translations: [
            { locator_id: "b2", translated_text: "这句话在单段落重试后被完整翻译为中文。" },
          ],
        })
      );
    };

    try {
      const req = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          target_lang: "zh-Hans",
          article_title: "How to Think for Yourself",
          blocks: [
            { locator_id: "b1", text: "Independent-minded people test ideas from first principles." },
            { locator_id: "b2", text: "This sentence requires a faithful Chinese translation without omissions." },
          ],
        }),
      });
      const resp = await handleLiveBlockTranslation(req, { CF_AIG_TOKEN: "test-token" });
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.target_lang, "zh-Hans");
      assert.equal(data.validated_count, 2);
      assert.equal(data.retried_count, 1);
      assert.equal(data.blocks.length, 2);
      assert.equal(data.blocks[0].locator_id, "b1");
      assert.equal(data.blocks[1].locator_id, "b2");
      assert.ok(data.blocks[1].translated_text.includes("单段落重试"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleLiveCoReaderAsk (summary mode) filters fabricated locator_ids and parses fenced JSON", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      makeVertexSuccessResponse(
        "```json\n" +
          JSON.stringify({
            answer_markdown: "Hyperscalers fund 70% of subsea fiber capacity.\n\n### Key Takeaways\n- Repair ships are scarce.",
            citations: [
              { locator_id: "s1", quoted_text: "Hyperscalers fund 70% of new capacity." },
              { locator_id: "fabricated_99", quoted_text: "Hallucinated block" },
            ],
          }) +
          "\n```"
      );

    try {
      const req = new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          article_title: "Subsea Cables",
          blocks: [{ locator_id: "s1", plain_text: "Hyperscalers fund 70% of new transoceanic fiber capacity." }],
        }),
      });
      const resp = await handleLiveCoReaderAsk(req, { CF_AIG_TOKEN: "test-token" }, true);
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.mode, "summary");
      assert.equal(data.grounding_used, false);
      assert.equal(data.citations.length, 1);
      assert.equal(data.citations[0].locator_id, "s1");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleLiveCoReaderAsk (Q&A mode) extracts inline [[locator_id]] citations, strips fabricated tags, parses <<<FOLLOW_UPS>>>, and returns grounding sources", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      makeVertexSuccessResponse(
        "Inference accounts for 68% of datacenter power [[b1]] [[fake_id]], while Section 230 governs platform liability.\n\n" +
          "<<<FOLLOW_UPS>>>\n" +
          "- How are hyperscalers reducing inference energy per token?\n" +
          "2. Does Section 230 protect AI-generated summaries in court?\n" +
          "* What grid upgrades are planned for 2027 AI clusters?\n" +
          "4. Extra fourth question that should be capped\n" +
          "<<<END_FOLLOW_UPS>>>",
        {
          webSearchQueries: ["Section 230 AI platforms"],
          groundingChunks: [
            { web: { uri: "https://example.org/section-230", title: "Section 230 Overview" } },
          ],
        }
      );

    try {
      const req = new Request("https://api.readerpod.app/v1/co-reader/co-reader/ask", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          article_title: "AI Inference",
          question: "How much power goes to inference and what is Section 230?",
          blocks: [{ locator_id: "b1", plain_text: "Inference accounts for 68% of aggregate AI datacenter power." }],
        }),
      });
      const resp = await handleLiveCoReaderAsk(req, { CF_AIG_TOKEN: "test-token" }, false);
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.mode, "qa");
      assert.equal(data.grounding_used, true);
      assert.equal(data.grounding_sources.length, 1);
      assert.equal(data.citations.length, 1);
      assert.equal(data.citations[0].locator_id, "b1");
      assert.equal(data.answer_markdown.includes("[[b1]]"), false);
      assert.equal(data.answer_markdown.includes("[[fake_id]]"), false);
      assert.equal(data.answer_markdown.includes("FOLLOW_UPS"), false);
      assert.equal(data.answer_markdown.includes("<<<"), false);
      assert.deepEqual(data.suggested_follow_ups, [
        "How are hyperscalers reducing inference energy per token?",
        "Does Section 230 protect AI-generated summaries in court?",
        "What grid upgrades are planned for 2027 AI clusters?",
      ]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("extractSuggestedFollowUps parses bullets/numbers, caps at 3, handles unclosed blocks, and strips all markers", () => {
    const withClosed =
      "主回答内容。\n\n<<<FOLLOW_UPS>>>\n- 第一问：为什么芯片功耗占比上升？\n2. 第二问：液冷方案的成本回收期多久？\n2. 第二问：液冷方案的成本回收期多久？\n* 第三问：国产算力集群如何应对供电瓶颈？\n- 第四问：应当被截断\n<<<END_FOLLOW_UPS>>>";
    const res1 = extractSuggestedFollowUps(withClosed);
    assert.equal(res1.cleanedMarkdown, "主回答内容。");
    assert.equal(res1.cleanedMarkdown.includes("FOLLOW_UPS"), false);
    assert.deepEqual(res1.followUps, [
      "第一问：为什么芯片功耗占比上升？",
      "第二问：液冷方案的成本回收期多久？",
      "第三问：国产算力集群如何应对供电瓶颈？",
    ]);

    const withUnclosed = "Answer body.\n\n<<<FOLLOW_UPS>>>\n1) First follow-up?\n- Second follow-up?";
    const res2 = extractSuggestedFollowUps(withUnclosed);
    assert.equal(res2.cleanedMarkdown, "Answer body.");
    assert.equal(res2.cleanedMarkdown.includes("<<<"), false);
    assert.deepEqual(res2.followUps, ["First follow-up?", "Second follow-up?"]);
  });

  it("handleLiveCoReaderAsk (Q&A JSON fallback mode) returns normalized suggested_follow_ups and strips stray markers", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      makeVertexSuccessResponse(
        JSON.stringify({
          answer_markdown: "Direct JSON answer.\n<<<END_FOLLOW_UPS>>>",
          citations: [{ locator_id: "b1", quoted_text: "Inference accounts for 68%" }],
          suggested_follow_ups: [
            "- How does quantization cut inference power?",
            "2. Which regions face the tightest grid bottlenecks?",
          ],
        })
      );

    try {
      const req = new Request("https://api.readerpod.app/v1/ai/coreader/ask", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          article_title: "AI Inference",
          question: "How much power goes to inference?",
          allow_external_context: false,
          blocks: [{ locator_id: "b1", plain_text: "Inference accounts for 68% of aggregate AI datacenter power." }],
        }),
      });
      const resp = await handleLiveCoReaderAsk(req, { CF_AIG_TOKEN: "test-token" }, false);
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.answer_markdown, "Direct JSON answer.");
      assert.equal(data.answer_markdown.includes("FOLLOW_UPS"), false);
      assert.deepEqual(data.suggested_follow_ups, [
        "How does quantization cut inference power?",
        "Which regions face the tightest grid bottlenecks?",
      ]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("extractInlineLocatorCitations deduplicates and caps at 3 citations", () => {
    const blocks = new Map([
      ["p1", "Paragraph one text."],
      ["p2", "Paragraph two text."],
      ["p3", "Paragraph three text."],
      ["p4", "Paragraph four text."],
    ]);
    const res = extractInlineLocatorCitations("A [[p1]] [[p1]] B [[p2]] C [[p3]] D [[p4]] E [[missing]]", blocks);
    assert.equal(res.citations.length, 3);
    assert.deepEqual(
      res.citations.map((c) => c.locator_id),
      ["p1", "p2", "p3"]
    );
    assert.equal(res.cleanedMarkdown.includes("[["), false);
  });

  it("checkEdgeRateLimit enforces sliding window 429 Retry-After and bypasses with valid X-Worker-Secret", async () => {
    const env = { EDGE_RATE_LIMIT_MAX_PER_MIN: "3", INTERNAL_WORKER_SECRET: "ops-secret-123" };
    const mkReq = (ip, secret) =>
      new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: {
          "CF-Connecting-IP": ip,
          ...(secret ? { "X-Worker-Secret": secret } : {}),
        },
      });

    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.10"), env, "extract", 1000), null);
    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.10"), env, "extract", 2000), null);
    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.10"), env, "extract", 3000), null);

    // 4th request within 60s window triggers 429
    const blocked = checkEdgeRateLimit(mkReq("203.0.113.10"), env, "extract", 4000);
    assert.ok(blocked, "Expected 429 Response");
    assert.equal(blocked.status, 429);
    assert.ok(Number(blocked.headers.get("Retry-After")) >= 1);
    assert.equal(blocked.headers.get("X-RateLimit-Remaining"), "0");
    const body = await blocked.json();
    assert.equal(body.code, "RATE_LIMIT_EXCEEDED");

    // Different IP is unaffected
    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.11"), env, "extract", 4000), null);

    // Trusted worker secret bypasses rate limit
    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.10", "ops-secret-123"), env, "extract", 4000), null);

    // Window slides open after 60s
    assert.equal(checkEdgeRateLimit(mkReq("203.0.113.10"), env, "extract", 62_000), null);
  });

  it("verifyOptionalEdgeAuth keeps preview iOS clients working while rejecting forged JWTs in strict mode, verifying real RS256 Clerk JWTs & rp_live_* tokens", async () => {
    const bucket = createInMemoryR2Bucket();
    const originalFetch = globalThis.fetch;

    // Generate a real ephemeral RSA-2048 RS256 keypair for deterministic WebCrypto JWT verification
    const keyPair = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"]
    );
    const publicJwk = await crypto.subtle.exportKey("jwk", keyPair.publicKey);
    const toB64Url = (buf) =>
      Buffer.from(buf).toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    const signJwt = async (payload, kid = "kid_test_1") => {
      const headerPart = toB64Url(JSON.stringify({ alg: "RS256", typ: "JWT", kid }));
      const payloadPart = toB64Url(JSON.stringify(payload));
      const sig = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        keyPair.privateKey,
        new TextEncoder().encode(`${headerPart}.${payloadPart}`)
      );
      return `${headerPart}.${payloadPart}.${toB64Url(new Uint8Array(sig))}`;
    };

    const jwksUrl = "https://clerk.getreaderpod.app/.well-known/jwks.json";
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === jwksUrl) {
        return Response.json({
          keys: [{ ...publicJwk, kid: "kid_test_1", use: "sig", alg: "RS256" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const openEnv = {
        INTERNAL_WORKER_SECRET: "sec-1",
        CONTENT_BUCKET: bucket,
        CLERK_ISSUER: "https://clerk.getreaderpod.app",
        CLERK_JWKS_URL: jwksUrl,
      };
      const strictEnv = {
        ...openEnv,
        WORKER_SHARED_SECRET: "shared-sec-2",
        EDGE_REQUIRE_AUTH: "true",
      };

      // Preview default: no auth header allowed
      const noAuth = new Request("https://api.readerpod.app/v1/extract", { method: "POST" });
      assert.equal((await verifyOptionalEdgeAuth(noAuth, openEnv)).ok, true);

      // Malformed Authorization header rejected even in preview mode
      const badAuth = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: "Bearer bad" },
      });
      const badRes = await verifyOptionalEdgeAuth(badAuth, openEnv);
      assert.equal(badRes.ok, false);
      if (!badRes.ok) assert.equal(badRes.response.status, 401);

      // Strict mode requires verified Bearer or X-Worker-Secret
      const strictNoAuth = await verifyOptionalEdgeAuth(noAuth, strictEnv);
      assert.equal(strictNoAuth.ok, false);
      if (!strictNoAuth.ok) assert.equal(strictNoAuth.response.status, 401);

      // Strict mode MUST reject forged unsigned JWTs and arbitrary non-JWT Bearer tokens!
      const forgedJwtReq = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: "Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1c2VyXzEiLCJleHAiOjk5OTk5OTk5OTl9.sig123456" },
      });
      const forgedRes = await verifyOptionalEdgeAuth(forgedJwtReq, strictEnv);
      assert.equal(forgedRes.ok, false);
      if (!forgedRes.ok) assert.equal(forgedRes.response.status, 401);

      const randomBearerReq = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: "Bearer arbitrary_opaque_token_123456" },
      });
      const randomRes = await verifyOptionalEdgeAuth(randomBearerReq, strictEnv);
      assert.equal(randomRes.ok, false);
      if (!randomRes.ok) assert.equal(randomRes.response.status, 401);

      // Strict mode accepts a cryptographically verified RS256 Clerk JWT
      const nowSec = Math.floor(Date.now() / 1000);
      const validJwt = await signJwt({
        sub: "user_1",
        iss: "https://clerk.getreaderpod.app",
        exp: nowSec + 3600,
        nbf: nowSec - 10,
      });
      const validBearer = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: `Bearer ${validJwt}` },
      });
      const validJwtRes = await verifyOptionalEdgeAuth(validBearer, strictEnv);
      assert.equal(validJwtRes.ok, true);
      if (validJwtRes.ok) {
        assert.equal(validJwtRes.userId, "user_1");
        assert.equal(validJwtRes.authType, "bearer");
      }

      // Expired RS256-signed JWT is rejected with 401 TOKEN_EXPIRED
      const expiredJwt = await signJwt({
        sub: "user_1",
        iss: "https://clerk.getreaderpod.app",
        exp: nowSec - 60,
      });
      const expiredRes = await verifyOptionalEdgeAuth(
        new Request("https://api.readerpod.app/v1/extract", {
          method: "POST",
          headers: { Authorization: `Bearer ${expiredJwt}` },
        }),
        strictEnv
      );
      assert.equal(expiredRes.ok, false);
      if (!expiredRes.ok) {
        assert.equal(expiredRes.response.status, 401);
        assert.equal((await expiredRes.response.json()).code, "TOKEN_EXPIRED");
      }

      // WORKER_SHARED_SECRET authenticates via X-Worker-Secret
      const workerSecretRes = await verifyOptionalEdgeAuth(
        new Request("https://api.readerpod.app/v1/extract", {
          method: "POST",
          headers: { "X-Worker-Secret": "shared-sec-2" },
        }),
        strictEnv
      );
      assert.equal(workerSecretRes.ok, true);
      if (workerSecretRes.ok) {
        assert.equal(workerSecretRes.trustedWorker, true);
        assert.equal(workerSecretRes.authType, "worker_secret");
      }

      // Invalid/unknown rp_live_* token is rejected with 401 even in preview mode
      const unknownApiTokenReq = new Request("https://getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: "Bearer rp_live_deadbeef1234567890abcdef" },
      });
      const unknownRes = await verifyOptionalEdgeAuth(unknownApiTokenReq, openEnv);
      assert.equal(unknownRes.ok, false);
      if (!unknownRes.ok) assert.equal(unknownRes.response.status, 401);

      // Valid R2-indexed rp_live_* token authenticates cleanly and resolves userId
      const validSecret = "rp_live_0123456789abcdef0123456789abcdef";
      const hash = await sha256Hex(validSecret);
      await bucket.put(
        `integrations/token-index/${hash}.json`,
        JSON.stringify({
          user_id: "user_pat_42",
          token_id: "tok_pat_1",
          prefix: validSecret.slice(0, 16),
          created_at: new Date().toISOString(),
        })
      );

      const validApiTokenReq = new Request("https://getreaderpod.app/v1/extract", {
        method: "POST",
        headers: { Authorization: `Bearer ${validSecret}` },
      });
      const validPatRes = await verifyOptionalEdgeAuth(validApiTokenReq, strictEnv);
      assert.equal(validPatRes.ok, true);
      if (validPatRes.ok) {
        assert.equal(validPatRes.userId, "user_pat_42");
        assert.equal(validPatRes.authType, "personal_api_token");
      }

      // Revoking (deleting from R2 token-index) immediately causes 401
      await bucket.delete(`integrations/token-index/${hash}.json`);
      const revokedPatRes = await verifyOptionalEdgeAuth(validApiTokenReq, strictEnv);
      assert.equal(revokedPatRes.ok, false);
      if (!revokedPatRes.ok) assert.equal(revokedPatRes.response.status, 401);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("worker.fetch exposes prompt_versions on /health and guards /v1/ops/canary", async () => {
    const healthResp = await worker.fetch(new Request("https://api.readerpod.app/health"), {}, {});
    assert.equal(healthResp.status, 200);
    const health = await healthResp.json();
    assert.equal(health.status, "ok");
    assert.ok(health.prompt_versions.translation);
    assert.ok(health.prompt_versions.folio_summary);
    assert.ok(health.prompt_versions.folio_qa);

    const getCanary = await worker.fetch(
      new Request("https://api.readerpod.app/v1/ops/canary", { method: "GET" }),
      { INTERNAL_WORKER_SECRET: "ops-secret" },
      {}
    );
    assert.equal(getCanary.status, 405);

    const unauthCanary = await worker.fetch(
      new Request("https://api.readerpod.app/v1/ops/canary", {
        method: "POST",
        headers: { "X-Worker-Secret": "wrong" },
      }),
      { INTERNAL_WORKER_SECRET: "ops-secret" },
      {}
    );
    assert.equal(unauthCanary.status, 401);
  });

  it("handleLiveBlockTranslation sends thinkingConfig.thinkingLevel === 'LOW' (never 'MINIMAL')", async () => {
    const originalFetch = globalThis.fetch;
    const seenThinkingLevels = [];

    globalThis.fetch = async (_input, init) => {
      const payload = JSON.parse(String(init?.body ?? "{}"));
      const level = payload?.generationConfig?.thinkingConfig?.thinkingLevel;
      seenThinkingLevels.push(level);
      assert.equal(level, "LOW", `Expected thinkingLevel LOW, got ${String(level)}`);
      assert.notEqual(level, "MINIMAL", "THINKING_LEVEL_MINIMAL is invalid for Vertex Gemini and must never be sent");
      return makeVertexSuccessResponse(
        JSON.stringify({
          translations: [
            { locator_id: "b1", translated_text: "清晰的系统思考能够显著降低长期工程风险。" },
          ],
        })
      );
    };

    try {
      const req = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          target_lang: "zh-Hans",
          article_title: "Systems Thinking",
          blocks: [{ locator_id: "b1", text: "Clear systems thinking significantly reduces long-term engineering risk." }],
        }),
      });
      const resp = await handleLiveBlockTranslation(req, { CF_AIG_TOKEN: "test-token" });
      assert.equal(resp.status, 200);
      assert.deepEqual(seenThinkingLevels, ["LOW"]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("callVertexGeminiDetailed retries transient HTTP 429 and 503 up to 2 times and does not retry HTTP 400", async () => {
    const originalFetch = globalThis.fetch;
    let attempts = 0;

    globalThis.fetch = async () => {
      attempts += 1;
      if (attempts === 1) {
        return new Response("RESOURCE_EXHAUSTED", {
          status: 429,
          headers: { "Retry-After": "0" },
        });
      }
      if (attempts === 2) {
        return new Response("UNAVAILABLE", {
          status: 503,
          headers: { "Retry-After": "0" },
        });
      }
      return makeVertexSuccessResponse("Recovered after transient errors");
    };

    try {
      const result = await callVertexGeminiDetailed(
        { CF_AIG_TOKEN: "test-token" },
        "System",
        "User",
        { thinkingLevel: "LOW" }
      );
      assert.equal(attempts, 3);
      assert.equal(result.text, "Recovered after transient errors");

      // Non-retryable 400 fails immediately without retrying
      let badReqAttempts = 0;
      globalThis.fetch = async () => {
        badReqAttempts += 1;
        return new Response("INVALID_ARGUMENT", { status: 400 });
      };
      await assert.rejects(
        () => callVertexGeminiDetailed({ CF_AIG_TOKEN: "test-token" }, "System", "User"),
        /Vertex AI HTTP 400/
      );
      assert.equal(badReqAttempts, 1);

      // Persistent 429 exhausts 1 initial + 2 retries = 3 attempts
      let exhaustedAttempts = 0;
      globalThis.fetch = async () => {
        exhaustedAttempts += 1;
        return new Response("RESOURCE_EXHAUSTED", {
          status: 429,
          headers: { "Retry-After": "0" },
        });
      };
      await assert.rejects(
        () => callVertexGeminiDetailed({ CF_AIG_TOKEN: "test-token" }, "System", "User"),
        /Vertex AI HTTP 429/
      );
      assert.equal(exhaustedAttempts, 3);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleLiveBlockTranslation caches blocks in R2 and serves 2nd call with fetchCalls === 1 and cache_hits === 1", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    let fetchCalls = 0;

    globalThis.fetch = async () => {
      fetchCalls += 1;
      return makeVertexSuccessResponse(
        JSON.stringify({
          translations: [
            { locator_id: "b1", translated_text: "持久的阅读软件应当保护读者的注意力，而非消耗它。" },
          ],
        })
      );
    };

    try {
      const payload = {
        target_lang: "zh-Hans",
        article_title: "Calm Software",
        blocks: [
          {
            locator_id: "b1",
            text: "Durable reading software should protect a reader's attention rather than consume it.",
          },
        ],
      };

      const req1 = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const resp1 = await handleLiveBlockTranslation(req1, {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      assert.equal(resp1.status, 200);
      assert.equal(resp1.headers.get("X-ReaderPod-Cache"), "MISS");
      const data1 = await resp1.json();
      assert.equal(data1.cache_hits, 0);
      assert.equal(data1.cache_misses, 1);
      assert.equal(fetchCalls, 1);

      // Second call with identical text (even different whitespace) hits R2 without calling Vertex AI
      const req2 = new Request("https://api.readerpod.app/v1/translations/blocks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...payload,
          blocks: [
            {
              locator_id: "b1",
              text: "  Durable reading software should protect a reader's   attention rather than consume it. ",
            },
          ],
        }),
      });
      const resp2 = await handleLiveBlockTranslation(req2, {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      assert.equal(resp2.status, 200);
      assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
      const data2 = await resp2.json();
      assert.equal(fetchCalls, 1);
      assert.equal(data2.cache_hits, 1);
      assert.equal(data2.cache_misses, 0);
      assert.equal(data2.blocks[0].translated_text, data1.blocks[0].translated_text);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleLiveCoReaderAsk (summary mode) caches in R2 and respects force_refresh", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    let fetchCalls = 0;

    globalThis.fetch = async () => {
      fetchCalls += 1;
      return makeVertexSuccessResponse(
        JSON.stringify({
          answer_markdown: `Executive summary #${fetchCalls}`,
          citations: [{ locator_id: "s1", quoted_text: "Subsea cables carry 99% of intercontinental traffic." }],
        })
      );
    };

    try {
      const makeSummaryReq = (extra = {}) =>
        new Request("https://api.readerpod.app/v1/co-reader/co-reader/summary", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            article_title: "Subsea Cables",
            response_language: "zh-Hans",
            blocks: [{ locator_id: "s1", plain_text: "Subsea cables carry 99% of intercontinental traffic." }],
            ...extra,
          }),
        });

      const resp1 = await handleLiveCoReaderAsk(
        makeSummaryReq(),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        true
      );
      const data1 = await resp1.json();
      assert.equal(data1.cached, false);
      assert.equal(fetchCalls, 1);

      const resp2 = await handleLiveCoReaderAsk(
        makeSummaryReq(),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        true
      );
      const data2 = await resp2.json();
      assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
      assert.equal(data2.cached, true);
      assert.equal(data2.answer_markdown, "Executive summary #1");
      assert.equal(fetchCalls, 1);

      const resp3 = await handleLiveCoReaderAsk(
        makeSummaryReq({ force_refresh: true }),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        true
      );
      const data3 = await resp3.json();
      assert.equal(data3.cached, false);
      assert.equal(data3.answer_markdown, "Executive summary #2");
      assert.equal(fetchCalls, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleCachedTtsSynthesize caches audio bytes in R2 and serves 2nd call with X-ReaderPod-Cache: HIT", async () => {
    const bucket = createInMemoryR2Bucket();
    let upstreamCalls = 0;
    const fakeAudio = new Uint8Array([0x49, 0x44, 0x33, 0x04, 0x00, 0x01, 0x02, 0x03]);

    const fakeUpstream = async () => {
      upstreamCalls += 1;
      return new Response(fakeAudio, {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    };

    const makeTtsReq = () =>
      new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          text: "Good reading software protects your attention.",
          provider: "edge_tts",
          voice_id: "en-US-AriaNeural",
        }),
      });

    const resp1 = await handleCachedTtsSynthesize(makeTtsReq(), { CONTENT_BUCKET: bucket }, undefined, fakeUpstream);
    assert.equal(resp1.status, 200);
    assert.equal(resp1.headers.get("X-ReaderPod-Cache"), "MISS");
    assert.equal(upstreamCalls, 1);
    assert.deepEqual(new Uint8Array(await resp1.arrayBuffer()), fakeAudio);

    const resp2 = await handleCachedTtsSynthesize(makeTtsReq(), { CONTENT_BUCKET: bucket }, undefined, fakeUpstream);
    assert.equal(resp2.status, 200);
    assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
    assert.equal(resp2.headers.get("Content-Type"), "audio/mpeg");
    assert.equal(upstreamCalls, 1);
    assert.deepEqual(new Uint8Array(await resp2.arrayBuffer()), fakeAudio);
  });

  it("handleCachedTtsSynthesize prioritizes Tier 1 Vercel AI Gateway fish-audio/s3-pro and caches in R2", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const fakeAudio = new Uint8Array([0x49, 0x44, 0x33, 0x04, 0x10, 0x20, 0x30, 0x40]);
    const fakeBase64 = Buffer.from(fakeAudio).toString("base64");
    let vercelCalls = 0;
    let upstreamCalls = 0;
    let capturedUrl = "";
    let capturedHeaders = {};

    globalThis.fetch = async (url, init) => {
      vercelCalls += 1;
      capturedUrl = String(url);
      capturedHeaders = init?.headers || {};
      return Response.json({ audio: fakeBase64, format: "mp3" });
    };

    const fakeUpstream = async () => {
      upstreamCalls += 1;
      return new Response(new Uint8Array([1, 2, 3]), { status: 200 });
    };

    try {
      const makeFishReq = () =>
        new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            text: "Hello Alex, this is Fish S3 Pro.",
            provider: "fish_audio",
            voice_id: "933563129e564b19a115bedd57b7406a",
          }),
        });

      const resp1 = await handleCachedTtsSynthesize(
        makeFishReq(),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        undefined,
        fakeUpstream
      );
      assert.equal(resp1.status, 200);
      assert.equal(resp1.headers.get("X-ReaderPod-Cache"), "MISS");
      assert.equal(resp1.headers.get("X-ReaderPod-TTS-Provider"), "vercel_fish_s3_pro");
      assert.match(capturedUrl, /\/custom-vercel-ai-gateway\/v4\/ai\/speech-model$/);
      assert.equal(capturedHeaders["ai-model-id"], "fish-audio/s3-pro");
      assert.equal(vercelCalls, 1);
      assert.equal(upstreamCalls, 0);
      assert.deepEqual(new Uint8Array(await resp1.arrayBuffer()), fakeAudio);

      const resp2 = await handleCachedTtsSynthesize(
        makeFishReq(),
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        undefined,
        fakeUpstream
      );
      assert.equal(resp2.status, 200);
      assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
      assert.equal(vercelCalls, 1);
      assert.equal(upstreamCalls, 0);
      assert.deepEqual(new Uint8Array(await resp2.arrayBuffer()), fakeAudio);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleCachedTtsSynthesize falls back Tier 1 -> Tier 2 (fish_audio_free) -> Tier 3 (edge_tts_fallback)", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    const edgeAudio = new Uint8Array([0x49, 0x44, 0x33, 0x09, 0x08, 0x07]);
    const upstreamProviders = [];

    globalThis.fetch = async () => new Response("upstream error", { status: 503 });

    const fakeUpstream = async (req) => {
      const body = JSON.parse(await req.text());
      upstreamProviders.push(body.provider);
      if (body.provider === "fish_audio") {
        return new Response("queue full", { status: 503 });
      }
      return new Response(edgeAudio, {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    };

    try {
      const req = new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          text: "Fallback test sentence.",
          provider: "fish_audio",
          voice_id: "933563129e564b19a115bedd57b7406a",
        }),
      });

      const resp = await handleCachedTtsSynthesize(
        req,
        { CF_AIG_TOKEN: "test-token", CONTENT_BUCKET: bucket },
        undefined,
        fakeUpstream
      );
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("X-ReaderPod-TTS-Provider"), "edge_tts_fallback");
      assert.deepEqual(upstreamProviders, ["fish_audio", "edge_tts"]);
      assert.deepEqual(new Uint8Array(await resp.arrayBuffer()), edgeAudio);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleClassifyArticle caches classification result in R2 on 2nd call", async () => {
    const originalFetch = globalThis.fetch;
    const bucket = createInMemoryR2Bucket();
    let fetchCalls = 0;

    globalThis.fetch = async () => {
      fetchCalls += 1;
      return Response.json({
        answers: {
          primary_topic: {
            choice: "ai",
            confidence: 0.94,
            probabilities: { ai: 0.94, tech: 0.31 },
          },
        },
      });
    };

    try {
      const makeClassifyReq = () =>
        new Request("https://api.readerpod.app/v1/articles/classify", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            title: "Scaling Laws for Neural Language Models",
            summary: "Empirical study of transformer compute budgets and loss curves.",
          }),
        });

      const resp1 = await handleClassifyArticle(makeClassifyReq(), {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      const data1 = await resp1.json();
      assert.equal(data1.status, "ok");
      assert.equal(data1.cached, false);
      assert.equal(fetchCalls, 1);

      const resp2 = await handleClassifyArticle(makeClassifyReq(), {
        CF_AIG_TOKEN: "test-token",
        CONTENT_BUCKET: bucket,
      });
      const data2 = await resp2.json();
      assert.equal(data2.status, "ok");
      assert.equal(data2.cached, true);
      assert.deepEqual(data2.tags, data1.tags);
      assert.equal(fetchCalls, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
