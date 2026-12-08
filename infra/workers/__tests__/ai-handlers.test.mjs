import assert from "node:assert/strict";
import { beforeEach, describe, it } from "node:test";

import worker, {
  checkEdgeRateLimit,
  extractInlineLocatorCitations,
  handleLiveBlockTranslation,
  handleLiveCoReaderAsk,
  isTranslationQualityValid,
  resetEdgeRateLimitStoreForTests,
  stripJsonCodeFences,
  verifyOptionalEdgeAuth,
} from "../index.ts";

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

  it("handleLiveCoReaderAsk (Q&A mode) extracts inline [[locator_id]] citations, strips fabricated tags, and returns grounding sources", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      makeVertexSuccessResponse(
        "Inference accounts for 68% of datacenter power [[b1]] [[fake_id]], while Section 230 governs platform liability.",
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

  it("verifyOptionalEdgeAuth keeps preview iOS clients working while rejecting malformed headers and enforcing strict mode when enabled", () => {
    const openEnv = { INTERNAL_WORKER_SECRET: "sec-1" };
    const strictEnv = { INTERNAL_WORKER_SECRET: "sec-1", EDGE_REQUIRE_AUTH: "true" };

    // Preview default: no auth header allowed
    const noAuth = new Request("https://api.readerpod.app/v1/extract", { method: "POST" });
    assert.equal(verifyOptionalEdgeAuth(noAuth, openEnv).ok, true);

    // Malformed Authorization header rejected even in preview mode
    const badAuth = new Request("https://api.readerpod.app/v1/extract", {
      method: "POST",
      headers: { Authorization: "Bearer bad" },
    });
    const badRes = verifyOptionalEdgeAuth(badAuth, openEnv);
    assert.equal(badRes.ok, false);
    if (!badRes.ok) assert.equal(badRes.response.status, 401);

    // Strict mode requires Bearer or X-Worker-Secret
    const strictNoAuth = verifyOptionalEdgeAuth(noAuth, strictEnv);
    assert.equal(strictNoAuth.ok, false);
    if (!strictNoAuth.ok) assert.equal(strictNoAuth.response.status, 401);

    const validBearer = new Request("https://api.readerpod.app/v1/extract", {
      method: "POST",
      headers: { Authorization: "Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1c2VyXzEifQ.sig123456" },
    });
    assert.equal(verifyOptionalEdgeAuth(validBearer, strictEnv).ok, true);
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
});
