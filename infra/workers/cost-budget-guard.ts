/**
 * Edge Cost Budget, SKU Fail-Closed Admission & Discover #11 Zero-Background-AI Guard.
 *
 * Imports `backend/apps/core/provider_pricing_registry.json` directly as the single
 * source of truth (SSOT) so Edge Workers and Django (`provider_governance.py`) never drift.
 *
 * Non-negotiable invariants:
 * - Exact integer micro-USD accounting (`1 USD = 1_000_000 microusd`), currency = USD.
 * - Unregistered SKU, missing price (`null`), expired promo without approval,
 *   unapproved SKU, kill-switch active, gateway bypass, retry storm, concurrency cap,
 *   or budget exhaustion MUST fail closed before any outbound fetch.
 * - Discover V2 (#11): 420-700 daily raw candidate budget, `typesafe:jev-1.14.0` is
 *   the sole default paid model (budget-capped), ZERO background translation/summary/
 *   TTS/STT/embedding/paid-search pre-warming, save/open/scroll/refresh/sync trigger
 *   0 implicit AI calls, and authorized cache hits bill 0 micro-USD.
 * - Zone B/C private cache keys MUST bind a non-empty `ownerUserId` (fail-closed).
 */

import pricingRegistry from "../../backend/apps/core/provider_pricing_registry.json" with { type: "json" };
import { sha256Hex } from "./r2-cache";

export const MICROUSD_PER_USD = 1_000_000 as const;
export const CURRENCY_USD = "USD" as const;
/**
 * UTC timestamp when Fish Audio / Vercel AI Gateway $0 promotional pricing expires
 * for `fish_audio:s3-pro-free`, `vercel_ai_gateway:fish-audio/s3-pro`, and
 * `vercel_ai_gateway:fish-audio/transcribe-2-pro` (also matches `fish_audio:transcribe-2-pro`
 * $0.06/hr -> $0.16/hr promo transition in `backend/apps/core/provider_pricing_registry.json`).
 */
export const FISH_PROMO_EXPIRES_AT_ISO = "2027-01-01T08:00:00Z" as const;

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
  | "invalid_estimate"
  | "concurrency_limit_exceeded";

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
  readonly maxConcurrency: number | null;
  readonly maxRetries: number;
  readonly timeoutSeconds: number;
  readonly maxInputUnits: number | null;
  readonly maxOutputUnits: number | null;
  readonly maxAudioSeconds: number | null;
}

const VALID_BILLING_TIERS: Readonly<Record<string, EdgeBillingTier>> = {
  zero_unit_cost: "zero_unit_cost",
  time_limited_free: "time_limited_free",
  credit_covered: "credit_covered",
  paid: "paid",
  unknown: "unknown",
};

const VALID_BILLING_UNITS: Readonly<Record<string, EdgeBillingUnit>> = {
  token_input: "token_input",
  token_output: "token_output",
  token_cached: "token_cached",
  char: "char",
  second: "second",
  minute: "minute",
  request: "request",
  credit: "credit",
  cpu_ms: "cpu_ms",
  gb_s: "gb_s",
  r2_class_a: "r2_class_a",
  r2_class_b: "r2_class_b",
  storage_gb_month: "storage_gb_month",
};

const VALID_APPROVAL_STATUSES: Readonly<Record<string, EdgeApprovalStatus>> = {
  approved_free_first: "approved_free_first",
  approved_capped_paid: "approved_capped_paid",
  disabled_by_default: "disabled_by_default",
  unapproved: "unapproved",
};

interface RawRegistrySkuEntry {
  readonly sku_id: string;
  readonly provider: string;
  readonly model_id: string;
  readonly capability: string;
  readonly billing_tier: string;
  readonly billing_unit: string;
  readonly unit_scale: number;
  readonly currency: string;
  readonly unit_price_microusd: number | null;
  readonly post_promo_unit_price_microusd: number | null;
  readonly promo_expires_at: string | null;
  readonly approval_status: string;
  readonly commercial_terms_verified: boolean;
  readonly gateway_required: boolean;
  readonly limits: {
    readonly max_concurrency?: number | null;
    readonly max_retries: number;
    readonly timeout_seconds: number;
    readonly max_input_units: number | null;
    readonly max_output_units: number | null;
    readonly max_audio_seconds: number | null;
  };
}

function buildEdgeSkuRegistry(): Readonly<Record<string, EdgeSkuPricingSpec>> {
  const result: Record<string, EdgeSkuPricingSpec> = {};
  const rawSkus: Readonly<Record<string, RawRegistrySkuEntry>> = pricingRegistry.skus;
  for (const [skuId, raw] of Object.entries(rawSkus)) {
    const billingTier = VALID_BILLING_TIERS[raw.billing_tier] ?? "unknown";
    const billingUnit = VALID_BILLING_UNITS[raw.billing_unit];
    const approvalStatus = VALID_APPROVAL_STATUSES[raw.approval_status] ?? "unapproved";
    if (!billingUnit) {
      throw new Error(`Invalid billing_unit '${raw.billing_unit}' for SKU '${skuId}' in SSOT registry.`);
    }
    result[skuId] = Object.freeze({
      skuId: raw.sku_id,
      provider: raw.provider,
      modelId: raw.model_id,
      capability: raw.capability,
      billingTier,
      billingUnit,
      unitScale: raw.unit_scale,
      currency: CURRENCY_USD,
      unitPriceMicroUsd: raw.unit_price_microusd,
      postPromoUnitPriceMicroUsd: raw.post_promo_unit_price_microusd,
      promoExpiresAt: raw.promo_expires_at,
      approvalStatus,
      commercialTermsVerified: Boolean(raw.commercial_terms_verified),
      gatewayRequired: Boolean(raw.gateway_required),
      maxConcurrency: raw.limits.max_concurrency ?? null,
      maxRetries: raw.limits.max_retries,
      timeoutSeconds: raw.limits.timeout_seconds,
      maxInputUnits: raw.limits.max_input_units,
      maxOutputUnits: raw.limits.max_output_units,
      maxAudioSeconds: raw.limits.max_audio_seconds,
    });
  }
  return Object.freeze(result);
}

export const DISCOVER_CONTRACT = {
  cadenceHours: pricingRegistry.discover_contract.cadence_hours,
  dailyCandidateMin: pricingRegistry.discover_contract.daily_candidate_min,
  dailyCandidateMax: pricingRegistry.discover_contract.daily_candidate_max,
  soleDefaultPaidSku: pricingRegistry.discover_contract.sole_default_paid_sku,
  zeroBackgroundAi: pricingRegistry.discover_contract.zero_background_ai,
} as const;

export const DISCOVER_ALLOWED_SKUS: ReadonlySet<string> = new Set(
  pricingRegistry.discover_contract.allowed_skus
);

export const DISCOVER_PROHIBITED_CAPABILITIES: ReadonlySet<string> = new Set(
  pricingRegistry.discover_contract.prohibited_background_capabilities
);

export const IMPLICIT_ZERO_AI_TRIGGERS: ReadonlySet<string> = new Set(
  pricingRegistry.discover_contract.implicit_zero_ai_triggers
);

export const EXPLICIT_USER_AI_TRIGGERS: ReadonlySet<string> = new Set([
  "user_tap_translate",
  "user_tap_folio",
  "user_tap_summary",
  "user_tap_tts",
  "user_tap_stt",
  "user_request_entity_resolve",
  "user_explicit_request",
]);

export const EDGE_SKU_REGISTRY: Readonly<Record<string, EdgeSkuPricingSpec>> = buildEdgeSkuRegistry();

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

export function formatPostPromoRateSummary(spec: EdgeSkuPricingSpec): string {
  if (spec.postPromoUnitPriceMicroUsd === null) {
    return "unverified post-promo rate";
  }
  const usd = (spec.postPromoUnitPriceMicroUsd / MICROUSD_PER_USD).toFixed(2);
  if (spec.billingUnit === "second" && spec.unitScale === 3600) {
    return `$${usd}/hr`;
  }
  if (spec.unitScale === 1_000_000) {
    return `$${usd}/1M ${spec.billingUnit}`;
  }
  return `$${usd}/${spec.unitScale} ${spec.billingUnit}`;
}

/**
 * Formats an actionable operator remediation message when a time-limited promotional SKU
 * (e.g. Fish Audio TTS/STT promo expiring at `2027-01-01T08:00:00Z`) fails closed after expiry.
 */
export function buildPromoExpiredErrorMessage(spec: EdgeSkuPricingSpec): string {
  const expiresAt = spec.promoExpiresAt ?? "unset";
  const rate = formatPostPromoRateSummary(spec);
  if (spec.postPromoUnitPriceMicroUsd === null || !spec.promoExpiresAt) {
    return (
      `Promotional SKU '${spec.skuId}' blocked fail-closed (promo_expires_at=${expiresAt}, ` +
      `post-promo rate unverified). Action: record verified post_promo_unit_price_microusd in ` +
      `backend/apps/core/provider_pricing_registry.json before approving paid execution.`
    );
  }
  if (spec.capability === "tts") {
    return (
      `Promotional $0 window for TTS SKU '${spec.skuId}' expired at ${expiresAt} ` +
      `(post-promo rate: ${rate}). Paid execution is blocked fail-closed (allowPaidFallback=false). ` +
      `Action: verify Pro quota caps (UserQuotaLedgerDO) and Cloudflare secret REVENUECAT_SECRET_API_KEY, ` +
      `then explicitly set EDGE_TTS_ALLOW_PAID_POST_PROMO="true" in infra/wrangler.jsonc (or Worker env) ` +
      `to approve post-promo paid Fish TTS, or keep disabled to serve $0 Standard AI voices (edge_tts:neural) for Plus/Pro.`
    );
  }
  if (spec.capability === "stt") {
    return (
      `Promotional $0 window for STT SKU '${spec.skuId}' expired at ${expiresAt} ` +
      `(post-promo rate: ${rate}). Paid execution is blocked fail-closed (allowPaidFallback=false). ` +
      `Action: verify STT budget caps and explicitly set EDGE_STT_ALLOW_PAID_POST_PROMO="true" ` +
      `(or switch to an approved capped-paid STT route) before resuming paid transcription.`
    );
  }
  return (
    `Promotional $0 window for SKU '${spec.skuId}' expired at ${expiresAt} ` +
    `(post-promo rate: ${rate}). Paid execution is blocked fail-closed (allowPaidFallback=false). ` +
    `Action: verify budget caps and explicitly enable paid post-promo approval before retrying.`
  );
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
  // Exact integer ceiling via BigInt (matches Python `(units * price + scale - 1) // scale`, zero FP drift)
  return Number((BigInt(units) * BigInt(unitPrice) + BigInt(scale) - 1n) / BigInt(scale));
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
  maxConcurrency?: number;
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
  killSwitchActive?: boolean;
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

const DEFAULT_MAX_AUDIT_RECORDS = 2_000;
const DEFAULT_MAX_SETTLED_CACHE = 2_000;
const DEFAULT_MAX_BUCKET_ENTRIES = 1_024;

function putLru<K, V>(map: Map<K, V>, key: K, value: V, maxSize: number): void {
  if (map.has(key)) {
    map.delete(key);
  }
  map.set(key, value);
  while (map.size > maxSize) {
    const oldestKey = map.keys().next().value;
    if (oldestKey === undefined) break;
    map.delete(oldestKey);
  }
}

function touchLru<K, V>(map: Map<K, V>, key: K): V | undefined {
  const existing = map.get(key);
  if (existing !== undefined) {
    map.delete(key);
    map.set(key, existing);
  }
  return existing;
}

export class EdgeBudgetAdmissionGuard {
  private readonly registry: Readonly<Record<string, EdgeSkuPricingSpec>>;
  private readonly defaultLimits: EdgeBudgetLimits;
  private readonly maxAuditRecords: number;
  private readonly maxSettledCache: number;
  private readonly maxBucketEntries: number;
  private readonly killSwitches = new Set<string>();

  // Bounded O(1) stores: active inflight vs settled LRU vs bounded audit trail
  private readonly activeReservations = new Map<string, EdgeBudgetReservation>();
  private readonly settledReservations = new Map<string, EdgeBudgetAuditRecord>();
  private readonly byIdempotencyKey = new Map<string, EdgeBudgetReservation>();
  private readonly auditTrail: EdgeBudgetAuditRecord[] = [];

  // O(1) inflight counters (decremented & pruned immediately on reconcile)
  private readonly inflightSkuConcurrency = new Map<string, number>();
  private readonly inflightUserDay = new Map<string, number>();
  private readonly inflightUserMonth = new Map<string, number>();
  private readonly inflightGlobalDay = new Map<string, number>();
  private readonly inflightGlobalMonth = new Map<string, number>();
  private readonly inflightProviderMonth = new Map<string, number>();
  private inflightGrossTotal = 0;
  private inflightCreditOffsetTotal = 0;
  private inflightNetTotal = 0;

  // Bounded settled buckets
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
    maxAuditRecords?: number;
    maxSettledCache?: number;
    maxBucketEntries?: number;
  }) {
    this.registry = options?.registry ?? EDGE_SKU_REGISTRY;
    this.defaultLimits = options?.defaultLimits ?? {};
    this.maxAuditRecords = Math.max(1, Math.trunc(options?.maxAuditRecords ?? DEFAULT_MAX_AUDIT_RECORDS));
    this.maxSettledCache = Math.max(1, Math.trunc(options?.maxSettledCache ?? DEFAULT_MAX_SETTLED_CACHE));
    this.maxBucketEntries = Math.max(16, Math.trunc(options?.maxBucketEntries ?? DEFAULT_MAX_BUCKET_ENTRIES));
    if ((options?.killSwitchEnvValue || "").trim().toLowerCase() === "true") {
      this.killSwitches.add("global");
    }
  }

  reset(): void {
    this.killSwitches.clear();
    this.activeReservations.clear();
    this.settledReservations.clear();
    this.byIdempotencyKey.clear();
    this.auditTrail.length = 0;
    this.inflightSkuConcurrency.clear();
    this.inflightUserDay.clear();
    this.inflightUserMonth.clear();
    this.inflightGlobalDay.clear();
    this.inflightGlobalMonth.clear();
    this.inflightProviderMonth.clear();
    this.inflightGrossTotal = 0;
    this.inflightCreditOffsetTotal = 0;
    this.inflightNetTotal = 0;
    this.settledUserDay.clear();
    this.settledUserMonth.clear();
    this.settledGlobalDay.clear();
    this.settledGlobalMonth.clear();
    this.settledProviderMonth.clear();
    this.grossSettledTotal = 0;
    this.creditOffsetSettledTotal = 0;
    this.netSettledTotal = 0;
  }

  setKillSwitch(scope: string = "global", active: boolean = true): void {
    const cleaned = scope.trim();
    if (active) {
      this.killSwitches.add(cleaned);
    } else {
      this.killSwitches.delete(cleaned);
    }
  }

  private isKillSwitchActive(skuId: string, provider: string, reqKillSwitch?: boolean): boolean {
    return (
      reqKillSwitch === true ||
      this.killSwitches.has("global") ||
      this.killSwitches.has(skuId) ||
      this.killSwitches.has(provider)
    );
  }

  private addInflight(r: EdgeBudgetReservation): void {
    this.inflightSkuConcurrency.set(r.skuId, (this.inflightSkuConcurrency.get(r.skuId) ?? 0) + 1);
    if (r.reservedGrossMicroUsd > 0) {
      const userDayKey = `${r.userId}|${r.dayBucket}`;
      const userMonthKey = `${r.userId}|${r.monthBucket}`;
      const providerMonthKey = `${r.provider}|${r.monthBucket}`;
      this.inflightUserDay.set(userDayKey, (this.inflightUserDay.get(userDayKey) ?? 0) + r.reservedGrossMicroUsd);
      this.inflightUserMonth.set(
        userMonthKey,
        (this.inflightUserMonth.get(userMonthKey) ?? 0) + r.reservedGrossMicroUsd
      );
      this.inflightGlobalDay.set(
        r.dayBucket,
        (this.inflightGlobalDay.get(r.dayBucket) ?? 0) + r.reservedGrossMicroUsd
      );
      this.inflightGlobalMonth.set(
        r.monthBucket,
        (this.inflightGlobalMonth.get(r.monthBucket) ?? 0) + r.reservedGrossMicroUsd
      );
      this.inflightProviderMonth.set(
        providerMonthKey,
        (this.inflightProviderMonth.get(providerMonthKey) ?? 0) + r.reservedGrossMicroUsd
      );
    }
    this.inflightGrossTotal += r.reservedGrossMicroUsd;
    this.inflightCreditOffsetTotal += r.reservedCreditOffsetMicroUsd;
    this.inflightNetTotal += r.reservedNetMicroUsd;
  }

  private releaseInflight(r: EdgeBudgetReservation): void {
    const remConc = (this.inflightSkuConcurrency.get(r.skuId) ?? 0) - 1;
    if (remConc <= 0) {
      this.inflightSkuConcurrency.delete(r.skuId);
    } else {
      this.inflightSkuConcurrency.set(r.skuId, remConc);
    }
    if (r.reservedGrossMicroUsd > 0) {
      const updates: Array<[Map<string, number>, string]> = [
        [this.inflightUserDay, `${r.userId}|${r.dayBucket}`],
        [this.inflightUserMonth, `${r.userId}|${r.monthBucket}`],
        [this.inflightGlobalDay, r.dayBucket],
        [this.inflightGlobalMonth, r.monthBucket],
        [this.inflightProviderMonth, `${r.provider}|${r.monthBucket}`],
      ];
      for (const [map, key] of updates) {
        const remaining = (map.get(key) ?? 0) - r.reservedGrossMicroUsd;
        if (remaining <= 0) {
          map.delete(key);
        } else {
          map.set(key, remaining);
        }
      }
    }
    this.inflightGrossTotal = Math.max(0, this.inflightGrossTotal - r.reservedGrossMicroUsd);
    this.inflightCreditOffsetTotal = Math.max(
      0,
      this.inflightCreditOffsetTotal - r.reservedCreditOffsetMicroUsd
    );
    this.inflightNetTotal = Math.max(0, this.inflightNetTotal - r.reservedNetMicroUsd);
  }

  private addSettledBucket(map: Map<string, number>, key: string, delta: number): void {
    putLru(map, key, (map.get(key) ?? 0) + delta, this.maxBucketEntries);
  }

  private appendAudit(entry: Omit<EdgeBudgetAuditRecord, "auditId">): EdgeBudgetAuditRecord {
    const record: EdgeBudgetAuditRecord = {
      auditId: `aud_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`,
      ...entry,
    };
    this.auditTrail.push(record);
    if (this.auditTrail.length > this.maxAuditRecords) {
      this.auditTrail.splice(0, this.auditTrail.length - this.maxAuditRecords);
    }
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

  getActiveConcurrency(skuId?: string): number {
    if (skuId !== undefined) {
      return this.inflightSkuConcurrency.get(skuId) ?? 0;
    }
    return this.activeReservations.size;
  }

  getInflightProviderMicroUsd(provider: string, monthBucket: string): number {
    return this.inflightProviderMonth.get(`${provider}|${monthBucket}`) ?? 0;
  }

  reserve(req: EdgeBudgetReserveRequest): EdgeBudgetReservation {
    const nowMs = req.nowMs ?? Date.now();
    const nowIso = new Date(nowMs).toISOString();
    const dayBucket = nowIso.slice(0, 10);
    const monthBucket = nowIso.slice(0, 7);
    const userId = (req.userId || "system").trim() || "system";
    const traceId = req.traceId || `trc_${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}`;
    const limits: EdgeBudgetLimits = { ...this.defaultLimits, ...(req.limits ?? {}) };

    // Idempotent reuse:
    // - Active in-flight duplicate -> return existing active reservation (no double-reserve).
    // - Settled non-refunded (reconciled / retained / cache_hit) -> return settled reservation (no double-charge).
    // - Refunded (retry after 429/timeout/error) or evicted from settled LRU -> re-admit & re-reserve cleanly.
    if (req.idempotencyKey) {
      const idemKey = `${userId}|${req.skuId}|${req.idempotencyKey}`;
      const existing = this.byIdempotencyKey.get(idemKey);
      if (existing) {
        if (this.activeReservations.has(existing.reservationId)) {
          touchLru(this.byIdempotencyKey, idemKey);
          return existing;
        }
        const settled = this.settledReservations.get(existing.reservationId);
        if (settled && settled.outcome !== "refunded") {
          touchLru(this.byIdempotencyKey, idemKey);
          touchLru(this.settledReservations, existing.reservationId);
          return existing;
        }
        this.byIdempotencyKey.delete(idemKey);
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

    // Authorized cache hits incur 0 outbound calls and 0 spend (never blocked by kill-switch/budget)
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
      putLru(this.settledReservations, resId, audit, this.maxSettledCache);
      if (req.idempotencyKey) {
        putLru(this.byIdempotencyKey, `${userId}|${req.skuId}|${req.idempotencyKey}`, reservation, this.maxSettledCache);
      }
      return reservation;
    }

    if (this.isKillSwitchActive(req.skuId, spec.provider, req.killSwitchActive)) {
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
    if (!Number.isInteger(estimatedUnits) || estimatedUnits < 0) {
      this.reject({
        message: `Invalid estimatedUnits=${String(estimatedUnits)} for '${req.skuId}'.`,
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
        message:
          spec.billingTier === "time_limited_free"
            ? buildPromoExpiredErrorMessage(spec)
            : `SKU '${req.skuId}' has unknown pricing or expired promo without verified post-promo rate.`,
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
      const isExpiredTimeLimitedFree = spec.billingTier === "time_limited_free";
      this.reject({
        message: isExpiredTimeLimitedFree
          ? buildPromoExpiredErrorMessage(spec)
          : `SKU '${req.skuId}' requires paid/credit tier (${tier}) with allowPaidFallback=false.`,
        reason: isExpiredTimeLimitedFree ? "promo_expired" : "paid_fallback_disallowed",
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

    const userDayKey = `${userId}|${dayBucket}`;
    const userMonthKey = `${userId}|${monthBucket}`;
    const providerMonthKey = `${spec.provider}|${monthBucket}`;

    if (reservedGross > 0) {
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

      const userDayTotal =
        (this.settledUserDay.get(userDayKey) ?? 0) +
        (this.inflightUserDay.get(userDayKey) ?? 0) +
        reservedGross;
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

      const userMonthTotal =
        (this.settledUserMonth.get(userMonthKey) ?? 0) +
        (this.inflightUserMonth.get(userMonthKey) ?? 0) +
        reservedGross;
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

      const globalDayTotal =
        (this.settledGlobalDay.get(dayBucket) ?? 0) +
        (this.inflightGlobalDay.get(dayBucket) ?? 0) +
        reservedGross;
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
        (this.settledGlobalMonth.get(monthBucket) ?? 0) +
        (this.inflightGlobalMonth.get(monthBucket) ?? 0) +
        reservedGross;
      if (
        limits.globalMonthlyMicroUsd !== undefined &&
        globalMonthTotal > limits.globalMonthlyMicroUsd
      ) {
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

      const providerMonthTotal =
        (this.settledProviderMonth.get(providerMonthKey) ?? 0) +
        (this.inflightProviderMonth.get(providerMonthKey) ?? 0) +
        reservedGross;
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
    }

    const effMaxConcurrency = limits.maxConcurrency ?? spec.maxConcurrency;
    if (effMaxConcurrency !== null && effMaxConcurrency !== undefined) {
      const activeForSku = this.inflightSkuConcurrency.get(req.skuId) ?? 0;
      if (effMaxConcurrency <= 0 || activeForSku >= effMaxConcurrency) {
        this.reject({
          message: `Active concurrency ${activeForSku} reached maxConcurrency=${effMaxConcurrency} for '${req.skuId}'.`,
          reason: "concurrency_limit_exceeded",
          skuId: req.skuId,
          provider: spec.provider,
          action: req.action,
          userId,
          traceId,
          httpStatus: 429,
          nowIso,
        });
      }
    }

    let creditOffset = 0;
    const creditPool = limits.creditOffsetPoolMicroUsd ?? 0;
    if (tier === "credit_covered" && creditPool > 0) {
      const remainingCredit = Math.max(
        0,
        creditPool - this.creditOffsetSettledTotal - this.inflightCreditOffsetTotal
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
    this.activeReservations.set(resId, reservation);
    this.addInflight(reservation);
    if (req.idempotencyKey) {
      putLru(this.byIdempotencyKey, `${userId}|${req.skuId}|${req.idempotencyKey}`, reservation, this.maxSettledCache);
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
    const existingSettled = touchLru(this.settledReservations, reservationId);
    if (existingSettled !== undefined) {
      return existingSettled;
    }

    const r = this.activeReservations.get(reservationId);
    if (!r) {
      throw new Error(`Unknown Edge budget reservation '${reservationId}'.`);
    }

    const nowIso = new Date(options.nowMs ?? Date.now()).toISOString();
    const succeeded = options.succeeded ?? true;
    const cancelled = options.cancelled ?? false;
    const cacheHit = options.cacheHit ?? false;

    let outcome: EdgeAuditOutcome;
    let settledGross: number;
    let isEstimated = false;
    let reason = options.reason || "";

    // Validate inputs BEFORE mutating active reservation or inflight counters (exception-safe)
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
      if (!Number.isInteger(options.actualUnits) || options.actualUnits < 0) {
        throw new Error("actualUnits must be a non-negative integer.");
      }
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

    // Commit state transition atomically only after validation succeeded
    this.activeReservations.delete(reservationId);
    this.releaseInflight(r);

    const settledCredit = Math.min(settledGross, r.reservedCreditOffsetMicroUsd);
    const settledNet = settledGross - settledCredit;

    if (settledGross > 0) {
      this.addSettledBucket(this.settledUserDay, `${r.userId}|${r.dayBucket}`, settledGross);
      this.addSettledBucket(this.settledUserMonth, `${r.userId}|${r.monthBucket}`, settledGross);
      this.addSettledBucket(this.settledGlobalDay, r.dayBucket, settledGross);
      this.addSettledBucket(this.settledGlobalMonth, r.monthBucket, settledGross);
      this.addSettledBucket(this.settledProviderMonth, `${r.provider}|${r.monthBucket}`, settledGross);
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
    putLru(this.settledReservations, reservationId, record, this.maxSettledCache);
    return record;
  }

  getSpendSummary(): {
    currency: typeof CURRENCY_USD;
    grossSettledMicroUsd: number;
    creditOffsetSettledMicroUsd: number;
    netSettledMicroUsd: number;
    grossReservedInflightMicroUsd: number;
    activeReservationCount: number;
    auditRecordCount: number;
  } {
    return {
      currency: CURRENCY_USD,
      grossSettledMicroUsd: this.grossSettledTotal,
      creditOffsetSettledMicroUsd: this.creditOffsetSettledTotal,
      netSettledMicroUsd: this.netSettledTotal,
      grossReservedInflightMicroUsd: this.inflightGrossTotal,
      activeReservationCount: this.activeReservations.size,
      auditRecordCount: this.auditTrail.length,
    };
  }

  getAuditTrail(): readonly EdgeBudgetAuditRecord[] {
    return [...this.auditTrail];
  }
}

// ---------------------------------------------------------------------------
// Isolate-Shared Live Edge Worker Admission Helpers (index.ts, ai/*, extract.ts,
// url-resolver.ts, jev.ts, firecrawl-recovery.ts)
// ---------------------------------------------------------------------------

export interface CostGuardEnv {
  COST_KILL_SWITCH?: string;
  EDGE_ACTION_BUDGET_CAP_MICROUSD?: string;
  /**
   * Explicit post-promo approval for paid Fish Audio TTS after `2027-01-01T08:00:00Z` ($15.00/1M char).
   * Must remain unset / `"false"` in `infra/wrangler.jsonc` until `REVENUECAT_SECRET_API_KEY` and
   * `UserQuotaLedgerDO` Pro caps are verified in production.
   */
  EDGE_TTS_ALLOW_PAID_POST_PROMO?: string;
  /**
   * Explicit post-promo approval for paid Fish Audio STT after `2027-01-01T08:00:00Z` ($0.16/hr).
   * Separate from TTS opt-in so approving paid TTS never silently authorizes paid STT.
   */
  EDGE_STT_ALLOW_PAID_POST_PROMO?: string;
  JEV_MONTHLY_BUDGET_USD?: string;
}

export function isEdgeTtsPaidPostPromoApproved(env?: CostGuardEnv): boolean {
  return (env?.EDGE_TTS_ALLOW_PAID_POST_PROMO || "").trim().toLowerCase() === "true";
}

export function isEdgeSttPaidPostPromoApproved(env?: CostGuardEnv): boolean {
  return (env?.EDGE_STT_ALLOW_PAID_POST_PROMO || "").trim().toLowerCase() === "true";
}

// Conservative per-request Edge engineering safety ceiling ($0.25 / action),
// env-overridable via `EDGE_ACTION_BUDGET_CAP_MICROUSD`.
export const DEFAULT_EDGE_ACTION_CAP_MICROUSD = 250_000 as const;

export const DEFAULT_EDGE_BUDGET_GUARD = new EdgeBudgetAdmissionGuard();

export function getDefaultEdgeBudgetGuard(): EdgeBudgetAdmissionGuard {
  return DEFAULT_EDGE_BUDGET_GUARD;
}

export function resetDefaultEdgeBudgetGuard(): void {
  DEFAULT_EDGE_BUDGET_GUARD.reset();
}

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

export function reconcileEdgeAdmission(
  handle: EdgeLiveAdmissionHandle | undefined,
  options: EdgeBudgetReconcileRequest
): EdgeBudgetAuditRecord | null {
  if (!handle) return null;
  return handle.guard.reconcile(handle.reservation.reservationId, options);
}

/**
 * Live Edge admission guard for explicit user-triggered Vertex AI calls
 * (`index.ts` translation and AI SDK Folio Summary/Q&A streaming).
 * Reserves atomically against the isolate-shared guard; callers MUST reconcile after completion.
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
    idempotencyKey?: string;
    nowMs?: number;
  }
): EdgeLiveAdmissionHandle {
  const guard = DEFAULT_EDGE_BUDGET_GUARD;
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
    killSwitchActive: isEdgeCostKillSwitchActive(env),
    limits: resolveEdgeSafetyLimits(env),
    idempotencyKey: params.idempotencyKey,
    nowMs,
  });
  return { guard, reservation };
}

/**
 * Live Edge admission guard for explicit user-triggered Fish / Vercel TTS synthesis.
 * Fails closed automatically at/after `2027-01-01T08:00:00Z` promo expiry ($15.00/1M char)
 * unless `EDGE_TTS_ALLOW_PAID_POST_PROMO="true"` is explicitly approved.
 */
export function admitEdgeFishTtsCall(
  env: CostGuardEnv | undefined,
  params: {
    skuId: "fish_audio:s3-pro-free" | "vercel_ai_gateway:fish-audio/s3-pro";
    text: string;
    endpoint: string;
    userId?: string;
    idempotencyKey?: string;
    nowMs?: number;
  }
): EdgeLiveAdmissionHandle {
  const guard = DEFAULT_EDGE_BUDGET_GUARD;
  const allowPaidPostPromo = isEdgeTtsPaidPostPromoApproved(env);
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
    killSwitchActive: isEdgeCostKillSwitchActive(env),
    limits: resolveEdgeSafetyLimits(env),
    idempotencyKey: params.idempotencyKey,
    nowMs: params.nowMs,
  });
  return { guard, reservation };
}

/**
 * Live Edge admission guard for explicit user-triggered Fish / Vercel STT transcription.
 * Fails closed automatically at/after `2027-01-01T08:00:00Z` promo expiry ($0.16/hr)
 * unless `EDGE_STT_ALLOW_PAID_POST_PROMO="true"` is explicitly approved.
 */
export function admitEdgeFishSttCall(
  env: CostGuardEnv | undefined,
  params: {
    skuId: "vercel_ai_gateway:fish-audio/transcribe-2-pro" | "fish_audio:transcribe-2-pro";
    audioSeconds: number;
    endpoint: string;
    userId?: string;
    idempotencyKey?: string;
    nowMs?: number;
  }
): EdgeLiveAdmissionHandle {
  const guard = DEFAULT_EDGE_BUDGET_GUARD;
  const allowPaidPostPromo = isEdgeSttPaidPostPromoApproved(env);
  const durationSeconds = Math.max(1, Math.ceil(params.audioSeconds));
  const reservation = guard.reserve({
    skuId: params.skuId,
    action: "stt:edge_transcribe",
    userId: params.userId ?? "edge-user",
    estimatedUnits: durationSeconds,
    audioSeconds: durationSeconds,
    allowPaidFallback: allowPaidPostPromo,
    routedViaGateway: isCloudflareGatewayEndpoint(params.endpoint),
    gatewayEndpoint: params.endpoint,
    trigger: "user_tap_stt",
    killSwitchActive: isEdgeCostKillSwitchActive(env),
    limits: resolveEdgeSafetyLimits(env),
    idempotencyKey: params.idempotencyKey,
    nowMs: params.nowMs,
  });
  return { guard, reservation };
}

/**
 * Live Edge admission guard for Stage 2b (`cloudflare:browser_run`) and Stage 3
 * paid extraction fallbacks (`firecrawl:cloud`, `exa:search`, `apify:actor`).
 *
 * Reserves against the isolate-shared guard and returns a live `handle` so callers
 * reconcile AFTER the upstream call finishes (refunding on failure/error).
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
): { allowed: boolean; reason?: EdgeBudgetRejectionReason; handle?: EdgeLiveAdmissionHandle } {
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
  // Priced SKUs run atomic micro-USD & concurrency reservation; callers reconcile via `reconcileEdgeAdmission`.
  if (params.skuId === "cloudflare:browser_run" || params.skuId === "firecrawl:cloud") {
    const guard = DEFAULT_EDGE_BUDGET_GUARD;
    try {
      const reservation = guard.reserve({
        skuId: params.skuId,
        action: "extract:fallback",
        userId: "edge-extract",
        estimatedUnits: 1,
        allowPaidFallback: true,
        routedViaGateway: true,
        context: params.isDiscoverContext ? "discover" : "reader",
        allowCfBrowserRun: params.skuId === "cloudflare:browser_run",
        killSwitchActive: isEdgeCostKillSwitchActive(env),
        limits: resolveEdgeSafetyLimits(env),
        nowMs: params.nowMs,
      });
      return { allowed: true, handle: { guard, reservation } };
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
 *
 * Combines authoritative R2 monthly settled spend (`currentMonthSpendMicroUsd`) with
 * isolate-local in-flight Jev reservations so concurrent calls within an isolate cannot
 * oversell the monthly budget cap. Callers MUST reconcile the returned `handle` after
 * the upstream call finishes (refunding on failure/429/timeout).
 */
export function admitEdgeJevCall(
  env: CostGuardEnv | undefined,
  params: {
    estimatedInputTokens: number;
    currentMonthSpendMicroUsd: number;
    monthlyCapMicroUsd: number;
    nowMs?: number;
  }
): { allowed: boolean; reason?: EdgeBudgetRejectionReason; handle?: EdgeLiveAdmissionHandle } {
  if (isEdgeCostKillSwitchActive(env)) {
    return { allowed: false, reason: "kill_switch_active" };
  }
  const nowMs = params.nowMs ?? Date.now();
  const monthBucket = new Date(nowMs).toISOString().slice(0, 7);
  const estUnits = Math.max(1, Math.round(params.estimatedInputTokens));
  const estMicroUsd = estimateEdgeCostMicroUsd(
    DISCOVER_CONTRACT.soleDefaultPaidSku,
    estUnits,
    nowMs
  );
  if (estMicroUsd === null) {
    return { allowed: false, reason: "missing_price" };
  }
  const guard = DEFAULT_EDGE_BUDGET_GUARD;
  const inflightMicroUsd = guard.getInflightProviderMicroUsd("typesafe", monthBucket);
  if (params.currentMonthSpendMicroUsd + inflightMicroUsd + estMicroUsd > params.monthlyCapMicroUsd) {
    return { allowed: false, reason: "provider_monthly_budget_exceeded" };
  }
  try {
    const safety = resolveEdgeSafetyLimits(env);
    const reservation = guard.reserve({
      skuId: DISCOVER_CONTRACT.soleDefaultPaidSku,
      action: "discover:jev_classify_or_rerank",
      userId: "system",
      estimatedUnits: estUnits,
      allowPaidFallback: true,
      routedViaGateway: true,
      context: "discover",
      killSwitchActive: isEdgeCostKillSwitchActive(env),
      limits: {
        perActionMicroUsd: Math.min(
          safety.perActionMicroUsd ?? DEFAULT_EDGE_ACTION_CAP_MICROUSD,
          params.monthlyCapMicroUsd
        ),
      },
      nowMs,
    });
    return { allowed: true, handle: { guard, reservation } };
  } catch (err) {
    if (err instanceof EdgeBudgetAdmissionError) {
      return { allowed: false, reason: err.reason };
    }
    return { allowed: false, reason: "discover_policy_violation" };
  }
}
