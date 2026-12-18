import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import worker from "../index.ts";
import { handleWebExtract } from "../extract.ts";
import {
  drainLegacyPrewarmMessages,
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
  getDefaultEdgeBudgetGuard,
  isCloudflareGatewayEndpoint,
  resetDefaultEdgeBudgetGuard,
} from "../cost-budget-guard.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

const PRE_PROMO_MS = Date.parse("2026-12-15T00:00:00Z");
const POST_PROMO_MS = Date.parse("2027-01-02T00:00:00Z");

describe("Gate D Edge Cost Budget & Discover #11 Zero-Background-AI Hard Guards (Issue #32)", () => {
  it("retains the Browser reservation after dispatch when no document identity can be proved", async (test) => {
    const articleUrl = "https://example.com/readerpod-browser-budget-fixture";
    const browserUrl = "https://browser.example.com/content";
    resetDefaultEdgeBudgetGuard();
    test.after(resetDefaultEdgeBudgetGuard);

    let browserCalls = 0;
    test.mock.method(globalThis, "fetch", async (input) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url === articleUrl) {
        return new Response("<html><head><title>Fixture</title></head><body><p>Tiny.</p></body></html>", {
          headers: { "Content-Type": "text/html" },
        });
      }
      if (url === browserUrl) {
        browserCalls++;
        return Response.json({ success: true, result: "<article><p>UNVERIFIED_BROWSER_ONLY</p></article>" }, {
          headers: { "X-Browser-Ms-Used": "3500" },
        });
      }
      assert.fail("unexpected fixture fetch: " + url);
    });
    const response = await handleWebExtract(new Request("https://readerpod.example/v1/extract", {
      method: "POST",
      body: JSON.stringify({ url: articleUrl, force_refresh: true }),
    }), { CF_BROWSER_RUN_URL: browserUrl });

    assert.equal(browserCalls, 1);
    assert.doesNotMatch(await response.text(), /UNVERIFIED_BROWSER_ONLY/);
    const settled = getDefaultEdgeBudgetGuard().getAuditTrail()
      .filter((entry) => entry.skuId === "cloudflare:browser_run").at(-1);
    assert.equal(settled?.outcome, "retained_unknown_actual");
    assert.equal(settled.actualUnits, null);
    assert.ok(settled.grossMicroUsd > 0);
    assert.equal(settled.grossMicroUsd, settled.estimatedGrossMicroUsd);
  });

  it("EDGE_SKU_REGISTRY maintains 100% SSOT parity with backend/apps/core/provider_pricing_registry.json", () => {
    const registryPath = path.join(REPO_ROOT, "backend/apps/core/provider_pricing_registry.json");
    const backendRegistry = JSON.parse(fs.readFileSync(registryPath, "utf8"));
    assert.equal(backendRegistry.currency, "USD");
    assert.equal(backendRegistry.live_billing_status, "unknown_requires_readonly_billing_token");
    assert.equal(
      Object.keys(EDGE_SKU_REGISTRY).length,
      Object.keys(backendRegistry.skus).length,
      "EDGE_SKU_REGISTRY must project every SKU directly from provider_pricing_registry.json"
    );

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
      assert.equal(
        edgeSpec.maxConcurrency,
        pySpec.limits?.max_concurrency ?? null,
        `${skuId}: max_concurrency drift`
      );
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

    // Legacy HTTP endpoint returns 410 Gone and legacy queue consumer drains without invoking outbound fetch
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

  it("Concurrency cap, retry-after-refund idempotency, exception-safe reconcile, and bounded LRU eviction", () => {
    const guard = new EdgeBudgetAdmissionGuard({
      defaultLimits: {
        perActionMicroUsd: 100_000,
        globalMonthlyMicroUsd: 10_000_000,
        perProviderMonthlyMicroUsd: 10_000_000,
        maxConcurrency: 2,
      },
      maxAuditRecords: 40,
      maxSettledCache: 3,
      maxBucketEntries: 32,
    });

    // 1. Concurrency cap=2 admits 2 and rejects 3rd with 429 concurrency_limit_exceeded & 0 spend deducted
    const c1 = guard.reserve({
      skuId: "firecrawl:cloud",
      action: "extract:conc",
      userId: "u1",
      estimatedUnits: 1,
      allowPaidFallback: true,
      nowMs: PRE_PROMO_MS,
    });
    const c2 = guard.reserve({
      skuId: "firecrawl:cloud",
      action: "extract:conc",
      userId: "u2",
      estimatedUnits: 1,
      allowPaidFallback: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.throws(
      () =>
        guard.reserve({
          skuId: "firecrawl:cloud",
          action: "extract:conc",
          userId: "u3",
          estimatedUnits: 1,
          allowPaidFallback: true,
          nowMs: PRE_PROMO_MS,
        }),
      (err) =>
        err instanceof EdgeBudgetAdmissionError &&
        err.reason === "concurrency_limit_exceeded" &&
        err.httpStatus === 429
    );
    assert.equal(guard.getActiveConcurrency("firecrawl:cloud"), 2);

    // 2. Invalid reconcile inputs throw WITHOUT destroying or releasing the active reservation
    assert.throws(() => guard.reconcile(c1.reservationId, { actualUnits: -1, succeeded: true }));
    assert.throws(() => guard.reconcile(c1.reservationId, { actualGrossMicroUsd: -5, succeeded: true }));
    assert.equal(guard.getActiveConcurrency("firecrawl:cloud"), 2);

    // Release both slots via success + cancel refund
    guard.reconcile(c1.reservationId, { actualUnits: 1, succeeded: true, nowMs: PRE_PROMO_MS });
    guard.reconcile(c2.reservationId, { succeeded: false, cancelled: true, nowMs: PRE_PROMO_MS });
    assert.equal(guard.getActiveConcurrency("firecrawl:cloud"), 0);
    assert.equal(guard.getSpendSummary().grossSettledMicroUsd, 1000);

    // 3. Retry-safe idempotency: in-flight dedup, retry after refund re-meters, replay after success never double-charges
    const r1 = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:retry",
      userId: "u-retry",
      estimatedUnits: 10_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      idempotencyKey: "edge-idem-1",
      nowMs: PRE_PROMO_MS,
    });
    const r1Dup = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:retry",
      userId: "u-retry",
      estimatedUnits: 10_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      idempotencyKey: "edge-idem-1",
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(r1Dup.reservationId, r1.reservationId);
    assert.equal(guard.getActiveConcurrency("google_vertex_ai:gemini-3.8-flash"), 1);

    const rec1 = guard.reconcile(r1.reservationId, { succeeded: false, cancelled: true, nowMs: PRE_PROMO_MS });
    assert.equal(rec1.outcome, "refunded");

    // Retry with same idempotencyKey after refund gets a fresh metered reservation
    const r2 = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:retry",
      userId: "u-retry",
      estimatedUnits: 10_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      retryCount: 1,
      idempotencyKey: "edge-idem-1",
      nowMs: PRE_PROMO_MS,
    });
    assert.notEqual(r2.reservationId, r1.reservationId);
    const rec2 = guard.reconcile(r2.reservationId, { actualUnits: 8_000, succeeded: true, nowMs: PRE_PROMO_MS });
    assert.equal(rec2.outcome, "reconciled");
    assert.equal(rec2.grossMicroUsd, 1200);

    // Replay after success returns settled reservation with ZERO double-charge
    const r3 = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:retry",
      userId: "u-retry",
      estimatedUnits: 10_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      idempotencyKey: "edge-idem-1",
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(r3.reservationId, r2.reservationId);
    const rec3 = guard.reconcile(r3.reservationId, { actualUnits: 8_000, succeeded: true, nowMs: PRE_PROMO_MS });
    assert.equal(rec3.auditId, rec2.auditId);
    assert.equal(guard.getSpendSummary().grossSettledMicroUsd, 2200);

    // 4. Bounded LRU eviction never leaks memory or crashes reconcile
    for (let i = 0; i < 60; i += 1) {
      const r = guard.reserve({
        skuId: "firecrawl:cloud",
        action: `extract:lru-${i}`,
        userId: `u-${i}`,
        estimatedUnits: 1,
        allowPaidFallback: true,
        nowMs: PRE_PROMO_MS,
      });
      guard.reconcile(r.reservationId, { actualUnits: 1, succeeded: true, nowMs: PRE_PROMO_MS });
    }
    assert.equal(guard.getAuditTrail().length, 40);
    assert.equal(guard.getSpendSummary().activeReservationCount, 0);
  });

  it("Authorized cache hits bill $0 under kill-switch and $0 free-tier stays exempt after paid overshoot", () => {
    const guard = new EdgeBudgetAdmissionGuard({
      defaultLimits: { perActionMicroUsd: 10_000, perUserDailyMicroUsd: 1_000 },
    });
    const rPaid = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:overshoot",
      userId: "u-overshoot",
      estimatedUnits: 5_000,
      allowPaidFallback: true,
      trigger: "user_tap_translate",
      nowMs: PRE_PROMO_MS,
    });
    guard.reconcile(rPaid.reservationId, { actualGrossMicroUsd: 1_500, succeeded: true, nowMs: PRE_PROMO_MS });

    // Free $0 SKU still succeeds after paid cap overshoot
    const rFree = guard.reserve({
      skuId: "edge_tts:neural",
      action: "tts:free",
      userId: "u-overshoot",
      estimatedUnits: 2_000,
      trigger: "user_tap_tts",
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(rFree.reservedGrossMicroUsd, 0);
    guard.reconcile(rFree.reservationId, { actualUnits: 2_000, succeeded: true, nowMs: PRE_PROMO_MS });

    // Cache hit succeeds at $0 even while kill-switch is active
    guard.setKillSwitch("global", true);
    const rHit = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      action: "translate:hit",
      userId: "u-overshoot",
      estimatedUnits: 5_000,
      allowPaidFallback: false,
      trigger: "user_tap_translate",
      cacheHit: true,
      nowMs: PRE_PROMO_MS,
    });
    assert.equal(rHit.cacheHit, true);
    assert.equal(rHit.reservedGrossMicroUsd, 0);
    assert.equal(guard.getSpendSummary().grossSettledMicroUsd, 1_500);

    // Exact BigInt ceiling avoids FP rounding drift (e.g. 1000 * 150000 / 1000000 === 150, never 151)
    assert.equal(estimateEdgeCostMicroUsd("google_vertex_ai:gemini-3.8-flash", 1_000, PRE_PROMO_MS), 150);
    assert.equal(estimateEdgeCostMicroUsd("google_vertex_ai:gemini-3.8-flash", 1, PRE_PROMO_MS), 1);
  });

  it("Live Edge concurrent Jev admission prevents isolate oversell and cancelled summary streams refund cleanly", async () => {
    const { callJevSystemOne } = await import("../jev.ts");
    const { handleAISummarySseStream } = await import("../ai/summary.ts");

    resetDefaultEdgeBudgetGuard();
    try {
      // 1. Two concurrent Jev calls race for a $0.0001 monthly cap where each call estimates 2,000 tokens ($0.000084):
      //    EXACTLY 1 call must enter env.AI.run; the 2nd must fail closed on isolate inflight budget!
      let releaseFirst = () => {};
      const firstStarted = new Promise((resolve) => {
        releaseFirst = resolve;
      });
      let finishFirst = () => {};
      const allowFirstFinish = new Promise((resolve) => {
        finishFirst = resolve;
      });
      let aiCalls = 0;

      const env = {
        JEV_MONTHLY_BUDGET_USD: "0.0001",
        AI: {
          async run() {
            aiCalls += 1;
            releaseFirst();
            await allowFirstFinish;
            return {
              model: "jev-1.14.0",
              usage: { input_tokens: 2_000, output_tokens: 0 },
              answers: { keep: { type: "noul", noul: 0.9 } },
            };
          },
        },
      };

      const p1 = callJevSystemOne(
        env,
        { title: "Article 1" },
        { keep: { type: "noul", instructions: "Keep?" } },
        { estimatedInputTokens: 2_000, skipBudgetWrite: true, maxRetries: 0 }
      );
      await firstStarted;
      const p2 = callJevSystemOne(
        env,
        { title: "Article 2" },
        { keep: { type: "noul", instructions: "Keep?" } },
        { estimatedInputTokens: 2_000, skipBudgetWrite: true, maxRetries: 0 }
      );
      const out2 = await p2;
      finishFirst();
      const out1 = await p1;

      assert.equal(aiCalls, 1);
      assert.equal(out1.ok, true);
      assert.equal(out2.ok, false);
      assert.equal(out2.unavailableReason, "budget_exceeded");
      assert.equal(out2.errorDetail, "provider_monthly_budget_exceeded");
      assert.equal(getDefaultEdgeBudgetGuard().getActiveConcurrency("typesafe:jev-1.14.0"), 0);

      // 2. Cancelling a pre-admitted summary SSE stream before upstream fetch MUST refund and leave 0 active reservations
      const resp = handleAISummarySseStream({
        env: {}, // Missing CF_AIG_TOKEN -> stream errors before fetch runs
        systemInstruction: "Summarize",
        userPrompt: "Article text",
      });
      await resp.text();
      assert.equal(getDefaultEdgeBudgetGuard().getSpendSummary().activeReservationCount, 0);
    } finally {
      resetDefaultEdgeBudgetGuard();
    }
  });
});
