import { verifiedProductFixture } from "./fixtures/verified-product.mjs";
import { setClerkJwtVerifierForTests as installProductTestVerifier } from "../index.ts";
import assert from "node:assert/strict";
import { beforeEach, describe, it } from "node:test";

import {
  CANONICAL_TOPICS,
  GEMINI_DECISION_MODEL,
  buildAiGatewayDecisionsUrl,
  buildClassificationInputText,
  classifyArticleTopics,
  parseDecisionsResponse,
} from "../classify.ts";
import { handleWebExtract } from "../extract.ts";
import worker, { resetEdgeRateLimitStoreForTests } from "../index.ts";

describe("Gemini Decisions API (gemini-decision-1) Auto-Tagging Pipeline", () => {
  beforeEach(() => {
    resetEdgeRateLimitStoreForTests();
  });

  it("routes 100% through Cloudflare AI Gateway google-ai-studio BYOK with choice schema and selects top 1-2 calibrated tags", async () => {
    const originalFetch = globalThis.fetch;
    const calls = [];

    globalThis.fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push({ url, init });
      return Response.json({
        decisions: {
          primary_topic: {
            choice: "ai",
            confidence: 0.94,
            probabilities: {
              ai: 0.61,
              startups: 0.27,
              business: 0.08,
              tech: 0.03,
              science: 0.01,
            },
          },
        },
      });
    };

    try {
      const result = await classifyArticleTopics(
        {
          title: "How Small AI Startups Beat Hyperscalers on Vertical Workflows",
          content:
            "Founders building domain-specific language model products are winning enterprise contracts by focusing on evals, data flywheels, and distribution.",
        },
        {
          CF_ACCOUNT_ID: "acct-test-123",
          CF_AIG_GATEWAY_ID: "readerpod-ai-gateway",
          CF_AIG_TOKEN: "test-aig-token",
        }
      );

      assert.equal(calls.length, 1, "Should make exactly one Decisions API call");
      assert.equal(
        calls[0].url,
        "https://gateway.ai.cloudflare.com/v1/acct-test-123/readerpod-ai-gateway/google-ai-studio/v1beta/decisions"
      );
      const headers = calls[0].init?.headers ?? {};
      assert.equal(headers["cf-aig-authorization"], "Bearer test-aig-token");
      assert.equal(headers["x-goog-api-key"], undefined, "Must NEVER send raw x-goog-api-key");

      const sentBody = JSON.parse(String(calls[0].init?.body ?? "{}"));
      assert.equal(sentBody.model, GEMINI_DECISION_MODEL);
      assert.equal(sentBody.questions.primary_topic.type, "choice");
      assert.deepEqual(Object.keys(sentBody.questions.primary_topic.criteria), [...CANONICAL_TOPICS]);

      assert.equal(result.status, "ok");
      assert.equal(result.provider, "gemini_decisions");
      assert.equal(result.model, "gemini-decision-1");
      assert.equal(result.confidence, 0.94);
      assert.deepEqual(
        result.tags,
        ["ai", "startups"],
        "Must select winning choice plus 2nd choice >= 0.22"
      );
      assert.equal(result.scores.ai, 0.61);
      assert.equal(result.scores.startups, 0.27);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fails closed cleanly on 401/402/403/500 from Cloudflare AI Gateway with ZERO Vertex AI fallback calls", async () => {
    const originalFetch = globalThis.fetch;

    for (const status of [401, 402, 403, 500]) {
      let fetchCalls = 0;
      globalThis.fetch = async (input) => {
        fetchCalls += 1;
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        assert.ok(
          url.includes("/google-ai-studio/v1beta/decisions"),
          `Must only call Decisions API, got: ${url}`
        );
        return new Response(JSON.stringify({ error: "provider unavailable" }), { status });
      };

      try {
        const result = await classifyArticleTopics(
          { title: "Understanding Distributed Consensus", content: "Raft and Paxos trade-offs." },
          { CF_AIG_TOKEN: "test-aig-token" }
        );
        assert.equal(fetchCalls, 1, `HTTP ${status} must NOT trigger any fallback fetch`);
        assert.equal(result.status, "unavailable");
        assert.equal(result.provider, "gemini_decisions");
        assert.equal(result.error_code, `HTTP_${status}`);
        assert.deepEqual(result.tags, []);
      } finally {
        globalThis.fetch = originalFetch;
      }
    }
  });

  it("fails closed with zero network calls when CF_AIG_TOKEN is missing", async () => {
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async () => {
      fetchCalls += 1;
      throw new Error("Should not call fetch without CF_AIG_TOKEN");
    };

    try {
      const result = await classifyArticleTopics(
        { title: "The Economics of Subsea Cables", content: "Global bandwidth pricing." },
        {}
      );
      assert.equal(fetchCalls, 0);
      assert.equal(result.status, "unavailable");
      assert.equal(result.error_code, "MISSING_AIG_TOKEN");
      assert.deepEqual(result.tags, []);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("rejects non-canonical tags, filters secondary choices below 0.22, and caps to max 2 tags", () => {
    const parsed = parseDecisionsResponse(
      {
        decisions: {
          primary_topic: {
            choice: "classic-longform",
            confidence: 0.91,
            probabilities: {
              "not-a-real-topic": 0.99,
              "crypto-hype": 0.45,
              "classic-longform": 0.48,
              psychology: 0.26,
              culture: 0.23,
              philosophy: 0.19,
            },
          },
        },
      },
      0.22,
      2
    );

    assert.deepEqual(parsed.tags, ["classic-longform", "psychology"]);
    assert.equal(parsed.scores["not-a-real-topic"], undefined);
    assert.equal(parsed.scores["crypto-hype"], undefined);
    assert.equal(parsed.scores.philosophy, 0.19);
    assert.equal(parsed.confidence, 0.91);

    // When only 1 tag exceeds threshold, returns 1 tag
    const single = parseDecisionsResponse(
      {
        decisions: {
          primary_topic: {
            choice: "science",
            confidence: 0.96,
            probabilities: {
              science: 0.85,
              tech: 0.11,
              philosophy: 0.04,
            },
          },
        },
      },
      0.22,
      2
    );
    assert.deepEqual(single.tags, ["science"]);
  });

  it("truncates classification content input cleanly to <= 1200 chars", () => {
    const longContent = "word ".repeat(600);
    const inputText = buildClassificationInputText({
      title: "Long Essay",
      content: longContent,
    });
    assert.ok(inputText.startsWith("Title: Long Essay\n\n"));
    const bodyPart = inputText.slice("Title: Long Essay\n\n".length);
    assert.ok(bodyPart.length <= 1200, `Expected <= 1200 chars, got ${bodyPart.length}`);
  });

  it("supports CF_AI_GATEWAY_ACCOUNT_ID and CF_AI_GATEWAY_ID aliases in gateway URL builder", () => {
    const url = buildAiGatewayDecisionsUrl({
      CF_AI_GATEWAY_ACCOUNT_ID: "acct-alias",
      CF_AI_GATEWAY_ID: "gw-alias",
    });
    assert.equal(
      url,
      "https://gateway.ai.cloudflare.com/v1/acct-alias/gw-alias/google-ai-studio/v1beta/decisions"
    );
  });

  it("retires raw auto-tag uploads before touching content, classification or cache", async () => {
    const originalFetch = globalThis.fetch;
    let calls = 0;
    const rejectExternal = () => { calls++; throw new Error("unexpected external operation"); };
    globalThis.fetch = rejectExternal;
    try {
      for (const raw of [
        '{"title":"sentinel","content":"private","url":"readerpod-mail://gmail/test","max_tags":3}',
        '{"title":"sentinel","source":"public","summary":"unknown","url":"https://example.org/a"}',
        '{"title":"sentinel","content":"authorized text","access_state":"authorized_full"}',
        '{"title":"sentinel","content":"private","consent":true}',
        '{"title":"sentinel"}',
        'not-json',
      ]) {
        const req = new Request("https://api.readerpod.app/v1/articles/classify", {
          method: "POST", headers: { "Content-Type": "application/json" }, body: raw,
        });
        const response = await verifiedProductFixture(worker, installProductTestVerifier)(req, {
          CF_AIG_TOKEN: "offline-fixture",
          CONTENT_BUCKET: { get: rejectExternal, put: rejectExternal },
        }, { waitUntil: rejectExternal });
        assert.equal(response.status, 410);
        assert.equal(response.headers.get("cache-control"), "private, no-store");
        assert.deepEqual(await response.json(), { code: "RAW_CLASSIFICATION_RETIRED" });
        assert.equal(req.bodyUsed, false);
        assert.equal(calls, 0);
      }
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handleWebExtract attaches suggested_tags when Decisions API succeeds and omits it when unavailable", async () => {
    const originalFetch = globalThis.fetch;
    const sampleHtml = `<!doctype html>
      <html>
        <head><title>Why Central Banks Watch Core Services Inflation</title></head>
        <body>
          <article>
            <h1>Why Central Banks Watch Core Services Inflation</h1>
            <p>Monetary policy committees focus heavily on wage growth and shelter costs when setting benchmark interest rates.</p>
            <p>Historical tightening cycles show that services inflation is stickier than goods disinflation across advanced economies.</p>
          </article>
        </body>
      </html>`;

    // Case 1: Decisions API succeeds -> suggested_tags attached
    globalThis.fetch = async () =>
      Response.json({
        decisions: {
          primary_topic: {
            choice: "economics",
            confidence: 0.95,
            probabilities: {
              economics: 0.72,
              business: 0.23,
              culture: 0.05,
            },
          },
        },
      });

    try {
      const req1 = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://example.com/macro-inflation",
          html: sampleHtml,
        }),
      });
      const resp1 = await handleWebExtract(req1, { CF_AIG_TOKEN: "test-token" });
      assert.equal(resp1.status, 200);
      const payload1 = await resp1.json();
      assert.deepEqual(payload1.suggested_tags, ["economics", "business"]);

      // Case 2: Decisions API returns 402 -> fail closed, omit suggested_tags, extraction still succeeds
      globalThis.fetch = async () => new Response("Payment Required", { status: 402 });
      const req2 = new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://example.com/macro-inflation",
          html: sampleHtml,
        }),
      });
      const resp2 = await handleWebExtract(req2, { CF_AIG_TOKEN: "test-token" });
      assert.equal(resp2.status, 200);
      const payload2 = await resp2.json();
      assert.equal(payload2.suggested_tags, undefined);
      assert.ok(payload2.blocks.length >= 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
