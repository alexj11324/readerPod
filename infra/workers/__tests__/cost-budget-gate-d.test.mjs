import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import worker from "../index.ts";
import {
  DISCOVER_AI_PREWARM_ENABLED,
  drainLegacyPrewarmMessages,
  enqueueDiscoverPrewarmUrls,
  prewarmDiscoverArticle,
} from "../discover-prewarm.ts";
import {
  DISCOVER_ALLOWED_SKUS,
  DISCOVER_CONTRACT,
  EDGE_SKU_REGISTRY,
  EdgeBudgetAdmissionError,
  EdgeBudgetAdmissionGuard,
  assertDiscoverCandidateBudget,
  assertDiscoverProviderAllowed,
  assertExplicitUserTriggerForAI,
  admitEdgeVertexCall,
  buildPrivacyScopedEdgeCacheKey,
  effectiveEdgeTier,
  estimateEdgeCostMicroUsd,
  isCloudflareGatewayEndpoint,
} from "../cost-budget-guard.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

const PRE_PROMO_MS = Date.parse("2026-12-15T00:00:00Z");
const POST_PROMO_MS = Date.parse("2027-01-02T00:00:00Z");

describe("Gate D Edge Cost Budget & Discover #11 Zero-Background-AI Hard Guards (Issue #32)", () => {
  it("EDGE_SKU_REGISTRY maintains 100% SSOT parity with backend/apps/core/provider_pricing_registry.json", () => {
    const registryPath = path.join(REPO_ROOT, "backend/apps/core/provider_pricing_registry.json");
    const backendRegistry = JSON.parse(fs.readFileSync(registryPath, "utf8"));
    assert.equal(backendRegistry.currency, "USD");
    assert.equal(backendRegistry.live_billing_status, "unknown_requires_readonly_billing_token");

    for (const [skuId, edgeSpec] of Object.entries(EDGE_SKU_REGISTRY)) {
      const pySpec = backendRegistry.skus[skuId];
      assert.ok(pySpec, `Edge SKU '${skuId}' missing from backend SSOT provider_pricing_registry.json`);
      assert.equal(edgeSpec.provider, pySpec.provider, `${skuId}: provider drift`);
      assert.equal(edgeSpec.modelId, pySpec.model_id, `${skuId}: model_id drift`);
      assert.equal(edgeSpec.billingTier, pySpec.billing_tier, `${skuId}: billing_tier drift`);
      assert.equal(edgeSpec.billingUnit, pySpec.billing_unit, `${skuId}: billing_unit drift`);
      assert.equal(edgeSpec.unitScale, pySpec.unit_scale, `${skuId}: unit_scale drift`);
      assert.equal(
        edgeSpec.unitPriceMicroUsd,
        pySpec.unit_price_microusd,
        `${skuId}: unit_price_microusd drift`
      );
      assert.equal(
        edgeSpec.postPromoUnitPriceMicroUsd,
        pySpec.post_promo_unit_price_microusd,
        `${skuId}: post_promo_unit_price_microusd drift`
      );
      assert.equal(edgeSpec.promoExpiresAt, pySpec.promo_expires_at, `${skuId}: promo_expires_at drift`);
      assert.equal(edgeSpec.approvalStatus, pySpec.approval_status, `${skuId}: approval_status drift`);
      assert.equal(edgeSpec.gatewayRequired, pySpec.gateway_required, `${skuId}: gateway_required drift`);
    }
  });

  it("Negative Gate: unregistered SKU, missing price, and unapproved SKU fail closed", () => {
    const guard = new EdgeBudgetAdmissionGuard();

    assert.throws(
      () =>
        guard.reserve({
          skuId: "openai:gpt-5-unregistered",
          action: "folio:qa",
          userId: "user-1",
          estimatedUnits: 1000,
          allowPaidFallback: true,
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "unknown_sku"
    );

    assert.throws(
      () =>
        guard.reserve({
          skuId: "xiaomi_mimo:mimo-v2.6-tts",
          action: "tts:stream",
          userId: "user-1",
          estimatedUnits: 1000,
          allowPaidFallback: true,
          trigger: "user_tap_tts",
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "unapproved_sku"
    );

    assert.throws(
      () =>
        guard.reserve({
          skuId: "exa:search",
          action: "discover:search",
          userId: "user-1",
          estimatedUnits: 1,
          allowPaidFallback: true,
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "missing_price"
    );

    assert.equal(estimateEdgeCostMicroUsd("xiaomi_mimo:mimo-v2.6-tts", 1000, PRE_PROMO_MS), null);
    assert.equal(estimateEdgeCostMicroUsd("nonexistent:sku", 1000, PRE_PROMO_MS), null);
  });

  it("Negative Gate: expired promotional free SKU auto-downgrades and fails closed", () => {
    const guard = new EdgeBudgetAdmissionGuard();
    const spec = EDGE_SKU_REGISTRY["vercel_ai_gateway:fish-audio/s3-pro"];

    assert.equal(effectiveEdgeTier(spec, PRE_PROMO_MS), "time_limited_free");
    assert.equal(effectiveEdgeTier(spec, POST_PROMO_MS), "paid");

    // Pre-promo free succeeds at 0 micro-USD
    const res = guard.reserve({
      skuId: "vercel_ai_gateway:fish-audio/s3-pro",
      action: "tts:stream",
      userId: "user-1",
      estimatedUnits: 5000,
      allowPaidFallback: false,
      trigger: "user_tap_tts",
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(res.reservedGrossMicroUsd, 0);
    guard.reconcile(res.reservationId, { actualUnits: 5000, succeeded: true, nowMs: PRE_PROMO_MS });

    // Post-promo fails closed when allowPaidFallback=false
    assert.throws(
      () =>
        guard.reserve({
          skuId: "vercel_ai_gateway:fish-audio/s3-pro",
          action: "tts:stream",
          userId: "user-1",
          estimatedUnits: 5000,
          allowPaidFallback: false,
          trigger: "user_tap_tts",
          nowMs: POST_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "promo_expired"
    );
  });

  it("Negative Gate: over-budget, retry storm, gateway bypass, and kill-switch fail closed", () => {
    const guard = new EdgeBudgetAdmissionGuard({
      defaultLimits: {
        globalMonthlyMicroUsd: 2000,
        perActionMicroUsd: 1500,
      },
    });

    // Two 1000-microUSD Firecrawl calls consume 2000 cap; 3rd fails closed (429)
    const r1 = guard.reserve({
      skuId: "firecrawl:cloud",
      action: "author:enrich",
      userId: "user-1",
      estimatedUnits: 1,
      allowPaidFallback: true,
      nowMs: PRE_PROMO_MS,
    });
    const r2 = guard.reserve({
      skuId: "firecrawl:cloud",
      action: "author:enrich",
      userId: "user-2",
      estimatedUnits: 1,
      allowPaidFallback: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.throws(
      () =>
        guard.reserve({
          skuId: "firecrawl:cloud",
          action: "author:enrich",
          userId: "user-3",
          estimatedUnits: 1,
          allowPaidFallback: true,
          nowMs: PRE_PROMO_MS,
        }),
      (err) =>
        err instanceof EdgeBudgetAdmissionError &&
        err.reason === "global_monthly_budget_exceeded" &&
        err.httpStatus === 429
    );

    // Refund both reservations so we can test retry storm & gateway bypass
    guard.reconcile(r1.reservationId, { succeeded: false, cancelled: true, nowMs: PRE_PROMO_MS });
    guard.reconcile(r2.reservationId, { succeeded: false, cancelled: true, nowMs: PRE_PROMO_MS });
    assert.equal(guard.getSpendSummary().grossSettledMicroUsd, 0);

    // Retry storm rejected
    assert.throws(
      () =>
        guard.reserve({
          skuId: "firecrawl:cloud",
          action: "author:enrich",
          estimatedUnits: 1,
          allowPaidFallback: true,
          retryCount: 4, // > maxRetries=1
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "retry_limit_exceeded"
    );

    // Direct gateway bypass rejected
    assert.equal(
      isCloudflareGatewayEndpoint("https://gateway.ai.cloudflare.com/v1/acc/gw/compat"),
      true
    );
    assert.equal(isCloudflareGatewayEndpoint("https://api.firecrawl.dev/v2/scrape"), false);
    assert.throws(
      () =>
        guard.reserve({
          skuId: "firecrawl:cloud",
          action: "author:enrich",
          estimatedUnits: 1,
          allowPaidFallback: true,
          routedViaGateway: true,
          gatewayEndpoint: "https://api.firecrawl.dev/v2/scrape",
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "gateway_bypass_detected"
    );

    // Kill-switch blocks all calls immediately
    guard.setKillSwitch("global", true);
    assert.throws(
      () =>
        guard.reserve({
          skuId: "direct_http:beautifulsoup",
          action: "extract:http",
          estimatedUnits: 1,
          nowMs: PRE_PROMO_MS,
        }),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "kill_switch_active"
    );
  });

  it("Cache-hit bills 0 micro-USD, reconcile is idempotent, and unknown actual retains estimate", () => {
    const guard = new EdgeBudgetAdmissionGuard();

    const hit = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:blocks",
      userId: "user-1",
      estimatedUnits: 10_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      cacheHit: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(hit.reservedGrossMicroUsd, 0);
    const hitAudit = guard.reconcile(hit.reservationId, {
      actualUnits: 10_000,
      succeeded: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(hitAudit.outcome, "cache_hit_zero_bill");
    assert.equal(hitAudit.grossMicroUsd, 0);

    // Succeeded call with unknown actuals retains conservative estimate
    const res = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:blocks",
      userId: "user-1",
      estimatedUnits: 10_000, // 1,500 microUSD
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      nowMs: PRE_PROMO_MS,
    });
    const unk = guard.reconcile(res.reservationId, { succeeded: true, nowMs: PRE_PROMO_MS });
    const dup = guard.reconcile(res.reservationId, {
      succeeded: false,
      cancelled: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(unk.outcome, "retained_unknown_actual");
    assert.equal(unk.grossMicroUsd, 1500);
    assert.equal(dup.auditId, unk.auditId);
    assert.equal(guard.getSpendSummary().grossSettledMicroUsd, 1500);
  });

  it("Discover #11 Hard Contract: 420-700 candidate cap, Jev sole default paid model, 0 implicit AI & 0 prewarm spy calls", async () => {
    assert.equal(DISCOVER_AI_PREWARM_ENABLED, false);
    assert.equal(DISCOVER_CONTRACT.dailyCandidateMin, 420);
    assert.equal(DISCOVER_CONTRACT.dailyCandidateMax, 700);
    assert.equal(DISCOVER_CONTRACT.soleDefaultPaidSku, "typesafe:jev-1.14.0");
    assert.equal(DISCOVER_ALLOWED_SKUS.has("typesafe:jev-1.14.0"), true);

    assert.equal(assertDiscoverCandidateBudget(420).withinTargetBand, true);
    assert.equal(assertDiscoverCandidateBudget(700).withinTargetBand, true);
    assert.throws(
      () => assertDiscoverCandidateBudget(701),
      (err) => err instanceof EdgeBudgetAdmissionError && err.reason === "discover_policy_violation"
    );

    // Jev is allowed within cap; background AI / paid search are rejected
    assert.equal(
      assertDiscoverProviderAllowed("typesafe:jev-1.14.0", {
        estimatedCostMicroUsd: 50_000,
        budgetCapMicroUsd: 5_000_000,
      }).modelId,
      "jev-1.14.0"
    );
    for (const forbidden of [
      "google_vertex_ai:gemini-3.8-flash",
      "google_vertex_ai:gemini-3.8-flash-batch",
      "cloudflare_ai_gateway:gemini-2.5-flash",
      "edge_tts:neural",
      "vercel_ai_gateway:fish-audio/s3-pro",
      "vercel_ai_gateway:fish-audio/transcribe-2-pro",
      "firecrawl:cloud",
      "exa:search",
      "apify:actor",
    ]) {
      assert.throws(
        () => assertDiscoverProviderAllowed(forbidden),
        (err) =>
          err instanceof EdgeBudgetAdmissionError && err.reason === "discover_policy_violation"
      );
    }

    // Save/open/scroll/refresh/sync/cron/queue_prewarm MUST trigger 0 generative AI calls
    for (const trigger of ["save", "open", "scroll", "refresh", "sync", "cron", "queue_prewarm"]) {
      assert.throws(
        () => assertExplicitUserTriggerForAI(trigger, "translation"),
        (err) =>
          err instanceof EdgeBudgetAdmissionError && err.reason === "implicit_ai_trigger_forbidden"
      );
    }
    assert.doesNotThrow(() => assertExplicitUserTriggerForAI("user_tap_translate", "translation"));
    assert.doesNotThrow(() => assertExplicitUserTriggerForAI("user_tap_folio", "folio"));
    assert.doesNotThrow(() => assertExplicitUserTriggerForAI("user_request_entity_resolve", "translation"));

    const entityAdmission = admitEdgeVertexCall(undefined, {
      action: "entity:resolve_domain",
      promptChars: 240,
      endpoint: "https://gateway.ai.cloudflare.com/v1/account/gateway/google-vertex-ai/v1/projects/project/locations/global/publishers/google/models/gemini-3.8-flash:generateContent",
      trigger: "user_request_entity_resolve",
      nowMs: PRE_PROMO_MS,
    });
    entityAdmission.guard.reconcile(entityAdmission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: "test_cleanup",
      nowMs: PRE_PROMO_MS,
    });

    // Spy injection across prewarm helpers, HTTP endpoint, and legacy queue consumer
    let spyInvocations = 0;
    const spyHandler = async () => {
      spyInvocations += 1;
      return new Response("forbidden spy execution", { status: 500 });
    };

    const prewarmRes = await prewarmDiscoverArticle("https://example.com/long-essay", undefined, {
      extract: spyHandler,
      summarize: spyHandler,
      translate: spyHandler,
      synthesizeTts: spyHandler,
    });
    assert.equal(prewarmRes.status, "disabled_by_policy");

    const queueSpy = {
      async send() {
        spyInvocations += 1;
      },
    };
    const enqRes = await enqueueDiscoverPrewarmUrls(
      ["https://example.com/a", "https://example.com/b"],
      { IMPORT_QUEUE: queueSpy }
    );
    assert.equal(enqRes.enqueued, 0);

    const httpResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/ops/discover/prewarm", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: "https://example.com/a" }),
      }),
      {},
      { waitUntil() {} }
    );
    assert.equal(httpResp.status, 410);

    let acked = 0;
    drainLegacyPrewarmMessages([
      {
        body: {
          kind: "discover_prewarm",
          url: "https://example.com/legacy",
          idempotencyKey: "k1",
          enqueuedAt: "2026-12-08T00:00:00Z",
        },
        ack() {
          acked += 1;
        },
      },
    ]);
    assert.equal(acked, 1);
    assert.equal(spyInvocations, 0);
  });

  it("Zone C private cache key fails closed when ownerUserId is missing and isolates distinct users", async () => {
    await assert.rejects(
      () =>
        buildPrivacyScopedEdgeCacheKey({
          namespace: "translation",
          contentId: "art-priv-1",
          contentVersion: 1,
          language: "zh-Hans",
          modelOrVoice: "gemini-3.8-flash",
          visibilityZone: "private",
          ownerUserId: "",
        }),
      (err) => err instanceof EdgeBudgetAdmissionError
    );

    const k1 = await buildPrivacyScopedEdgeCacheKey({
      namespace: "translation",
      contentId: "art-priv-1",
      contentVersion: 1,
      language: "zh-Hans",
      modelOrVoice: "gemini-3.8-flash",
      visibilityZone: "private",
      ownerUserId: "user-alice",
    });
    const k2 = await buildPrivacyScopedEdgeCacheKey({
      namespace: "translation",
      contentId: "art-priv-1",
      contentVersion: 1,
      language: "zh-Hans",
      modelOrVoice: "gemini-3.8-flash",
      visibilityZone: "private",
      ownerUserId: "user-bob",
    });
    assert.notEqual(k1, k2);
    assert.ok(k1.includes("zone_c:user:user-alice"));
    assert.ok(k2.includes("zone_c:user:user-bob"));
  });

  it("Live Edge entrypoints (index.ts, extract.ts, jev.ts) actively enforce COST_KILL_SWITCH with 0 outbound fetches", async () => {
    const { handleLiveBlockTranslation, handleLiveCoReaderAsk } = await import("../index.ts");
    const { handleWebExtract } = await import("../extract.ts");
    const { callJevSystemOne } = await import("../jev.ts");

    let fetchCalls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      // Allow stage-1 thin HTML response for extract.ts so Stage 3 paid fallback is actually reached
      if (target.includes("paywalled-example.nytimes.com")) {
        return new Response("<html><head><title>Short</title></head><body><p>Tiny.</p></body></html>", {
          status: 200,
          headers: { "Content-Type": "text/html" },
        });
      }
      fetchCalls += 1;
      return new Response("should not be called when COST_KILL_SWITCH=true", { status: 500 });
    };

    try {
      // 1. Live translation endpoint fails closed with HTTP 503 & 0 upstream Vertex fetches
      const trResp = await handleLiveBlockTranslation(
        new Request("https://api.getreaderpod.app/v1/translations/blocks", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            target_lang: "zh-Hans",
            blocks: [{ locator_id: "b1", text: "Hello world translation." }],
          }),
        }),
        { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true" }
      );
      assert.equal(trResp.status, 503);
      const trJson = await trResp.json();
      assert.equal(trJson.code, "KILL_SWITCH_ACTIVE");

      // 2. Live Folio Q&A endpoint fails closed with HTTP 503 & 0 upstream Vertex fetches
      const folioResp = await handleLiveCoReaderAsk(
        new Request("https://api.getreaderpod.app/v1/co-reader/co-reader/ask", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            article_title: "Test",
            question: "What is the thesis?",
            blocks: [{ locator_id: "b1", plain_text: "Thesis text." }],
          }),
        }),
        { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true" },
        false
      );
      assert.equal(folioResp.status, 503);
      const folioJson = await folioResp.json();
      assert.equal(folioJson.code, "KILL_SWITCH_ACTIVE");

      // 2a. Vercel UI Message Stream Q&A negotiation also fails closed before any /compat outbound fetch
      const folioUiResp = await handleLiveCoReaderAsk(
        new Request("https://api.getreaderpod.app/v1/co-reader/co-reader/ask", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Accept: "text/event-stream",
            "X-ReaderPod-AI-Protocol": "vercel-ui-v1",
          },
          body: JSON.stringify({
            article_title: "Test",
            question: "What is the thesis?",
            blocks: [{ locator_id: "b1", plain_text: "Thesis text." }],
          }),
        }),
        { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true" },
        false
      );
      assert.equal(folioUiResp.status, 503);
      const folioUiJson = await folioUiResp.json();
      assert.equal(folioUiJson.code, "KILL_SWITCH_ACTIVE");

      // 2b. AI SDK structured Folio Summary SSE also fails closed before any /compat outbound fetch
      const summaryResp = await handleLiveCoReaderAsk(
        new Request("https://api.getreaderpod.app/v1/co-reader/co-reader/summary", {
          method: "POST",
          headers: { "Content-Type": "application/json", Accept: "text/event-stream" },
          body: JSON.stringify({
            article_title: "Test",
            blocks: [{ locator_id: "b1", plain_text: "Thesis text." }],
          }),
        }),
        { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true" },
        true
      );
      assert.equal(summaryResp.status, 503);
      const summaryJson = await summaryResp.json();
      assert.equal(summaryJson.code, "KILL_SWITCH_ACTIVE");

      // 4. Live extract Stage 3 paid fallback blocked by COST_KILL_SWITCH even with ALLOW_PAID_EXTRACTION_FALLBACK=true
      const extResp = await handleWebExtract(
        new Request("https://api.getreaderpod.app/v1/extract", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: "https://paywalled-example.nytimes.com/2026/12/test" }),
        }),
        {
          EXA_API_KEY: "exa-should-not-run",
          FIRECRAWL_API_KEY: "fc-should-not-run",
          ALLOW_PAID_EXTRACTION_FALLBACK: "true",
          COST_KILL_SWITCH: "true",
        }
      );
      assert.equal(extResp.status, 200);
      const extJson = await extResp.json();
      assert.ok(extJson.skipped_providers.includes("exa_contents"));
      assert.ok(extJson.skipped_providers.includes("firecrawl"));

      // 5. Live TTS endpoint (fish_audio & xiaomi_mimo) blocked by COST_KILL_SWITCH with 0 outbound fetches
      const { handleCachedTtsSynthesize } = await import("../index.ts");
      for (const [provider, voiceId] of [
        ["fish_audio", "fish_en_aria"],
        ["xiaomi_mimo", "Chloe"],
      ]) {
        const ttsResp = await handleCachedTtsSynthesize(
          new Request("https://api.getreaderpod.app/v1/reader-audio/audio/synthesize", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ text: "Kill switch TTS verification.", provider, voice_id: voiceId }),
          }),
          { CF_AIG_TOKEN: "test-token", COST_KILL_SWITCH: "true", EDGE_MIMO_TTS_APPROVED: "true" }
        );
        assert.equal(ttsResp.status, 503);
        const ttsJson = await ttsResp.json();
        assert.equal(ttsJson.code, "KILL_SWITCH_ACTIVE");
      }

      // 6. Live TypeSafe Jev call blocked by COST_KILL_SWITCH with 0 AI.run / fetch calls
      let aiBindingCalls = 0;
      const jevOut = await callJevSystemOne(
        {
          COST_KILL_SWITCH: "true",
          AI: {
            async run() {
              aiBindingCalls += 1;
              return {};
            },
          },
        },
        { title: "Example essay" },
        {
          keep: { type: "noul", instructions: "Worth reading?" },
        }
      );
      assert.equal(jevOut.ok, false);
      assert.equal(jevOut.unavailableReason, "budget_exceeded");
      assert.equal(jevOut.errorDetail, "kill_switch_active");
      assert.equal(aiBindingCalls, 0);
      assert.equal(fetchCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
