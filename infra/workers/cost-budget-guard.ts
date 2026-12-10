/**
 * Edge Cost Budget, SKU Fail-Closed Admission & Discover #11 Zero-Background-AI Guard.
 *
 * Mirrors `backend/apps/core/provider_pricing_registry.json` and
 * `backend/apps/core/provider_governance.py` (ADR 0006, Issue #11, Issue #32).
 *
 * Non-negotiable invariants:
 * - Integer micro-USD accounting (`1 USD = 1_000_000 microusd`), currency = USD.
 * - Unregistered SKU, missing price (`null`), expired promo without approval,
 *   unapproved SKU, kill-switch active, gateway bypass, retry storm, or budget
 *   exhaustion MUST fail closed before any outbound fetch.
 * - Discover V2 (#11): 420-700 daily raw candidate budget, `typesafe:jev-1.14.0` is
 *   the sole default paid model (budget-capped), ZERO background translation/summary/
 *   TTS/STT/embedding/paid-search pre-warming, save/open/scroll/refresh/sync trigger
 *   0 implicit AI calls, and authorized cache hits bill 0 micro-USD.
 * - Zone B/C private cache keys MUST bind a non-empty `ownerUserId` (fail-closed).
 */

import { sha256Hex } from "./r2-cache";

export const MICROUSD_PER_USD = 1_000_000 as const;
export const CURRENCY_USD = "USD" as const;

export type EdgeBillingTier =
  | "zero_unit_cost"
  | "time_limited_free"
  | "credit_covered"
  | "paid"
  | "unknown";

export type EdgeBillingUnit =
  | "token_input"
  | "token_output"
  | "token_cached"
  | "char"
  | "second"
  | "minute"
  | "request"
  | "credit"
  | "cpu_ms"
  | "gb_s"
  | "r2_class_a"
  | "r2_class_b"
  | "storage_gb_month";

export type EdgeApprovalStatus =
  | "approved_free_first"
  | "approved_capped_paid"
  | "disabled_by_default"
  | "unapproved";

export type EdgeBudgetRejectionReason =
  | "unknown_sku"
  | "missing_price"
  | "promo_expired"
  | "unapproved_sku"
  | "paid_fallback_disallowed"
  | "kill_switch_active"
  | "gateway_bypass_detected"
  | "action_budget_exceeded"
  | "user_daily_budget_exceeded"
  | "user_monthly_budget_exceeded"
  | "global_daily_budget_exceeded"
  | "global_monthly_budget_exceeded"
  | "provider_monthly_budget_exceeded"
  | "input_limit_exceeded"
  | "output_limit_exceeded"
  | "audio_limit_exceeded"
  | "retry_limit_exceeded"
  | "timeout_limit_exceeded"
  | "discover_policy_violation"
  | "implicit_ai_trigger_forbidden"
  | "invalid_estimate";

export interface EdgeSkuPricingSpec {
  readonly skuId: string;
  readonly provider: string;
  readonly modelId: string;
  readonly capability: string;
  readonly billingTier: EdgeBillingTier;
  readonly billingUnit: EdgeBillingUnit;
  readonly unitScale: number;
  readonly currency: typeof CURRENCY_USD;
  readonly unitPriceMicroUsd: number | null;
  readonly postPromoUnitPriceMicroUsd: number | null;
  readonly promoExpiresAt: string | null;
  readonly approvalStatus: EdgeApprovalStatus;
  readonly commercialTermsVerified: boolean;
  readonly gatewayRequired: boolean;
  readonly maxRetries: number;
  readonly timeoutSeconds: number;
  readonly maxInputUnits: number | null;
  readonly maxOutputUnits: number | null;
  readonly maxAudioSeconds: number | null;
}

export const DISCOVER_CONTRACT = {
  cadenceHours: 24,
  dailyCandidateMin: 420,
  dailyCandidateMax: 700,
  soleDefaultPaidSku: "typesafe:jev-1.14.0",
  zeroBackgroundAi: true,
} as const;

export const DISCOVER_ALLOWED_SKUS: ReadonlySet<string> = new Set([
  "direct_http:beautifulsoup",
  "fxtwitter:public",
  "firecrawl:local",
  "cloudflare:browser_run",
  "typesafe:jev-1.14.0",
]);

export const DISCOVER_PROHIBITED_CAPABILITIES: ReadonlySet<string> = new Set([
  "translation",
  "summary",
  "tts",
  "stt",
  "embedding",
  "paid_search",
]);

export const IMPLICIT_ZERO_AI_TRIGGERS: ReadonlySet<string> = new Set([
  "save",
  "open",
  "scroll",
  "refresh",
  "sync",
  "cron",
  "queue_prewarm",
]);

export const EXPLICIT_USER_AI_TRIGGERS: ReadonlySet<string> = new Set([
  "user_tap_translate",
  "user_tap_folio",
  "user_tap_summary",
  "user_tap_tts",
  "user_tap_stt",
  "user_request_entity_resolve",
  "user_explicit_request",
]);

export const EDGE_SKU_REGISTRY: Readonly<Record<string, EdgeSkuPricingSpec>> = {
  "edge_tts:neural": {
    skuId: "edge_tts:neural",
    provider: "edge_tts",
    modelId: "edge-neural",
    capability: "tts",
    billingTier: "zero_unit_cost",
    billingUnit: "char",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 0,
    promoExpiresAt: null,
    approvalStatus: "approved_free_first",
    commercialTermsVerified: false,
    gatewayRequired: false,
    maxRetries: 2,
    timeoutSeconds: 25,
    maxInputUnits: 50_000,
    maxOutputUnits: null,
    maxAudioSeconds: 3600,
  },
  "vercel_ai_gateway:fish-audio/s3-pro": {
    skuId: "vercel_ai_gateway:fish-audio/s3-pro",
    provider: "vercel_ai_gateway",
    modelId: "fish-audio/s3-pro",
    capability: "tts",
    billingTier: "time_limited_free",
    billingUnit: "char",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 15_000_000,
    promoExpiresAt: "2027-01-01T08:00:00Z",
    approvalStatus: "approved_free_first",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 50_000,
    maxOutputUnits: null,
    maxAudioSeconds: 3600,
  },
  "fish_audio:s3-pro-free": {
    skuId: "fish_audio:s3-pro-free",
    provider: "fish_audio",
    modelId: "s3-pro-free",
    capability: "tts",
    billingTier: "time_limited_free",
    billingUnit: "char",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 15_000_000,
    promoExpiresAt: "2027-01-01T08:00:00Z",
    approvalStatus: "approved_free_first",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 30,
    maxInputUnits: 50_000,
    maxOutputUnits: null,
    maxAudioSeconds: 3600,
  },
  "xiaomi_mimo:mimo-v2.6-tts": {
    skuId: "xiaomi_mimo:mimo-v2.6-tts",
    provider: "xiaomi_mimo",
    modelId: "mimo-v2.6-tts",
    capability: "tts",
    billingTier: "unknown",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "unapproved",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 30,
    maxInputUnits: 50_000,
    maxOutputUnits: null,
    maxAudioSeconds: 3600,
  },
  "vercel_ai_gateway:fish-audio/transcribe-2-pro": {
    skuId: "vercel_ai_gateway:fish-audio/transcribe-2-pro",
    provider: "vercel_ai_gateway",
    modelId: "fish-audio/transcribe-2-pro",
    capability: "stt",
    billingTier: "time_limited_free",
    billingUnit: "second",
    unitScale: 3600,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 160_000,
    promoExpiresAt: "2027-01-01T08:00:00Z",
    approvalStatus: "approved_free_first",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 120,
    maxInputUnits: 7200,
    maxOutputUnits: null,
    maxAudioSeconds: 7200,
  },
  "fish_audio:transcribe-2-pro": {
    skuId: "fish_audio:transcribe-2-pro",
    provider: "fish_audio",
    modelId: "transcribe-2-pro",
    capability: "stt",
    billingTier: "paid",
    billingUnit: "second",
    unitScale: 3600,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 60_000,
    postPromoUnitPriceMicroUsd: 160_000,
    promoExpiresAt: "2027-01-01T08:00:00Z",
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 120,
    maxInputUnits: 7200,
    maxOutputUnits: null,
    maxAudioSeconds: 7200,
  },
  "cloudflare_workers_ai:whisper-large-v3-turbo": {
    skuId: "cloudflare_workers_ai:whisper-large-v3-turbo",
    provider: "cloudflare_workers_ai",
    modelId: "@cf/openai/whisper-large-v3-turbo",
    capability: "stt",
    billingTier: "credit_covered",
    billingUnit: "minute",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 500,
    postPromoUnitPriceMicroUsd: 500,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 60,
    maxInputUnits: 120,
    maxOutputUnits: null,
    maxAudioSeconds: 7200,
  },
  "google_vertex_ai:gemini-3.8-flash": {
    skuId: "google_vertex_ai:gemini-3.8-flash",
    provider: "google_vertex_ai",
    modelId: "gemini-3.8-flash",
    capability: "translation",
    billingTier: "credit_covered",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 150_000,
    postPromoUnitPriceMicroUsd: 150_000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "google_vertex_ai:gemini-3.8-flash:output": {
    skuId: "google_vertex_ai:gemini-3.8-flash:output",
    provider: "google_vertex_ai",
    modelId: "gemini-3.8-flash",
    capability: "translation",
    billingTier: "credit_covered",
    billingUnit: "token_output",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 600_000,
    postPromoUnitPriceMicroUsd: 600_000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "google_vertex_ai:gemini-3.8-flash:cached": {
    skuId: "google_vertex_ai:gemini-3.8-flash:cached",
    provider: "google_vertex_ai",
    modelId: "gemini-3.8-flash",
    capability: "translation",
    billingTier: "unknown",
    billingUnit: "token_cached",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "unapproved",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "google_vertex_ai:gemini-3.8-flash-batch": {
    skuId: "google_vertex_ai:gemini-3.8-flash-batch",
    provider: "google_vertex_ai",
    modelId: "gemini-3.8-flash-batch",
    capability: "translation",
    billingTier: "credit_covered",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 75_000,
    postPromoUnitPriceMicroUsd: 75_000,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 120,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "cloudflare_ai_gateway:gemini-2.5-flash": {
    skuId: "cloudflare_ai_gateway:gemini-2.5-flash",
    provider: "cloudflare_ai_gateway",
    modelId: "google-ai-studio/gemini-2.5-flash",
    capability: "folio",
    billingTier: "credit_covered",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 150_000,
    postPromoUnitPriceMicroUsd: 150_000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "cloudflare_ai_gateway:gemini-2.5-flash:output": {
    skuId: "cloudflare_ai_gateway:gemini-2.5-flash:output",
    provider: "cloudflare_ai_gateway",
    modelId: "google-ai-studio/gemini-2.5-flash",
    capability: "folio",
    billingTier: "credit_covered",
    billingUnit: "token_output",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 600_000,
    postPromoUnitPriceMicroUsd: 600_000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 45,
    maxInputUnits: 200_000,
    maxOutputUnits: 16_384,
    maxAudioSeconds: null,
  },
  "direct_http:beautifulsoup": {
    skuId: "direct_http:beautifulsoup",
    provider: "direct_http",
    modelId: "beautifulsoup-semantic",
    capability: "extraction",
    billingTier: "zero_unit_cost",
    billingUnit: "request",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 0,
    promoExpiresAt: null,
    approvalStatus: "approved_free_first",
    commercialTermsVerified: true,
    gatewayRequired: false,
    maxRetries: 2,
    timeoutSeconds: 15,
    maxInputUnits: 100,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "firecrawl:cloud": {
    skuId: "firecrawl:cloud",
    provider: "firecrawl",
    modelId: "firecrawl-v2-scrape",
    capability: "extraction",
    billingTier: "credit_covered",
    billingUnit: "credit",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 1000,
    postPromoUnitPriceMicroUsd: 1000,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: true,
    gatewayRequired: true,
    maxRetries: 1,
    timeoutSeconds: 30,
    maxInputUnits: 10,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "firecrawl:local": {
    skuId: "firecrawl:local",
    provider: "firecrawl_local",
    modelId: "firecrawl-local-container",
    capability: "extraction",
    billingTier: "zero_unit_cost",
    billingUnit: "request",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 0,
    promoExpiresAt: null,
    approvalStatus: "approved_free_first",
    commercialTermsVerified: false,
    gatewayRequired: false,
    maxRetries: 1,
    timeoutSeconds: 20,
    maxInputUnits: 20,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "cloudflare:browser_run": {
    skuId: "cloudflare:browser_run",
    provider: "cloudflare_browser_run",
    modelId: "cf-browser-run",
    capability: "extraction",
    billingTier: "credit_covered",
    billingUnit: "minute",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 2000,
    postPromoUnitPriceMicroUsd: 2000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: true,
    gatewayRequired: false,
    maxRetries: 1,
    timeoutSeconds: 15,
    maxInputUnits: 5,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "fxtwitter:public": {
    skuId: "fxtwitter:public",
    provider: "fxtwitter",
    modelId: "api.fxtwitter.com",
    capability: "extraction",
    billingTier: "zero_unit_cost",
    billingUnit: "request",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 0,
    postPromoUnitPriceMicroUsd: 0,
    promoExpiresAt: null,
    approvalStatus: "approved_free_first",
    commercialTermsVerified: false,
    gatewayRequired: false,
    maxRetries: 1,
    timeoutSeconds: 12,
    maxInputUnits: 50,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "typesafe:jev-1.14.0": {
    skuId: "typesafe:jev-1.14.0",
    provider: "typesafe",
    modelId: "jev-1.14.0",
    capability: "decision",
    billingTier: "paid",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: 42_000,
    postPromoUnitPriceMicroUsd: 42_000,
    promoExpiresAt: null,
    approvalStatus: "approved_capped_paid",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 2,
    timeoutSeconds: 15,
    maxInputUnits: 64_000,
    maxOutputUnits: 0,
    maxAudioSeconds: null,
  },
  "google_ai_studio:gemini-decision-1": {
    skuId: "google_ai_studio:gemini-decision-1",
    provider: "google_ai_studio",
    modelId: "gemini-decision-1",
    capability: "classification",
    billingTier: "unknown",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 1,
    timeoutSeconds: 10,
    maxInputUnits: 4_000,
    maxOutputUnits: 512,
    maxAudioSeconds: null,
  },
  "exa:search": {
    skuId: "exa:search",
    provider: "exa",
    modelId: "exa-search-contents",
    capability: "search",
    billingTier: "unknown",
    billingUnit: "request",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: false,
    gatewayRequired: false,
    maxRetries: 0,
    timeoutSeconds: 12,
    maxInputUnits: 10,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "apify:actor": {
    skuId: "apify:actor",
    provider: "apify",
    modelId: "apify-website-crawler-and-search",
    capability: "extraction",
    billingTier: "unknown",
    billingUnit: "credit",
    unitScale: 1,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: false,
    gatewayRequired: false,
    maxRetries: 0,
    timeoutSeconds: 25,
    maxInputUnits: 10,
    maxOutputUnits: null,
    maxAudioSeconds: null,
  },
  "google_vertex_ai:gemini-embedding-001": {
    skuId: "google_vertex_ai:gemini-embedding-001",
    provider: "google_vertex_ai",
    modelId: "gemini-embedding-001",
    capability: "embedding",
    billingTier: "unknown",
    billingUnit: "token_input",
    unitScale: 1_000_000,
    currency: CURRENCY_USD,
    unitPriceMicroUsd: null,
    postPromoUnitPriceMicroUsd: null,
    promoExpiresAt: null,
    approvalStatus: "disabled_by_default",
    commercialTermsVerified: false,
    gatewayRequired: true,
    maxRetries: 1,
    timeoutSeconds: 30,
    maxInputUnits: 32_000,
    maxOutputUnits: 0,
    maxAudioSeconds: null,
  },
};

export class EdgeBudgetAdmissionError extends Error {
  readonly reason: EdgeBudgetRejectionReason;
  readonly skuId: string;
  readonly httpStatus: number;
  readonly traceId: string;

  constructor(
    message: string,
    options: {
      reason: EdgeBudgetRejectionReason;
      skuId: string;
      httpStatus?: number;
      traceId?: string;
    }
  ) {
    super(message);
    this.name = "EdgeBudgetAdmissionError";
    this.reason = options.reason;
    this.skuId = options.skuId;
    this.httpStatus = options.httpStatus ?? 403;
    this.traceId = options.traceId ?? "";
  }
}

export function isPromoExpired(spec: EdgeSkuPricingSpec, nowMs: number = Date.now()): boolean {
  if (!spec.promoExpiresAt) return false;
  const expiryMs = Date.parse(spec.promoExpiresAt);
  if (!Number.isFinite(expiryMs)) return true;
  return nowMs >= expiryMs;
}

export function effectiveEdgeUnitPriceMicroUsd(
  spec: EdgeSkuPricingSpec,
  nowMs: number = Date.now()
): number | null {
  if (spec.billingTier === "time_limited_free") {
    if (!spec.promoExpiresAt) return null;
    return isPromoExpired(spec, nowMs) ? spec.postPromoUnitPriceMicroUsd : spec.unitPriceMicroUsd;
  }
  if (spec.promoExpiresAt && isPromoExpired(spec, nowMs)) {
    return spec.postPromoUnitPriceMicroUsd;
  }
  return spec.unitPriceMicroUsd;
}

export function effectiveEdgeTier(
  spec: EdgeSkuPricingSpec,
  nowMs: number = Date.now()
): EdgeBillingTier {
  if (spec.billingTier !== "time_limited_free") {
    if (
      (spec.billingTier === "paid" || spec.billingTier === "credit_covered") &&
      effectiveEdgeUnitPriceMicroUsd(spec, nowMs) === null
    ) {
      return "unknown";
    }
    return spec.billingTier;
  }
  if (!spec.promoExpiresAt) return "unknown";
  if (isPromoExpired(spec, nowMs)) {
    return spec.postPromoUnitPriceMicroUsd !== null ? "paid" : "unknown";
  }
  return "time_limited_free";
}

export function estimateEdgeCostMicroUsd(
  skuId: string,
  units: number,
  nowMs: number = Date.now(),
  registry: Readonly<Record<string, EdgeSkuPricingSpec>> = EDGE_SKU_REGISTRY
): number | null {
  if (!Number.isInteger(units) || units < 0) return null;
  const spec = registry[skuId];
  if (!spec) return null;
  const unitPrice = effectiveEdgeUnitPriceMicroUsd(spec, nowMs);
  if (unitPrice === null) return null;
  if (units === 0 || unitPrice === 0) return 0;
  const scale = Math.max(1, spec.unitScale);
  return Math.ceil((units * unitPrice) / scale);
}

export function isCloudflareGatewayEndpoint(url: string): boolean {
  const cleaned = url.trim();
  if (!cleaned) return false;
  if (cleaned.startsWith("cf-ai-binding://")) return true;
  try {
    const parsed = new URL(cleaned);
    if (parsed.protocol !== "https:") return false;
    const host = parsed.hostname.toLowerCase();
    if (host === "gateway.ai.cloudflare.com") return true;
    return host === "api.cloudflare.com" && parsed.pathname.includes("/ai/run");
  } catch {
    return false;
  }
}

export function assertDiscoverCandidateBudget(candidateCount: number): {
  withinTargetBand: boolean;
  candidateCount: number;
  min: number;
  max: number;
} {
  if (!Number.isInteger(candidateCount) || candidateCount < 0) {
    throw new EdgeBudgetAdmissionError(
      `Invalid Discover daily candidate count: ${String(candidateCount)}`,
      {
        reason: "discover_policy_violation",
        skuId: DISCOVER_CONTRACT.soleDefaultPaidSku,
        httpStatus: 400,
      }
    );
  }
  if (candidateCount > DISCOVER_CONTRACT.dailyCandidateMax) {
    throw new EdgeBudgetAdmissionError(
      `Discover daily candidate count ${candidateCount} exceeds #11 ceiling (${DISCOVER_CONTRACT.dailyCandidateMin}-${DISCOVER_CONTRACT.dailyCandidateMax}).`,
      {
        reason: "discover_policy_violation",
        skuId: DISCOVER_CONTRACT.soleDefaultPaidSku,
        httpStatus: 403,
      }
    );
  }
  return {
    withinTargetBand: candidateCount >= DISCOVER_CONTRACT.dailyCandidateMin,
    candidateCount,
    min: DISCOVER_CONTRACT.dailyCandidateMin,
    max: DISCOVER_CONTRACT.dailyCandidateMax,
  };
}

export function assertDiscoverProviderAllowed(
  skuId: string,
  options: {
    allowJevPaid?: boolean;
    allowCfBrowserRun?: boolean;
    estimatedCostMicroUsd?: number;
    budgetCapMicroUsd?: number;
    nowMs?: number;
  } = {}
): EdgeSkuPricingSpec {
  if (!DISCOVER_ALLOWED_SKUS.has(skuId)) {
    throw new EdgeBudgetAdmissionError(
      `SKU '${skuId}' is forbidden in Discover V2 background pipelines (Issue #11 zero-background-AI contract).`,
      {
        reason: "discover_policy_violation",
        skuId,
        httpStatus: 403,
      }
    );
  }
  const spec = EDGE_SKU_REGISTRY[skuId];
  if (!spec) {
    throw new EdgeBudgetAdmissionError(`Unknown Discover SKU '${skuId}'.`, {
      reason: "unknown_sku",
      skuId,
      httpStatus: 403,
    });
  }
  const allowJevPaid = options.allowJevPaid ?? true;
  const allowCfBrowserRun = options.allowCfBrowserRun ?? false;
  if (skuId === DISCOVER_CONTRACT.soleDefaultPaidSku && !allowJevPaid) {
    throw new EdgeBudgetAdmissionError("TypeSafe Jev paid execution disabled for this Discover run.", {
      reason: "paid_fallback_disallowed",
      skuId,
      httpStatus: 403,
    });
  }
  if (skuId === "cloudflare:browser_run" && !allowCfBrowserRun) {
    throw new EdgeBudgetAdmissionError(
      "cloudflare:browser_run requires explicit opt-in in Discover V2.",
      {
        reason: "discover_policy_violation",
        skuId,
        httpStatus: 403,
      }
    );
  }
  const cap = options.budgetCapMicroUsd ?? 5_000_000;
  const est = options.estimatedCostMicroUsd ?? 0;
  if (est > cap) {
    throw new EdgeBudgetAdmissionError(
      `Estimated Discover spend ${est} microUSD exceeds cap ${cap} microUSD for '${skuId}'.`,
      {
        reason: "action_budget_exceeded",
        skuId,
        httpStatus: 429,
      }
    );
  }
  const tier = effectiveEdgeTier(spec, options.nowMs ?? Date.now());
  if (tier === "unknown") {
    throw new EdgeBudgetAdmissionError(`Discover SKU '${skuId}' has unknown pricing.`, {
      reason: "missing_price",
      skuId,
      httpStatus: 403,
    });
  }
  return spec;
}

export function assertExplicitUserTriggerForAI(trigger: string, capability: string): void {
  const normalized = trigger.trim().toLowerCase();
  if (IMPLICIT_ZERO_AI_TRIGGERS.has(normalized) || !EXPLICIT_USER_AI_TRIGGERS.has(normalized)) {
    throw new EdgeBudgetAdmissionError(
      `Implicit trigger '${trigger}' cannot invoke generative AI capability '${capability}' (Issue #11 zero-background-AI contract).`,
      {
        reason: "implicit_ai_trigger_forbidden",
        skuId: `trigger:${capability}`,
        httpStatus: 403,
      }
    );
  }
}

export async function buildPrivacyScopedEdgeCacheKey(params: {
  namespace: string;
  contentId: string;
  contentVersion: number;
  language: string;
  modelOrVoice: string;
  visibilityZone: "public" | "private";
  ownerUserId?: string | null;
}): Promise<string> {
  let scope: string;
  if (params.visibilityZone === "public") {
    scope = "zone_a:public";
  } else {
    const owner = (params.ownerUserId || "").trim();
    if (!owner) {
      throw new EdgeBudgetAdmissionError(
        "Zone B/C private cache key requires a non-empty ownerUserId (fail-closed).",
        {
          reason: "discover_policy_violation",
          skuId: `cache:${params.namespace}`,
          httpStatus: 403,
        }
      );
    }
    scope = `zone_c:user:${owner}`;
  }
  const raw = `${params.namespace}|${scope}|${params.contentId}|v${params.contentVersion}|${params.language}|${params.modelOrVoice}`;
  const digest = (await sha256Hex(raw)).slice(0, 32);
  return `${params.namespace}/${scope}/${digest}`;
}

export interface EdgeBudgetLimits {
  perActionMicroUsd?: number;
  perUserDailyMicroUsd?: number;
  perUserMonthlyMicroUsd?: number;
  globalDailyMicroUsd?: number;
  globalMonthlyMicroUsd?: number;
  perProviderMonthlyMicroUsd?: number;
  maxInputUnits?: number;
  maxOutputUnits?: number;
  maxAudioSeconds?: number;
  maxRetries?: number;
  maxTimeoutSeconds?: number;
  creditOffsetPoolMicroUsd?: number;
}

export interface EdgeBudgetReserveRequest {
  skuId: string;
  action: string;
  userId?: string;
  estimatedUnits?: number;
  estimatedGrossMicroUsd?: number;
  allowPaidFallback?: boolean;
  routedViaGateway?: boolean;
  gatewayEndpoint?: string;
  context?: "reader" | "discover" | "ops" | "sync";
  allowCfBrowserRun?: boolean;
  trigger?: string;
  inputUnits?: number;
  outputUnits?: number;
  audioSeconds?: number;
  retryCount?: number;
  timeoutSeconds?: number;
  cacheHit?: boolean;
  limits?: EdgeBudgetLimits;
  idempotencyKey?: string;
  traceId?: string;
  nowMs?: number;
}

export interface EdgeBudgetReservation {
  readonly reservationId: string;
  readonly traceId: string;
  readonly skuId: string;
  readonly provider: string;
  readonly action: string;
  readonly userId: string;
  readonly dayBucket: string;
  readonly monthBucket: string;
  readonly reservedUnits: number;
  readonly reservedGrossMicroUsd: number;
  readonly reservedCreditOffsetMicroUsd: number;
  readonly reservedNetMicroUsd: number;
  readonly cacheHit: boolean;
  readonly createdAtMs: number;
}

export type EdgeAuditOutcome =
  | "reserved"
  | "reconciled"
  | "refunded"
  | "retained_unknown_actual"
  | "cache_hit_zero_bill"
  | "rejected";

export interface EdgeBudgetAuditRecord {
  readonly auditId: string;
  readonly reservationId: string;
  readonly traceId: string;
  readonly skuId: string;
  readonly provider: string;
  readonly action: string;
  readonly userId: string;
  readonly outcome: EdgeAuditOutcome;
  readonly grossMicroUsd: number;
  readonly creditOffsetMicroUsd: number;
  readonly netMicroUsd: number;
  readonly estimatedGrossMicroUsd: number;
  readonly actualUnits: number | null;
  readonly isEstimated: boolean;
  readonly reason: string;
  readonly recordedAtIso: string;
}

export interface EdgeBudgetReconcileRequest {
  actualUnits?: number | null;
  actualGrossMicroUsd?: number | null;
  succeeded?: boolean;
  cancelled?: boolean;
  cacheHit?: boolean;
  reason?: string;
  nowMs?: number;
}

interface ReservationState {
  reservation: EdgeBudgetReservation;
  reconciled: EdgeBudgetAuditRecord | null;
}

export class EdgeBudgetAdmissionGuard {
  private readonly registry: Readonly<Record<string, EdgeSkuPricingSpec>>;
  private readonly defaultLimits: EdgeBudgetLimits;
  private readonly killSwitches = new Set<string>();
  private readonly reservations = new Map<string, ReservationState>();
  private readonly byIdempotencyKey = new Map<string, string>();
  private readonly auditTrail: EdgeBudgetAuditRecord[] = [];

  private readonly settledUserDay = new Map<string, number>();
  private readonly settledUserMonth = new Map<string, number>();
  private readonly settledGlobalDay = new Map<string, number>();
  private readonly settledGlobalMonth = new Map<string, number>();
  private readonly settledProviderMonth = new Map<string, number>();
  private grossSettledTotal = 0;
  private creditOffsetSettledTotal = 0;
  private netSettledTotal = 0;

  constructor(options?: {
    registry?: Readonly<Record<string, EdgeSkuPricingSpec>>;
    defaultLimits?: EdgeBudgetLimits;
    killSwitchEnvValue?: string;
  }) {
    this.registry = options?.registry ?? EDGE_SKU_REGISTRY;
    this.defaultLimits = options?.defaultLimits ?? {};
    if ((options?.killSwitchEnvValue || "").trim().toLowerCase() === "true") {
      this.killSwitches.add("global");
    }
  }

  setKillSwitch(scope: string = "global", active: boolean = true): void {
    const cleaned = scope.trim();
    if (active) {
      this.killSwitches.add(cleaned);
    } else {
      this.killSwitches.delete(cleaned);
    }
  }

  private isKillSwitchActive(skuId: string, provider: string): boolean {
    return (
      this.killSwitches.has("global") ||
      this.killSwitches.has(skuId) ||
      this.killSwitches.has(provider)
    );
  }

  private appendAudit(entry: Omit<EdgeBudgetAuditRecord, "auditId">): EdgeBudgetAuditRecord {
    const record: EdgeBudgetAuditRecord = {
      auditId: `aud_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`,
      ...entry,
    };
    this.auditTrail.push(record);
    return record;
  }

  private reject(params: {
    message: string;
    reason: EdgeBudgetRejectionReason;
    skuId: string;
    provider: string;
    action: string;
    userId: string;
    traceId: string;
    httpStatus: number;
    nowIso: string;
  }): never {
    this.appendAudit({
      reservationId: "rejected",
      traceId: params.traceId,
      skuId: params.skuId,
      provider: params.provider,
      action: params.action,
      userId: params.userId,
      outcome: "rejected",
      grossMicroUsd: 0,
      creditOffsetMicroUsd: 0,
      netMicroUsd: 0,
      estimatedGrossMicroUsd: 0,
      actualUnits: null,
      isEstimated: true,
      reason: params.reason,
      recordedAtIso: params.nowIso,
    });
    throw new EdgeBudgetAdmissionError(params.message, {
      reason: params.reason,
      skuId: params.skuId,
      httpStatus: params.httpStatus,
      traceId: params.traceId,
    });
  }

  private inflightTotals(userId: string, provider: string, dayBucket: string, monthBucket: string) {
    let userDay = 0;
    let userMonth = 0;
    let globalDay = 0;
    let globalMonth = 0;
    let providerMonth = 0;
    let creditOffset = 0;

    for (const state of this.reservations.values()) {
      if (state.reconciled !== null) continue;
      const r = state.reservation;
      if (r.dayBucket === dayBucket) {
        globalDay += r.reservedGrossMicroUsd;
        if (r.userId === userId) userDay += r.reservedGrossMicroUsd;
      }
      if (r.monthBucket === monthBucket) {
        globalMonth += r.reservedGrossMicroUsd;
        if (r.userId === userId) userMonth += r.reservedGrossMicroUsd;
        if (r.provider === provider) providerMonth += r.reservedGrossMicroUsd;
      }
      creditOffset += r.reservedCreditOffsetMicroUsd;
    }

    return { userDay, userMonth, globalDay, globalMonth, providerMonth, creditOffset };
  }

  reserve(req: EdgeBudgetReserveRequest): EdgeBudgetReservation {
    const nowMs = req.nowMs ?? Date.now();
    const nowIso = new Date(nowMs).toISOString();
    const dayBucket = nowIso.slice(0, 10);
    const monthBucket = nowIso.slice(0, 7);
    const userId = (req.userId || "system").trim() || "system";
    const traceId = req.traceId || `trc_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
    const limits: EdgeBudgetLimits = { ...this.defaultLimits, ...(req.limits ?? {}) };

    if (req.idempotencyKey) {
      const idemKey = `${userId}|${req.skuId}|${req.idempotencyKey}`;
      const existingId = this.byIdempotencyKey.get(idemKey);
      if (existingId) {
        const existing = this.reservations.get(existingId);
        if (existing) return existing.reservation;
      }
    }

    const spec = this.registry[req.skuId];
    if (!spec) {
      this.reject({
        message: `Unregistered Edge SKU '${req.skuId}' rejected (fail-closed).`,
        reason: "unknown_sku",
        skuId: req.skuId,
        provider: "unknown",
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    if (this.isKillSwitchActive(req.skuId, spec.provider)) {
      this.reject({
        message: `Edge cost kill-switch active for '${req.skuId}' (provider=${spec.provider}).`,
        reason: "kill_switch_active",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 503,
        nowIso,
      });
    }

    if (req.cacheHit) {
      const resId = `res_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
      const reservation: EdgeBudgetReservation = {
        reservationId: resId,
        traceId,
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        dayBucket,
        monthBucket,
        reservedUnits: 0,
        reservedGrossMicroUsd: 0,
        reservedCreditOffsetMicroUsd: 0,
        reservedNetMicroUsd: 0,
        cacheHit: true,
        createdAtMs: nowMs,
      };
      const audit = this.appendAudit({
        reservationId: resId,
        traceId,
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        outcome: "cache_hit_zero_bill",
        grossMicroUsd: 0,
        creditOffsetMicroUsd: 0,
        netMicroUsd: 0,
        estimatedGrossMicroUsd: 0,
        actualUnits: 0,
        isEstimated: false,
        reason: "authorized_cache_hit",
        recordedAtIso: nowIso,
      });
      this.reservations.set(resId, { reservation, reconciled: audit });
      if (req.idempotencyKey) {
        this.byIdempotencyKey.set(`${userId}|${req.skuId}|${req.idempotencyKey}`, resId);
      }
      return reservation;
    }

    if (req.context === "discover") {
      if (!DISCOVER_ALLOWED_SKUS.has(req.skuId)) {
        this.reject({
          message: `SKU '${req.skuId}' is forbidden in Discover V2 background pipelines.`,
          reason: "discover_policy_violation",
          skuId: req.skuId,
          provider: spec.provider,
          action: req.action,
          userId,
          traceId,
          httpStatus: 403,
          nowIso,
        });
      }
      if (req.skuId === "cloudflare:browser_run" && !req.allowCfBrowserRun) {
        this.reject({
          message: "cloudflare:browser_run requires explicit opt-in in Discover V2.",
          reason: "discover_policy_violation",
          skuId: req.skuId,
          provider: spec.provider,
          action: req.action,
          userId,
          traceId,
          httpStatus: 403,
          nowIso,
        });
      }
    }

    if (
      req.trigger !== undefined &&
      (spec.capability === "translation" ||
        spec.capability === "folio" ||
        spec.capability === "tts" ||
        spec.capability === "stt" ||
        spec.capability === "embedding")
    ) {
      const normalizedTrigger = req.trigger.trim().toLowerCase();
      if (
        IMPLICIT_ZERO_AI_TRIGGERS.has(normalizedTrigger) ||
        !EXPLICIT_USER_AI_TRIGGERS.has(normalizedTrigger)
      ) {
        this.reject({
          message: `Implicit trigger '${req.trigger}' forbidden for capability '${spec.capability}'.`,
          reason: "implicit_ai_trigger_forbidden",
          skuId: req.skuId,
          provider: spec.provider,
          action: req.action,
          userId,
          traceId,
          httpStatus: 403,
          nowIso,
        });
      }
    }

    const routedViaGateway = req.routedViaGateway ?? true;
    if (
      spec.gatewayRequired &&
      (!routedViaGateway ||
        (req.gatewayEndpoint !== undefined && !isCloudflareGatewayEndpoint(req.gatewayEndpoint)))
    ) {
      this.reject({
        message: `Direct gateway bypass blocked for '${req.skuId}'.`,
        reason: "gateway_bypass_detected",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    const retryCount = req.retryCount ?? 0;
    const maxRetries = limits.maxRetries ?? spec.maxRetries;
    if (!Number.isInteger(retryCount) || retryCount < 0 || retryCount > maxRetries) {
      this.reject({
        message: `Retry count ${retryCount} exceeds maxRetries=${maxRetries} for '${req.skuId}'.`,
        reason: "retry_limit_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const maxTimeout = limits.maxTimeoutSeconds ?? spec.timeoutSeconds;
    if (
      req.timeoutSeconds !== undefined &&
      (!Number.isFinite(req.timeoutSeconds) ||
        req.timeoutSeconds <= 0 ||
        req.timeoutSeconds > maxTimeout)
    ) {
      this.reject({
        message: `Timeout ${req.timeoutSeconds}s exceeds maxTimeoutSeconds=${maxTimeout}s.`,
        reason: "timeout_limit_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 400,
        nowIso,
      });
    }

    const estimatedUnits = req.estimatedUnits ?? 1;
    const effectiveInputUnits = req.inputUnits ?? estimatedUnits;
    const maxInput = limits.maxInputUnits ?? spec.maxInputUnits;
    if (maxInput !== null && maxInput !== undefined && effectiveInputUnits > maxInput) {
      this.reject({
        message: `Input units ${effectiveInputUnits} exceed maxInputUnits=${maxInput}.`,
        reason: "input_limit_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 400,
        nowIso,
      });
    }

    const maxOutput = limits.maxOutputUnits ?? spec.maxOutputUnits;
    if (
      req.outputUnits !== undefined &&
      maxOutput !== null &&
      maxOutput !== undefined &&
      req.outputUnits > maxOutput
    ) {
      this.reject({
        message: `Output units ${req.outputUnits} exceed maxOutputUnits=${maxOutput}.`,
        reason: "output_limit_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 400,
        nowIso,
      });
    }

    const maxAudio = limits.maxAudioSeconds ?? spec.maxAudioSeconds;
    if (
      req.audioSeconds !== undefined &&
      maxAudio !== null &&
      maxAudio !== undefined &&
      req.audioSeconds > maxAudio
    ) {
      this.reject({
        message: `Audio seconds ${req.audioSeconds} exceed maxAudioSeconds=${maxAudio}.`,
        reason: "audio_limit_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 400,
        nowIso,
      });
    }

    if (spec.approvalStatus === "unapproved") {
      this.reject({
        message: `SKU '${req.skuId}' has approvalStatus=unapproved (fail-closed).`,
        reason: "unapproved_sku",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    const tier = effectiveEdgeTier(spec, nowMs);
    if (tier === "unknown") {
      this.reject({
        message: `SKU '${req.skuId}' has unknown pricing or expired promo without verified post-promo rate.`,
        reason: spec.billingTier === "time_limited_free" ? "promo_expired" : "missing_price",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    const allowPaidFallback = req.allowPaidFallback ?? false;
    if ((tier === "paid" || tier === "credit_covered") && !allowPaidFallback) {
      this.reject({
        message: `SKU '${req.skuId}' requires paid/credit tier (${tier}) with allowPaidFallback=false.`,
        reason: spec.billingTier === "time_limited_free" ? "promo_expired" : "paid_fallback_disallowed",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    const computedMicroUsd = estimateEdgeCostMicroUsd(req.skuId, estimatedUnits, nowMs, this.registry);
    if (computedMicroUsd === null) {
      this.reject({
        message: `Unable to compute integer micro-USD cost for '${req.skuId}'.`,
        reason: "missing_price",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 403,
        nowIso,
      });
    }

    let reservedGross = computedMicroUsd;
    if (req.estimatedGrossMicroUsd !== undefined) {
      if (!Number.isInteger(req.estimatedGrossMicroUsd) || req.estimatedGrossMicroUsd < 0) {
        this.reject({
          message: `Invalid estimatedGrossMicroUsd=${String(req.estimatedGrossMicroUsd)}.`,
          reason: "invalid_estimate",
          skuId: req.skuId,
          provider: spec.provider,
          action: req.action,
          userId,
          traceId,
          httpStatus: 400,
          nowIso,
        });
      }
      reservedGross = Math.max(computedMicroUsd, req.estimatedGrossMicroUsd);
    }

    const inflight = this.inflightTotals(userId, spec.provider, dayBucket, monthBucket);

    if (limits.perActionMicroUsd !== undefined && reservedGross > limits.perActionMicroUsd) {
      this.reject({
        message: `Reserved ${reservedGross} microUSD exceeds perActionMicroUsd=${limits.perActionMicroUsd}.`,
        reason: "action_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const userDayKey = `${userId}|${dayBucket}`;
    const userDayTotal = (this.settledUserDay.get(userDayKey) ?? 0) + inflight.userDay + reservedGross;
    if (limits.perUserDailyMicroUsd !== undefined && userDayTotal > limits.perUserDailyMicroUsd) {
      this.reject({
        message: `User daily spend ${userDayTotal} microUSD exceeds cap ${limits.perUserDailyMicroUsd}.`,
        reason: "user_daily_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const userMonthKey = `${userId}|${monthBucket}`;
    const userMonthTotal =
      (this.settledUserMonth.get(userMonthKey) ?? 0) + inflight.userMonth + reservedGross;
    if (
      limits.perUserMonthlyMicroUsd !== undefined &&
      userMonthTotal > limits.perUserMonthlyMicroUsd
    ) {
      this.reject({
        message: `User monthly spend ${userMonthTotal} microUSD exceeds cap ${limits.perUserMonthlyMicroUsd}.`,
        reason: "user_monthly_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const globalDayTotal = (this.settledGlobalDay.get(dayBucket) ?? 0) + inflight.globalDay + reservedGross;
    if (limits.globalDailyMicroUsd !== undefined && globalDayTotal > limits.globalDailyMicroUsd) {
      this.reject({
        message: `Global daily spend ${globalDayTotal} microUSD exceeds cap ${limits.globalDailyMicroUsd}.`,
        reason: "global_daily_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const globalMonthTotal =
      (this.settledGlobalMonth.get(monthBucket) ?? 0) + inflight.globalMonth + reservedGross;
    if (limits.globalMonthlyMicroUsd !== undefined && globalMonthTotal > limits.globalMonthlyMicroUsd) {
      this.reject({
        message: `Global monthly spend ${globalMonthTotal} microUSD exceeds cap ${limits.globalMonthlyMicroUsd}.`,
        reason: "global_monthly_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    const providerMonthKey = `${spec.provider}|${monthBucket}`;
    const providerMonthTotal =
      (this.settledProviderMonth.get(providerMonthKey) ?? 0) + inflight.providerMonth + reservedGross;
    if (
      limits.perProviderMonthlyMicroUsd !== undefined &&
      providerMonthTotal > limits.perProviderMonthlyMicroUsd
    ) {
      this.reject({
        message: `Provider '${spec.provider}' monthly spend ${providerMonthTotal} microUSD exceeds cap ${limits.perProviderMonthlyMicroUsd}.`,
        reason: "provider_monthly_budget_exceeded",
        skuId: req.skuId,
        provider: spec.provider,
        action: req.action,
        userId,
        traceId,
        httpStatus: 429,
        nowIso,
      });
    }

    let creditOffset = 0;
    const creditPool = limits.creditOffsetPoolMicroUsd ?? 0;
    if (tier === "credit_covered" && creditPool > 0) {
      const remainingCredit = Math.max(
        0,
        creditPool - this.creditOffsetSettledTotal - inflight.creditOffset
      );
      creditOffset = Math.min(reservedGross, remainingCredit);
    }
    const netMicroUsd = reservedGross - creditOffset;

    const resId = `res_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
    const reservation: EdgeBudgetReservation = {
      reservationId: resId,
      traceId,
      skuId: req.skuId,
      provider: spec.provider,
      action: req.action,
      userId,
      dayBucket,
      monthBucket,
      reservedUnits: estimatedUnits,
      reservedGrossMicroUsd: reservedGross,
      reservedCreditOffsetMicroUsd: creditOffset,
      reservedNetMicroUsd: netMicroUsd,
      cacheHit: false,
      createdAtMs: nowMs,
    };
    this.reservations.set(resId, { reservation, reconciled: null });
    if (req.idempotencyKey) {
      this.byIdempotencyKey.set(`${userId}|${req.skuId}|${req.idempotencyKey}`, resId);
    }

    this.appendAudit({
      reservationId: resId,
      traceId,
      skuId: req.skuId,
      provider: spec.provider,
      action: req.action,
      userId,
      outcome: "reserved",
      grossMicroUsd: reservedGross,
      creditOffsetMicroUsd: creditOffset,
      netMicroUsd,
      estimatedGrossMicroUsd: reservedGross,
      actualUnits: null,
      isEstimated: true,
      reason: "admitted_and_reserved",
      recordedAtIso: nowIso,
    });
    return reservation;
  }

  reconcile(
    reservationId: string,
    options: EdgeBudgetReconcileRequest = {}
  ): EdgeBudgetAuditRecord {
    const state = this.reservations.get(reservationId);
    if (!state) {
      throw new Error(`Unknown Edge budget reservation '${reservationId}'.`);
    }
    if (state.reconciled !== null) {
      return state.reconciled;
    }

    const r = state.reservation;
    const nowIso = new Date(options.nowMs ?? Date.now()).toISOString();
    const succeeded = options.succeeded ?? true;
    const cancelled = options.cancelled ?? false;
    const cacheHit = options.cacheHit ?? false;

    let outcome: EdgeAuditOutcome;
    let settledGross: number;
    let isEstimated = false;
    let reason = options.reason || "";

    if (cacheHit) {
      outcome = "cache_hit_zero_bill";
      settledGross = 0;
      reason = reason || "cache_hit_zero_bill";
    } else if (
      cancelled ||
      (!succeeded && options.actualUnits == null && options.actualGrossMicroUsd == null)
    ) {
      outcome = "refunded";
      settledGross = 0;
      reason = reason || (cancelled ? "cancelled_refund" : "failed_refund");
    } else if (options.actualGrossMicroUsd != null) {
      if (!Number.isInteger(options.actualGrossMicroUsd) || options.actualGrossMicroUsd < 0) {
        throw new Error("actualGrossMicroUsd must be a non-negative integer.");
      }
      outcome = "reconciled";
      settledGross = options.actualGrossMicroUsd;
      reason = reason || "reconciled_actual_microusd";
    } else if (options.actualUnits != null) {
      const computed = estimateEdgeCostMicroUsd(
        r.skuId,
        options.actualUnits,
        r.createdAtMs,
        this.registry
      );
      if (computed === null) {
        outcome = "retained_unknown_actual";
        settledGross = r.reservedGrossMicroUsd;
        isEstimated = true;
        reason = reason || "retained_conservative_estimate";
      } else {
        outcome = "reconciled";
        settledGross = computed;
        reason = reason || "reconciled_actual_units";
      }
    } else {
      outcome = "retained_unknown_actual";
      settledGross = r.reservedGrossMicroUsd;
      isEstimated = true;
      reason = reason || "retained_conservative_estimate_unknown_actual";
    }

    const settledCredit = Math.min(settledGross, r.reservedCreditOffsetMicroUsd);
    const settledNet = settledGross - settledCredit;

    if (settledGross > 0) {
      const userDayKey = `${r.userId}|${r.dayBucket}`;
      const userMonthKey = `${r.userId}|${r.monthBucket}`;
      const providerMonthKey = `${r.provider}|${r.monthBucket}`;
      this.settledUserDay.set(userDayKey, (this.settledUserDay.get(userDayKey) ?? 0) + settledGross);
      this.settledUserMonth.set(
        userMonthKey,
        (this.settledUserMonth.get(userMonthKey) ?? 0) + settledGross
      );
      this.settledGlobalDay.set(
        r.dayBucket,
        (this.settledGlobalDay.get(r.dayBucket) ?? 0) + settledGross
      );
      this.settledGlobalMonth.set(
        r.monthBucket,
        (this.settledGlobalMonth.get(r.monthBucket) ?? 0) + settledGross
      );
      this.settledProviderMonth.set(
        providerMonthKey,
        (this.settledProviderMonth.get(providerMonthKey) ?? 0) + settledGross
      );
      this.grossSettledTotal += settledGross;
      this.creditOffsetSettledTotal += settledCredit;
      this.netSettledTotal += settledNet;
    }

    const record = this.appendAudit({
      reservationId: r.reservationId,
      traceId: r.traceId,
      skuId: r.skuId,
      provider: r.provider,
      action: r.action,
      userId: r.userId,
      outcome,
      grossMicroUsd: settledGross,
      creditOffsetMicroUsd: settledCredit,
      netMicroUsd: settledNet,
      estimatedGrossMicroUsd: r.reservedGrossMicroUsd,
      actualUnits: options.actualUnits ?? null,
      isEstimated,
      reason,
      recordedAtIso: nowIso,
    });
    state.reconciled = record;
    return record;
  }

  getSpendSummary(): {
    currency: typeof CURRENCY_USD;
    grossSettledMicroUsd: number;
    creditOffsetSettledMicroUsd: number;
    netSettledMicroUsd: number;
    activeReservationCount: number;
    auditRecordCount: number;
  } {
    let activeCount = 0;
    for (const state of this.reservations.values()) {
      if (state.reconciled === null) activeCount += 1;
    }
    return {
      currency: CURRENCY_USD,
      grossSettledMicroUsd: this.grossSettledTotal,
      creditOffsetSettledMicroUsd: this.creditOffsetSettledTotal,
      netSettledMicroUsd: this.netSettledTotal,
      activeReservationCount: activeCount,
      auditRecordCount: this.auditTrail.length,
    };
  }

  getAuditTrail(): readonly EdgeBudgetAuditRecord[] {
    return [...this.auditTrail];
  }
}

// ---------------------------------------------------------------------------
// Live Edge Worker Entrypoint Admission Helpers (index.ts, ai/summary.ts,
// ai/folio-chat.ts, extract.ts, discover.ts, jev.ts)
// ---------------------------------------------------------------------------

export interface CostGuardEnv {
  COST_KILL_SWITCH?: string;
  EDGE_ACTION_BUDGET_CAP_MICROUSD?: string;
  EDGE_TTS_ALLOW_PAID_POST_PROMO?: string;
  JEV_MONTHLY_BUDGET_USD?: string;
}

// Conservative per-request Edge engineering safety ceiling ($0.25 / action),
// env-overridable via `EDGE_ACTION_BUDGET_CAP_MICROUSD`.
export const DEFAULT_EDGE_ACTION_CAP_MICROUSD = 250_000 as const;

export function resolveEdgeSafetyLimits(env?: CostGuardEnv): EdgeBudgetLimits {
  const rawActionCap = (env?.EDGE_ACTION_BUDGET_CAP_MICROUSD || "").trim();
  const parsedCap = rawActionCap ? Number.parseInt(rawActionCap, 10) : Number.NaN;
  const perActionMicroUsd =
    Number.isInteger(parsedCap) && parsedCap >= 0
      ? parsedCap
      : DEFAULT_EDGE_ACTION_CAP_MICROUSD;
  return {
    perActionMicroUsd,
    perUserDailyMicroUsd: 1_000_000,
    perUserMonthlyMicroUsd: 5_000_000,
    globalDailyMicroUsd: 5_000_000,
    globalMonthlyMicroUsd: 25_000_000,
    perProviderMonthlyMicroUsd: 10_000_000,
  };
}

export function isEdgeCostKillSwitchActive(env?: CostGuardEnv): boolean {
  return (env?.COST_KILL_SWITCH || "").trim().toLowerCase() === "true";
}

export interface EdgeLiveAdmissionHandle {
  readonly guard: EdgeBudgetAdmissionGuard;
  readonly reservation: EdgeBudgetReservation;
}

/**
 * Live Edge admission guard for explicit user-triggered Vertex AI calls
 * (`index.ts` translation and AI SDK Folio Summary/Q&A streaming).
 */
export function admitEdgeVertexCall(
  env: CostGuardEnv | undefined,
  params: {
    skuId?: string;
    action: string;
    promptChars: number;
    endpoint: string;
    trigger: "user_tap_translate" | "user_tap_folio" | "user_tap_summary" | "user_request_entity_resolve";
    userId?: string;
    cacheHit?: boolean;
    nowMs?: number;
  }
): EdgeLiveAdmissionHandle {
  const guard = new EdgeBudgetAdmissionGuard({
    defaultLimits: resolveEdgeSafetyLimits(env),
    killSwitchEnvValue: env?.COST_KILL_SWITCH,
  });
  const skuId = params.skuId ?? "google_vertex_ai:gemini-3.8-flash";
  const outputSkuId = `${skuId}:output`;
  const estInputTokens = Math.max(1, Math.ceil(Math.max(0, params.promptChars) / 4));
  const estOutputTokens = Math.min(4096, Math.max(256, Math.ceil(estInputTokens / 2)));
  const nowMs = params.nowMs ?? Date.now();
  const inCost = estimateEdgeCostMicroUsd(skuId, estInputTokens, nowMs) ?? 0;
  const outCost =
    outputSkuId in EDGE_SKU_REGISTRY
      ? (estimateEdgeCostMicroUsd(outputSkuId, estOutputTokens, nowMs) ?? 0)
      : 0;
  const reservation = guard.reserve({
    skuId,
    action: params.action,
    userId: params.userId ?? "edge-user",
    estimatedUnits: estInputTokens,
    estimatedGrossMicroUsd: inCost + outCost,
    allowPaidFallback: true,
    routedViaGateway: isCloudflareGatewayEndpoint(params.endpoint),
    gatewayEndpoint: params.endpoint,
    trigger: params.trigger,
    cacheHit: params.cacheHit ?? false,
    nowMs,
  });
  return { guard, reservation };
}

/**
 * Live Edge admission guard for explicit user-triggered Fish / Vercel TTS synthesis.
 * Fails closed automatically after 2027-01-01T08:00:00Z promo expiry unless
 * `EDGE_TTS_ALLOW_PAID_POST_PROMO="true"` is explicitly approved.
 */
export function admitEdgeFishTtsCall(
  env: CostGuardEnv | undefined,
  params: {
    skuId: "fish_audio:s3-pro-free" | "vercel_ai_gateway:fish-audio/s3-pro";
    text: string;
    endpoint: string;
    userId?: string;
    nowMs?: number;
  }
): EdgeLiveAdmissionHandle {
  const guard = new EdgeBudgetAdmissionGuard({
    defaultLimits: resolveEdgeSafetyLimits(env),
    killSwitchEnvValue: env?.COST_KILL_SWITCH,
  });
  const allowPaidPostPromo =
    (env?.EDGE_TTS_ALLOW_PAID_POST_PROMO || "").trim().toLowerCase() === "true";
  const charCount = Math.max(1, params.text.length);
  const reservation = guard.reserve({
    skuId: params.skuId,
    action: "tts:edge_synthesize",
    userId: params.userId ?? "edge-user",
    estimatedUnits: charCount,
    allowPaidFallback: allowPaidPostPromo,
    routedViaGateway: isCloudflareGatewayEndpoint(params.endpoint),
    gatewayEndpoint: params.endpoint,
    trigger: "user_tap_tts",
    nowMs: params.nowMs,
  });
  return { guard, reservation };
}

/**
 * Live Edge admission guard for Stage 2b (`cloudflare:browser_run`) and Stage 3
 * paid extraction fallbacks (`firecrawl:cloud`, `exa:search`, `apify:actor`).
 */
export function admitEdgeExtractionFallback(
  env: CostGuardEnv | undefined,
  params: {
    skuId: "cloudflare:browser_run" | "firecrawl:cloud" | "exa:search" | "apify:actor";
    isDiscoverContext: boolean;
    allowPaidExtractionFallback: boolean;
    endpoint?: string;
    nowMs?: number;
  }
): { allowed: boolean; reason?: EdgeBudgetRejectionReason } {
  if (isEdgeCostKillSwitchActive(env)) {
    return { allowed: false, reason: "kill_switch_active" };
  }
  if (params.isDiscoverContext) {
    try {
      assertDiscoverProviderAllowed(params.skuId, {
        allowCfBrowserRun:
          params.skuId === "cloudflare:browser_run" && params.allowPaidExtractionFallback,
        nowMs: params.nowMs,
      });
    } catch (err) {
      if (err instanceof EdgeBudgetAdmissionError) {
        return { allowed: false, reason: err.reason };
      }
      return { allowed: false, reason: "discover_policy_violation" };
    }
  }
  if (params.skuId !== "cloudflare:browser_run" && !params.allowPaidExtractionFallback) {
    return { allowed: false, reason: "paid_fallback_disallowed" };
  }
  // Priced SKUs run full micro-USD budget reservation; unpriced legacy Stage 3 fallbacks
  // (exa:search / apify:actor) only pass when explicitly opted in outside Discover and kill-switch off.
  if (params.skuId === "cloudflare:browser_run" || params.skuId === "firecrawl:cloud") {
    const guard = new EdgeBudgetAdmissionGuard({
      defaultLimits: resolveEdgeSafetyLimits(env),
      killSwitchEnvValue: env?.COST_KILL_SWITCH,
    });
    try {
      const res = guard.reserve({
        skuId: params.skuId,
        action: "extract:fallback",
        userId: "edge-extract",
        estimatedUnits: 1,
        allowPaidFallback: true,
        routedViaGateway:
          params.skuId === "firecrawl:cloud" && params.endpoint
            ? isCloudflareGatewayEndpoint(params.endpoint) || params.allowPaidExtractionFallback
            : true,
        context: params.isDiscoverContext ? "discover" : "reader",
        allowCfBrowserRun: params.skuId === "cloudflare:browser_run",
        nowMs: params.nowMs,
      });
      guard.reconcile(res.reservationId, { actualUnits: 1, succeeded: true, nowMs: params.nowMs });
    } catch (err) {
      if (err instanceof EdgeBudgetAdmissionError) {
        return { allowed: false, reason: err.reason };
      }
      return { allowed: false, reason: "paid_fallback_disallowed" };
    }
  }
  return { allowed: true };
}

/**
 * Live Edge admission guard for TypeSafe Jev (`typesafe:jev-1.14.0`) calls in `jev.ts`.
 */
export function admitEdgeJevCall(
  env: CostGuardEnv | undefined,
  params: {
    estimatedInputTokens: number;
    currentMonthSpendMicroUsd: number;
    monthlyCapMicroUsd: number;
    nowMs?: number;
  }
): { allowed: boolean; reason?: EdgeBudgetRejectionReason } {
  if (isEdgeCostKillSwitchActive(env)) {
    return { allowed: false, reason: "kill_switch_active" };
  }
  const nowMs = params.nowMs ?? Date.now();
  const estMicroUsd = estimateEdgeCostMicroUsd(
    DISCOVER_CONTRACT.soleDefaultPaidSku,
    Math.max(0, Math.round(params.estimatedInputTokens)),
    nowMs
  );
  if (estMicroUsd === null) {
    return { allowed: false, reason: "missing_price" };
  }
  if (params.currentMonthSpendMicroUsd + estMicroUsd > params.monthlyCapMicroUsd) {
    return { allowed: false, reason: "provider_monthly_budget_exceeded" };
  }
  try {
    assertDiscoverProviderAllowed(DISCOVER_CONTRACT.soleDefaultPaidSku, {
      allowJevPaid: true,
      estimatedCostMicroUsd: params.currentMonthSpendMicroUsd + estMicroUsd,
      budgetCapMicroUsd: params.monthlyCapMicroUsd,
      nowMs,
    });
    const guard = new EdgeBudgetAdmissionGuard({
      defaultLimits: {
        ...resolveEdgeSafetyLimits(env),
        perProviderMonthlyMicroUsd: params.monthlyCapMicroUsd,
      },
      killSwitchEnvValue: env?.COST_KILL_SWITCH,
    });
    const res = guard.reserve({
      skuId: DISCOVER_CONTRACT.soleDefaultPaidSku,
      action: "discover:jev_classify_or_rerank",
      userId: "system",
      estimatedUnits: Math.max(1, Math.round(params.estimatedInputTokens)),
      allowPaidFallback: true,
      routedViaGateway: true,
      context: "discover",
      nowMs,
    });
    guard.reconcile(res.reservationId, {
      actualUnits: Math.max(1, Math.round(params.estimatedInputTokens)),
      succeeded: true,
      nowMs,
    });
    return { allowed: true };
  } catch (err) {
    if (err instanceof EdgeBudgetAdmissionError) {
      return { allowed: false, reason: err.reason };
    }
    return { allowed: false, reason: "discover_policy_violation" };
  }
}

